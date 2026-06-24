# Ascend / ModelArts Gotchas & Reference

Detailed reference for the `modelarts-adapt-image` skill. Load when configuring the ModelArts job, troubleshooting import/env failures, or adapting a non-trivial Ascend image.

## 1. ModelArts custom-image requirements (summary)

From 《已有镜像迁移至ModelArts用于训练模型》 / 《从0制作自定义镜像（Pytorch+Ascend）》:

- Add default training user **ma-user (uid 1000)** and group **ma-group (gid 100)**. Skip `groupadd`/`useradd` if the id already exists.
- Make Python-package paths readable/writable by ma-user.
- Set **`PYTHONUNBUFFERED=1`** (mandatory — avoids log loss).
- Set default `USER ma-user`, `WORKDIR /home/ma-user`.
- Build, push to **SWR**, create a training job (创建方式=自定义算法, 启动方式=自定义).
- ModelArts downloads the OBS code directory to `${MA_JOB_DIR}/<last-dir>` (default local code dir `/home/ma-user/modelarts/user-job-dir`) and runs the **启动命令** there. Default 运行用户ID = 1000.

## 2. The Ascend devlib gap (core fix)

**Symptom**: adapting an Ascend (vllm-ascend / torch_npu / CANN) image for ModelArts, the image imports `torch_npu` fine when `source set_env.sh` is run, but the ModelArts startup command (`bash x.sh` / `python x.py`) fails:

```
ImportError: libascend_hal.so: cannot open shared object file: No such file or directory
```

**Root cause**: ModelArts runs the startup command **non-interactively** — it sources no rc/profile/bashrc file, so only **baked ENV** is present. The `quay.io/ascend/vllm-ascend` base bakes most Ascend vars (PATH, ASCEND_*, ATB_*, PYTHONPATH, SOC_VERSION) as ENV, but its baked `LD_LIBRARY_PATH` is **missing `/usr/local/Ascend/cann-9.0.0/devlib`** — where `libascend_hal.so` lives. `set_env.sh` appends `devlib` at runtime; without sourcing, it is absent.

Facts:
- `/usr/local/Ascend/cann-9.0.0/devlib` is a symlink → `aarch64-linux/devlib`.
- `/usr/local/Ascend/cann-9.0.0/devlib/libascend_hal.so` → `linux/aarch64/libascend_hal.so` (in-image).
- `/usr/local/Ascend/driver/lib64/` does **not** exist in the image — the NPU driver is host-provided at runtime (mounted by the ModelArts Ascend pool). The baked `LD_LIBRARY_PATH` lists it anyway; that is fine.

**Fix** (one line in the adaptation Dockerfile):

```dockerfile
ENV LD_LIBRARY_PATH=${LD_LIBRARY_PATH}:/usr/local/Ascend/cann-9.0.0/devlib
```

`${LD_LIBRARY_PATH}` is Dockerfile inherited-ENV substitution — it resolves to the base image's baked value, then appends `devlib`. (Verify after build: `docker inspect <img> --format '{{.Config.Env}}'` shows the original paths **and** `devlib`.)

**Why a driver-less host can still verify**: `libascend_hal.so` ships inside the image, so `import torch_npu` succeeds without NPU hardware once `devlib` is on `LD_LIBRARY_PATH`. Only actual device ops need the runtime driver. So Phase 4 import checks are valid on a build host without NPU.

**Detection** (also in `scripts/preflight_inspect.sh`):
```bash
# fails (gap present):
docker run --rm --entrypoint bash <img> -c 'python -c "import torch_npu"'
# succeeds (gap confirmed, fix is devlib):
docker run --rm --entrypoint bash <img> -c 'export LD_LIBRARY_PATH="$LD_LIBRARY_PATH:/usr/local/Ascend/cann-9.0.0/devlib"; python -c "import torch_npu"'
```

## 3. gid 100 / skip groupadd

vllm-ascend base images already have **gid 100 = `users`**. The ModelArts doc's `groupadd ma-group -g 100` would error `GID '100' already exists`. Skip it; `useradd -g 100 -u 1000 ma-user` joins the existing `users` group. (Check: `grep ":100:" /etc/group`.)

## 4. Skip `chown -R` (do not double the image)

vllm-ascend installs everything world-readable (`drwxr-xr-x`, `0644`). ma-user already reads `/usr/local/Ascend`, `/vllm-workspace`, and site-packages. `chown -R` on a ~19GB tree creates a new layer that copies every file → image grows to ~38GB for no benefit.

Only `chown` small writable dirs ma-user actually writes to: `/home/ma-user/.pycache`, `/home/ma-user/.cache` (and `/home/ma-user` itself via `useradd -m`). Set `PYTHONPYCACHEPREFIX=/home/ma-user/.pycache` so Python does not try to write `__pycache__` into read-only `/vllm-workspace`.

Training writes (checkpoints/logs) should go to ModelArts output/OBS paths, not `/vllm-workspace`.

## 5. Do not set `WORKDIR /vllm-workspace` (editable-vllm shadow)

vllm-ascend installs vllm **editable** from `/vllm-workspace/vllm` (`pip show vllm` → `Editable project location: /vllm-workspace/vllm`, version `0.22.1+empty`); the real package is `/vllm-workspace/vllm/vllm/`. The base image's default WORKDIR is `/workspace` (not `/vllm-workspace`), so default imports work.

If a derived image sets `WORKDIR /vllm-workspace`, then `import vllm` from that cwd finds `/vllm-workspace/vllm/` (a source root with no top-level `__init__.py`), treats it as a **namespace package**, and shadows the editable-installed real vllm:

```
ImportError: cannot import name '__version__' from 'vllm' (unknown location)
```

`import verl` is shadowed the same way by `/vllm-workspace/verl`. **Fix**: set WORKDIR to a subdir like `/vllm-workspace/verl-omni` (no shadow, lands in the repo) or `/workspace`. Never `/vllm-workspace`.

## 6. ModelArts training-job parameters

| Parameter | Value |
|---|---|
| 创建方式 | 自定义算法 |
| 启动方式 | 自定义 |
| 镜像 | the SWR image pushed in §7 |
| 运行用户 ID | 1000 (ma-user) — public pool range 1000-65535, dedicated 0-65535 |
| 资源池 | Ascend dedicated pool (e.g. 910C / Atlas 800T A3) |
| 代码目录 | optional — image already contains code; set only if using an OBS-downloaded startup script (<5GB, <1000 files, <32 depth) |
| 启动命令 | see §8 |
| 工作目录 | default `/home/ma-user`; set `/vllm-workspace/<repo>` if running an in-image script with relative paths |
| 本地代码目录 | default `/home/ma-user/modelarts/user-job-dir` |

Code directory is downloaded to `${MA_JOB_DIR}/<last-OBS-dir>` (the doc calls it `demo-code`).

## 7. SWR push

```bash
# 1. login (get the login command from SWR console: 镜像中心 > 我的镜像 > 登录指令)
docker login -u <AK> -p <login-password> <swr-region>.swr.myhuaweicloud.com

# 2. tag
docker tag <product-image> <swr-region>.swr.myhuaweicloud.com/<org>/<name>:<tag>

# 3. push
docker push <swr-region>.swr.myhuaweicloud.com/<org>/<name>:<tag>
```

`<swr-region>` is the region (e.g. `cn-south-1`); `<org>` is the SWR organization/namespace.

## 8. Startup-command variants

All variants go through the wrapper so the Ascend env + training vars are injected:

```
# A) in-image script (recommended to first reproduce a verified environment)
bash /home/ma-user/start_training.sh bash /vllm-workspace/<repo>/examples/.../run_train.sh

# B) OBS-downloaded custom script
bash /home/ma-user/start_training.sh bash ${MA_JOB_DIR}/demo-code/main.sh

# C) direct python
bash /home/ma-user/start_training.sh python ${MA_JOB_DIR}/demo-code/train.py
```

The wrapper does `exec "$@"`, so the real command's own error handling applies.

## 9. Verification commands (Phase 4)

```bash
IMG=<product-image>

# USER / WORKDIR
docker inspect $IMG --format 'User="{{.Config.User}}" WorkingDir="{{.Config.WorkingDir}}"'
# -> User="ma-user" WorkingDir="/home/ma-user"

# LD_LIBRARY_PATH substitution kept baked paths AND added devlib
docker inspect $IMG --format '{{range .Config.Env}}{{println .}}{{end}}' | grep "^LD_LIBRARY_PATH=" | tr ':' '\n' | grep -E "cann-9.0.0/(lib64|devlib)|driver/lib64|ascend-toolkit/latest/lib64"

# no-shell direct import (simulates ModelArts `python train.py`)
docker run --rm $IMG python -c "import torch_npu,vllm,vllm_ascend,vllm_omni,verl,verl_omni;print('OK')"

# ma-user identity + import
docker run --rm --entrypoint bash $IMG -c 'id; python -c "import verl_omni,torch_npu;print(\"OK\")"'

# wrapper runs a command + exports training vars
docker run --rm $IMG bash /home/ma-user/start_training.sh python -c "import torch_npu;print('wrapper OK')"
docker run --rm $IMG bash /home/ma-user/start_training.sh bash -c 'echo $VLLM_ASCEND_ENABLE_NZ/$VERL_USE_EXTERNAL_MODULES'
```

## 10. Known benign warnings

| Warning | Cause / action |
|---|---|
| `libascend_hal.so: cannot open shared object file` | NOT benign — the devlib gap (§2). Apply the fix. |
| `.../cann-9.0.0 owner does not match the current owner` | torch_npu collects env at import and notices Ascend dir is root-owned while user is ma-user. Cosmetic; world-readable is sufficient. |
| `NPU not support router replay for now` | framework (e.g. verl mindspeed) runtime hint; harmless. |
| `vllm-ascend requires transformers==X but you have Y` | intentional version pin (e.g. transformers<5 for verl-omni); by design. |
| `FlashInfer unavailable; falling back` | NPU does not use FlashInfer; expected. |
| `Support for Transformers v4 is deprecated ...` | expected when transformers is intentionally pinned <5. |

## 11. Environment network constraints (this host)

If building on the aarch64 Ascend dev host where this skill was authored:
- **PyPI**: `pypi.org` unreachable; use USTC mirror `https://mirrors.ustc.edu.cn/pypi/simple`. Ascend base images bake a pip.conf pointing to pypi.org — override with `ENV PIP_INDEX_URL=...`. Huawei `mirrors.huaweicloud.com/ascend/repos/pypi` 404s.
- **GitHub clone**: direct is slow + HTTP/2 stream reset (`early EOF`); use `https://gh-proxy.com/https://github.com/<repo>.git` + `git -c http.version=HTTP/1.1` + retry. `ghp.ci` is DNS-unreachable here.

(See memory `host-pypi-github-access` for full detail.)
