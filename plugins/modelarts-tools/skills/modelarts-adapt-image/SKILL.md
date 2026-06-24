---
name: modelarts-adapt-image
description: This skill should be used when the user asks to "adapt an image for ModelArts", "make an image usable on ModelArts", "migrate an image to ModelArts", "convert an image to a ModelArts training image", "改造镜像为 ModelArts", "适配华为云 ModelArts", "ModelArts 自定义镜像", or needs to turn an existing local Docker image (especially Ascend / vllm-ascend / torch_npu / CANN based training images) into a Huawei Cloud ModelArts custom training image. Covers ma-user setup, Ascend runtime env fixes (libascend_hal.so / devlib / LD_LIBRARY_PATH), ModelArts image conventions, SWR push, and training-job configuration.
version: 0.1.0
---

# Adapt a Docker Image for Huawei Cloud ModelArts (Training)

## Purpose

Transform an existing local Docker image into a Huawei Cloud ModelArts custom training image by adding a thin adaptation layer — ModelArts user conventions, Ascend runtime environment fixes, a startup wrapper, and verification. Applies the official "已有镜像迁移至ModelArts用于训练模型" workflow, extended with Ascend-specific fixes learned from `quay.io/ascend/vllm-ascend` base images.

## When to Use

- A local training image (CPU, GPU, or Ascend/NPU) must run as a ModelArts training job.
- Especially Ascend (torch_npu / vllm-ascend / CANN) images, which need an extra `LD_LIBRARY_PATH` fix because ModelArts runs startup commands non-interactively.

## Workflow

Execute the five phases in order. The **source image** is the existing local image to adapt; the **product image** is the ModelArts-ready result.

### Phase 1 — Pre-flight inspect the source image

Run `scripts/preflight_inspect.sh <source-image>` to collect the facts that drive the adaptation:

- Whether **uid 1000 / gid 100** already exist → decides `useradd` vs `groupadd`. vllm-ascend bases already have gid 100 (`users`), so `groupadd` is skipped and `useradd -g 100` joins it.
- Whether key directories are **world-readable** → decides whether `chown -R` is needed. Usually NOT (vllm-ascend installs with `0755`), which avoids doubling image size.
- Which Ascend env vars are **baked as ENV** vs only set by `set_env.sh`. ModelArts startup (`bash x.sh` / `python x.py`) is non-interactive and sources no rc file — only baked ENV persists.
- **Ascend devlib gap**: whether `import torch_npu` succeeds in a non-interactive shell. If it fails with `libascend_hal.so: cannot open shared object file`, the baked `LD_LIBRARY_PATH` is missing the CANN `devlib` path — the core Ascend fix (see `references/ascend-modelarts-gotchas.md`).
- Whether vllm is installed **editable at `/vllm-workspace/vllm`** (vllm-ascend base). If so, never set `WORKDIR /vllm-workspace` (namespace shadow breaks `import vllm`/`import verl`).

### Phase 2 — Author the adaptation Dockerfile

Copy `assets/Dockerfile.modelarts.template` into the build context and fill it per the preflight findings:

- `FROM <source-image>`.
- `useradd -m -d /home/ma-user -s /bin/bash -g 100 -u 1000 ma-user` (skip `groupadd` if gid 100 exists; skip `useradd` if uid 1000 exists).
- `ENV PYTHONUNBUFFERED=1` (ModelArts requires this — prevents log loss).
- **Ascend fix (only if devlib gap found)**: `ENV LD_LIBRARY_PATH=${LD_LIBRARY_PATH}:/usr/local/Ascend/cann-9.0.0/devlib`.
- `chown` only small writable cache dirs under `/home/ma-user` (NOT the whole tree). Set `PYTHONPYCACHEPREFIX=/home/ma-user/.pycache`.
- `COPY start_training.sh` + `chmod +x`.
- `USER ma-user` / `WORKDIR /home/ma-user` / `ENTRYPOINT []` (empty entrypoint lets the ModelArts startup command run directly).

### Phase 3 — Author the startup wrapper

Copy `assets/start_training.sh.template` as `start_training.sh`. It: sources Ascend `set_env.sh` (belt-and-suspenders), exports any training-required env vars, then `exec "$@"`. Uncomment/customize the training vars block for the specific framework (e.g. verl-omni's `VERL_USE_EXTERNAL_MODULES`, `VLLM_ASCEND_ENABLE_NZ`). The ModelArts startup command then invokes `bash /home/ma-user/start_training.sh <real-command>`.

### Phase 4 — Build and verify

Build the thin layer (FROM local image — no network). Verify (no NPU needed for import-level checks because the Ascend HAL lib is in-image):

- `docker inspect` → `User=ma-user`, `WorkingDir=/home/ma-user`.
- The `${LD_LIBRARY_PATH}` substitution kept the baked paths AND added `devlib`.
- **No-shell direct import** (simulates ModelArts `python train.py`): `docker run --rm <product-image> python -c "import torch_npu, ..."` succeeds.
- ma-user identity + import works: `docker run --rm --entrypoint bash <product-image> -c 'id; python -c "..."'` → `uid=1000(ma-user)`.
- Wrapper runs a command and exports the training vars.

### Phase 5 — Push to SWR and configure the ModelArts job

Provide SWR login/tag/push commands. Document the ModelArts training-job parameters (创建方式=自定义算法, 启动方式=自定义, 镜像=SWR image, 运行用户ID=1000, 启动命令 via the wrapper, OBS code/data/output). See `references/ascend-modelarts-gotchas.md` for the full parameter table, SWR commands, and startup-command variants.

## Key Decisions (non-obvious)

- **Do not `chown -R` the big trees** (site-packages, `/vllm-workspace`, `/usr/local/Ascend`). vllm-ascend bases install world-readable, so ma-user already reads them; `chown -R` on a ~19GB image doubles it to ~38GB for no benefit.
- **Do not set `WORKDIR /vllm-workspace`** on vllm-ascend-derived images — it shadows editable-installed `vllm`/`verl` as namespace packages, breaking imports from that cwd.
- **Bake the Ascend env as ENV, not rc files.** ModelArts startup is non-interactive and sources nothing. The `devlib` append to `LD_LIBRARY_PATH` is the one fix that matters for `import torch_npu` in that context.
- **A driver-less host can still verify imports.** `libascend_hal.so` ships inside the image (CANN `devlib`), so `import torch_npu` succeeds without NPU hardware; only actual device ops need the runtime driver (provided by the ModelArts Ascend pool).

## Resources

### Scripts
- **`scripts/preflight_inspect.sh`** — inspects a source image and reports the facts that drive the adaptation (run Phase 1 first). Make executable before use.

### Assets (copy into the build context and fill in)
- **`assets/Dockerfile.modelarts.template`** — adaptation Dockerfile (parameterized by preflight findings).
- **`assets/start_training.sh.template`** — startup wrapper.

### References
- **`references/ascend-modelarts-gotchas.md`** — detailed Ascend/ModelArts gotchas (devlib gap, gid 100, no-chown, editable-vllm WORKDIR), the ModelArts job parameter table, SWR commands, startup-command variants, verification commands, and known benign warnings. Load when configuring the job or troubleshooting import/env failures.
