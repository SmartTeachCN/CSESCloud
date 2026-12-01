# syntax=docker/dockerfile:1
#
# CSES Cloud V3 · 容器镜像
#
# 单进程单端口：Express 5 同时提供 /api 与 dist/ 静态资源（SPA 回退）。
# 运行期状态全部落在 /app/data（SQLite + 文件型会话 + 上传/导出），因此必须挂持久卷。
#
# 构建：
#   docker build -t cses-cloud:local .
# 运行：
#   docker run -d -p 8000:8000 -v cses-data:/app/data cses-cloud:local
#
# 说明：
# - node:sqlite 是 Node 22.5+ 内置模块，无需原生编译工具链，故用 alpine 精简镜像；
# - 多阶段构建：前端在 web 阶段产出 dist/，后端只装 production 依赖；
# - 入口先以 root 修正挂载卷属主，再降权到 node(1000:1000) 运行服务进程；
#   /app 对 node 可写（管理后台写回的 server-config.local.js 需要）。
ARG NODE_IMAGE=node:22-alpine

# ── 1. 后端生产依赖 ──────────────────────────────────────────
# 依赖全是纯 JS（bcryptjs/express/multer/qs/js-yaml），与目标架构无关，
# 固定用构建平台编译：多架构构建时不必在 QEMU 里再跑一遍 npm/pnpm。
FROM --platform=$BUILDPLATFORM ${NODE_IMAGE} AS deps
WORKDIR /app
# corepack 按 package.json 的 packageManager 字段拉取 pnpm 10.14.0
ENV COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
    PNPM_HOME=/pnpm \
    PATH=/pnpm:$PATH
RUN corepack enable
COPY package.json pnpm-lock.yaml ./
RUN pnpm install --prod --frozen-lockfile

# ── 2. 前端构建（vite outDir = 仓库根 dist/） ────────────────
# 同理固定在构建平台：产物是静态文件，与运行架构无关，
# arm64 镜像直接复用这份 dist/，避免 QEMU 里跑 vite（慢一个数量级）。
FROM --platform=$BUILDPLATFORM ${NODE_IMAGE} AS web
WORKDIR /app
ENV COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
    PNPM_HOME=/pnpm \
    PATH=/pnpm:$PATH
RUN corepack enable
COPY frontend/package.json frontend/pnpm-lock.yaml ./frontend/
RUN cd frontend && pnpm install --frozen-lockfile
COPY frontend/ ./frontend/
RUN cd frontend && pnpm build && test -f /app/dist/index.html

# ── 3. 运行镜像 ─────────────────────────────────────────────
FROM ${NODE_IMAGE} AS runtime

LABEL org.opencontainers.image.title="CSES Cloud V3" \
      org.opencontainers.image.description="CSES Cloud 智教云平台（Express 5 + Vue 3，单端口 SPA）" \
      org.opencontainers.image.source="https://github.com/SmartTeachCN/CSESCloud" \
      org.opencontainers.image.licenses="AGPL-3.0-or-later"

ENV NODE_ENV=production \
    HOST=0.0.0.0 \
    PORT=8000

WORKDIR /app

# su-exec：入口脚本用它在修正完卷属主后降权到 node，镜像里不带 gosu/sudo
RUN apk add --no-cache su-exec

ARG VERSION=dev
ARG REVISION=unknown
ARG BUILD_DATE=unknown

# 代码与静态资源
COPY --chown=node:node package.json pnpm-lock.yaml schema.sql favicon.ico ./
COPY --chown=node:node server ./server
COPY --chown=node:node scripts ./scripts
COPY --from=deps --chown=node:node /app/node_modules ./node_modules
COPY --from=web --chown=node:node /app/dist ./dist

# 内置数据：仓库跟踪的开发者中心共享应用 / 插件清单。
# 同时留一份种子在 /opt/cses-seed，供「空数据卷」场景在启动时回填。
COPY --chown=node:node data ./data
COPY --chown=node:node data /opt/cses-seed/data
COPY --chown=node:node docker/entrypoint.sh /usr/local/bin/docker-entrypoint.sh

# 构建信息（/api/system/update?action=version 与健康检查会读取）
# 只对单个文件 chown：对整个 /app 递归 chown 会额外产生一份大层，显著增大镜像
RUN printf '{\n  "version": "%s",\n  "tag": "%s",\n  "commit": "%s",\n  "buildTime": "%s",\n  "generator": "docker"\n}\n' \
      "${VERSION}" "${VERSION}" "${REVISION}" "${BUILD_DATE}" > /app/build-info.json \
 && mkdir -p /app/exports \
 && chmod +x /usr/local/bin/docker-entrypoint.sh \
 && chown node:node /app/build-info.json /app/exports

# 入口以 root 启动：只为修正挂载卷属主（Fly.io / K8s 的卷默认 root:root），
# 随后立即降权到 node(1000:1000) 运行服务进程。
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["node", "--disable-warning=ExperimentalWarning", "server/index.js"]

EXPOSE 8000
VOLUME ["/app/data"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD node -e "const http=require('http');const p=process.env.PORT||8000;const r=http.get({host:'127.0.0.1',port:p,path:'/api/system/health',timeout:4000},(res)=>{let b='';res.on('data',(c)=>b+=c);res.on('end',()=>process.exit(res.statusCode===200?0:1))});r.on('error',()=>process.exit(1));r.on('timeout',()=>{r.destroy();process.exit(1)})"
