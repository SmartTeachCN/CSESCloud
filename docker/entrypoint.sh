#!/bin/sh
# CSES Cloud 容器入口
#
# 职责：
#   1. 补齐运行期目录（会话 / 上传 / 导出 / 更新备份等）；
#   2. 数据卷为空时，把镜像内置的开发者中心共享应用与插件清单回填进去；
#   3. 挂载卷属主不是 UID 1000 时修正（Fly.io / K8s 的卷默认 root:root）；
#   4. 降权到 node(1000:1000) 后 exec 真正的服务进程（保证 PID 1 能收到 SIGTERM）。
set -eu

APP_ROOT="${APP_ROOT:-/app}"
DATA_DIR="${APP_ROOT}/data"
EXPORTS_DIR="${APP_ROOT}/exports"
SEED_DIR="${CSES_SEED_DIR:-/opt/cses-seed/data}"
TARGET_UID="${CSES_UID:-1000}"
TARGET_GID="${CSES_GID:-1000}"

is_root=0
[ "$(id -u)" = "0" ] && is_root=1

# 修正属主需要 root；非 root 启动时只做建目录（失败会直接暴露权限问题，不静默吞掉）
mkdir -p \
  "${DATA_DIR}/sessions" \
  "${DATA_DIR}/dev/apps" \
  "${DATA_DIR}/dev/plugins" \
  "${DATA_DIR}/dev-users" \
  "${DATA_DIR}/ai-shots" \
  "${DATA_DIR}/ai-uploads" \
  "${DATA_DIR}/avatars" \
  "${DATA_DIR}/update" \
  "${EXPORTS_DIR}"

# 数据卷首次挂载为空时，补回镜像自带的共享应用 / 插件。
# 用 tar 管道而非 cp：BusyBox 与 GNU coreutils 行为一致，且不会有 "dir/." 的兼容问题。
seeded=0
if [ -d "${SEED_DIR}/dev" ]; then
  for sub in apps plugins; do
    seed_sub="${SEED_DIR}/dev/${sub}"
    target_sub="${DATA_DIR}/dev/${sub}"
    [ -d "${seed_sub}" ] || continue
    if [ -z "$(ls -A "${target_sub}" 2>/dev/null || true)" ]; then
      echo "[entrypoint] 回填内置 ${sub} 清单 → ${target_sub}"
      if tar -C "${seed_sub}" -cf - . 2>/dev/null | tar -C "${target_sub}" -xf - 2>/dev/null; then
        seeded=1
      else
        echo "[entrypoint] 警告：${sub} 回填失败（不影响服务启动）"
      fi
    fi
  done
fi

# 降权前修正属主。注意不能只看数据卷顶层属主：
#   - 卷首次挂到 root:root（Fly.io / K8s）→ 整卷递归修正；
#   - 卷顶层属主已经是 1000（Docker 匿名/命名卷会继承镜像属主）→ 上面以 root
#     mkdir 出来的子目录仍是 root 所有，必须逐个修，否则应用写 dev-users 会 EACCES；
#   - 回填过内置清单 → 递归修正 dev 目录。
if [ "${is_root}" = "1" ]; then
  current_uid="$(stat -c '%u' "${DATA_DIR}" 2>/dev/null || echo 0)"
  if [ "${current_uid}" != "${TARGET_UID}" ]; then
    echo "[entrypoint] 数据卷属主 ${current_uid} ≠ ${TARGET_UID}，整卷修正"
    chown -R "${TARGET_UID}:${TARGET_GID}" "${DATA_DIR}" 2>/dev/null || true
  else
    for sub in sessions dev dev/apps dev/plugins dev-users ai-shots ai-uploads avatars update; do
      chown "${TARGET_UID}:${TARGET_GID}" "${DATA_DIR}/${sub}" 2>/dev/null || true
    done
    if [ "${seeded}" = "1" ]; then
      chown -R "${TARGET_UID}:${TARGET_GID}" "${DATA_DIR}/dev" 2>/dev/null || true
    fi
  fi
  chown -R "${TARGET_UID}:${TARGET_GID}" "${EXPORTS_DIR}" 2>/dev/null || true
fi

# 平台（Cloud Run / Zeabur / Koyeb 等）通常注入 PORT，这里只做兜底
export HOST="${HOST:-0.0.0.0}"
export PORT="${PORT:-8000}"

echo "[entrypoint] CSES Cloud 启动：HOST=${HOST} PORT=${PORT} DATA=${DATA_DIR}"

if [ "${is_root}" = "1" ]; then
  # su-exec 随镜像安装（见 Dockerfile），比 su 更轻、不会开子 shell
  exec su-exec "${TARGET_UID}:${TARGET_GID}" "$@"
fi
exec "$@"
