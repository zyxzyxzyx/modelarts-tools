#!/usr/bin/env bash
# =============================================================================
# Preflight inspection for adapting a Docker image to Huawei Cloud ModelArts.
#
# Usage: preflight_inspect.sh <source-image>
#
# Reports the facts that drive the ModelArts adaptation:
#   - uid 1000 / gid 100 existence  (decides useradd vs groupadd)
#   - key directory permissions       (decides whether chown -R is needed)
#   - baked ENV vars                  (what persists in non-interactive shells)
#   - Ascend "devlib gap"             (non-interactive `import torch_npu`)
#   - editable vllm at /vllm-workspace/vllm  (WORKDIR shadow risk)
#
# Run this FIRST (Phase 1), then fill assets/Dockerfile.modelarts.template
# with the findings.
# =============================================================================
set -u

IMG="${1:-}"
if [ -z "$IMG" ]; then
  echo "usage: $0 <source-image>" >&2
  exit 2
fi

# silence the harmless "can not use command: npu-smi info" from Ascend env scripts
FILTER() { grep -v "can not use command" 2>/dev/null || true; }

echo "### ModelArts preflight inspection: $IMG"
echo

# ---------------------------------------------------------------- uid/gid
echo "## Users / groups (ma-user uid 1000, ma-group gid 100)"
docker run --rm --entrypoint bash "$IMG" -c '
  g=$(awk -F: "\$3==100 {print \$1}" /etc/group | tr "\n" " ")
  u=$(awk -F: "\$3==1000 {print \$1}" /etc/passwd | tr "\n" " ")
  if [ -n "$g" ]; then echo "  gid 100 EXISTS ($g): SKIP groupadd, use useradd -g 100"; else echo "  gid 100 absent: need  groupadd ma-group -g 100"; fi
  if [ -n "$u" ]; then echo "  uid 1000 EXISTS ($u): SKIP useradd (or reuse existing uid)"; else echo "  uid 1000 absent: need  useradd -u 1000 ma-user"; fi
' 2>&1 | FILTER
echo

# ---------------------------------------------------------------- permissions
echo "## Permissions (world-readable => NO chown -R needed)"
docker run --rm --entrypoint bash "$IMG" -c '
  for d in /usr/local/Ascend /usr/local/Ascend/ascend-toolkit/latest /vllm-workspace /usr/local/lib /usr/lib/python3 /home; do
    [ -e "$d" ] && stat -c "  %A  %n" "$d"
  done
' 2>&1 | FILTER
echo "  (if all drwxr-xr-x, ma-user already reads everything -> skip chown -R)"
echo

# ---------------------------------------------------------------- baked ENV
echo "## Baked ENV (persists in non-interactive ModelArts shells)"
docker inspect "$IMG" --format '{{range .Config.Env}}{{println .}}{{end}}' \
  | grep -iE "^(PATH|LD_LIBRARY_PATH|PYTHONPATH|PYTHONUNBUFFERED|PYTHONPYCACHEPREFIX|ASCEND_|ATB_|SOC_VERSION|TOOLCHAIN_HOME|CMAKE_PREFIX_PATH|VLLM)=" | sort \
  | sed "s/^/  /" || echo "  (none of the relevant vars are baked)"
echo

# ---------------------------------------------------------------- Ascend devlib gap
echo "## Ascend devlib gap (non-interactive torch_npu import)"
if docker run --rm --entrypoint bash "$IMG" -c 'python -c "import torch_npu" >/dev/null 2>&1' 2>/dev/null; then
  echo "  -> torch_npu imports OK WITHOUT sourcing: no devlib fix needed"
else
  DEVLIB=/usr/local/Ascend/cann-9.0.0/devlib
  if docker run --rm --entrypoint bash "$IMG" -c "export LD_LIBRARY_PATH=\"\$LD_LIBRARY_PATH:$DEVLIB\"; python -c \"import torch_npu\" >/dev/null 2>&1" 2>/dev/null; then
    echo "  -> DEVLIB GAP FOUND: import fails without devlib, succeeds with it."
    echo "     FIX: add to Dockerfile ->"
    echo "       ENV LD_LIBRARY_PATH=\${LD_LIBRARY_PATH}:$DEVLIB"
  else
    echo "  -> torch_npu not importable even with devlib."
    echo "     (image may lack torch_npu; or driver needed at runtime -> import check inconclusive here)"
  fi
fi
echo

# ---------------------------------------------------------------- editable vllm / WORKDIR
echo "## vllm-ascend editable-vllm / WORKDIR shadow"
docker run --rm --entrypoint bash "$IMG" -c '
  if [ -d /vllm-workspace/vllm ]; then
    echo "  -> /vllm-workspace/vllm EXISTS (editable vllm source root)"
    echo "     DO NOT set WORKDIR /vllm-workspace (shadows import vllm/verl)."
    echo "     Use /vllm-workspace/<repo> or /workspace instead."
  else
    echo "  -> /vllm-workspace/vllm absent: no WORKDIR shadow concern"
  fi
  echo "  base WORKDIR: $(pwd)"
' 2>&1 | FILTER

echo
echo "### Done. Fill assets/Dockerfile.modelarts.template using the findings above."
