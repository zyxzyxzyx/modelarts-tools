# modelarts-tools

Claude Code plugin for adapting **Ascend / vllm-ascend / torch_npu** Docker training images to **Huawei Cloud ModelArts** custom training images.

Bundles the `modelarts-adapt-image` skill, which automates the official "已有镜像迁移至ModelArts用于训练模型" workflow plus the Ascend-specific fixes learned from `quay.io/ascend/vllm-ascend` base images.

## What it does

Given an existing local training image, the skill walks through five phases:

1. **Preflight inspect** the source image (uid/gid, permissions, baked ENV, the Ascend `libascend_hal.so` / `devlib` gap, editable-vllm WORKDIR shadow).
2. **Author the adaptation Dockerfile** (ma-user, `PYTHONUNBUFFERED=1`, the `LD_LIBRARY_PATH` devlib fix, no-`chown` cache dirs, `USER`/`WORKDIR`/`ENTRYPOINT []`).
3. **Author the startup wrapper** (`start_training.sh` — sources Ascend env + training vars + `exec "$@"`).
4. **Build & verify** (no-NPU hosts can still verify imports, because the Ascend HAL lib is in-image).
5. **Push to SWR & configure the ModelArts training job**.

## Install

Add this repo as a Claude Code plugin marketplace, then install:

```
/plugin marketplace add https://gitee.com/<owner>/modelarts-tools.git
/plugin install modelarts-tools@modelarts-marketplace
```

Replace `<owner>` with the Gitee user/org that owns this repo.

After install, trigger the skill by asking e.g. *"adapt this image for ModelArts"* / *"把镜像改造为华为云 ModelArts 训练镜像"*, or run `/modelarts-adapt-image`.

## Layout

```
modelarts-tools/
├── .claude-plugin/marketplace.json
└── plugins/modelarts-tools/
    ├── .claude-plugin/plugin.json
    └── skills/modelarts-adapt-image/
        ├── SKILL.md
        ├── scripts/preflight_inspect.sh
        ├── assets/{Dockerfile.modelarts.template, start_training.sh.template}
        └── references/ascend-modelarts-gotchas.md
```

## Requirements

- Docker (BuildKit) on the build host.
- The source image must already exist locally (e.g. a vllm-ascend-derived training image).
- For the actual ModelArts training run: a ModelArts Ascend resource pool + SWR access.
