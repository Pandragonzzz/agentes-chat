# agentes.chat image: API, WebSocket, workers and the web app in one Bun process.
# Self-hosting runs it with docker-compose.yml; agentes.chat Cloud runs the same image.

# The fonts live files use (ADR 0220): downloaded from the commits scripts/fonts/fonts.lock.json pins, each file
# checked against its SHA-256, then instanced and converted. Cached until the lock or the script changes.
FROM python:3.13-slim AS fonts
# The font sources come from raw.githubusercontent.com. A build on a restricted network passes a
# proxy with --build-arg (deploy/deploy.sh does when HTTP_PROXY/HTTPS_PROXY are set); the values are
# build-time only and never part of the running image.
ARG HTTP_PROXY
ARG HTTPS_PROXY
ARG NO_PROXY
RUN pip install --no-cache-dir --root-user-action=ignore "fonttools[woff]==4.60.1"
COPY scripts/fonts /fonts-src
# The cache mount keeps the downloaded font sources across builds: a dropped connection costs one
# file, not every file. BuildKit is required (deploy.sh builds with DOCKER_BUILDKIT=1).
RUN --mount=type=cache,target=/fonts-cache \
    FONTS_CACHE=/fonts-cache python -I /fonts-src/build.py /fonts-src/fonts.lock.json /fonts

FROM oven/bun:1.4.4
WORKDIR /app
# Build-time proxy for bun install's registry; see the fonts stage. Build-time only.
ARG HTTP_PROXY
ARG HTTPS_PROXY
ARG NO_PROXY
# A named volume mounted on an empty image directory takes its owner: FILES_DIR in docker-compose.yml.
RUN install -d -o bun -g bun /data/files /data/speech
COPY . .
COPY --from=fonts /fonts /app/fonts
RUN bun install --frozen-lockfile \
 && bun run --filter '@agenteschat/web' build \
 && bun build apps/server/runner/main.ts --target=node --banner '#!/usr/bin/env node' --outfile apps/web/dist/runner/agentes-runner.mjs
# The root filesystem can be read-only: the server writes only to /tmp and FILES_DIR, and the
# base image already turns off Bun's transpiler cache (BUN_RUNTIME_TRANSPILER_CACHE_PATH=0).
ENV NODE_ENV=production \
    WEB_DIR=/app/apps/web/dist \
    FONTS_DIR=/app/fonts \
    PORT=3000
USER bun
EXPOSE 3000
HEALTHCHECK --interval=15s --timeout=5s --start-period=120s \
  CMD ["bun", "-e", "fetch('http://127.0.0.1:' + (process.env.PORT || 3000) + '/api/health').then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
# ENTRYPOINT, not CMD, so `docker compose run --rm agentes migrate` reaches main.ts as argv. An
# absolute path: `docker run -w /work … setup` runs it from the directory being set up.
ENTRYPOINT ["bun", "/app/apps/server/src/main.ts"]
