#!/usr/bin/env bash
# Downloads the font sources the image's fonts stage needs on this computer (where a proxy can
# reach raw.githubusercontent.com), checks every file against scripts/fonts/fonts.lock.json, sends
# them to the server, and seeds its BuildKit cache. The server's build then reads the fonts from
# the cache instead of fetching them, which matters when its own path to GitHub is slow or blocked.
#
# Usage: deploy/lan/fetch-fonts.sh
#
# Settings, from the environment:
#   LAN_HOST         SSH destination (a ~/.ssh/config Host alias, or user@host);
#                    default: the host of the `lan` git remote
#   LAN_REMOTE       the git remote whose host is used (default lan)
#   FONTS_CACHE_DIR  where this computer keeps the sources (default fonts-cache)
#   FONTS_SERVER_DIR where the server keeps them (default /srv/fonts-cache)
#
# Set HTTPS_PROXY (and HTTP_PROXY) when this computer needs the proxy for GitHub. The server's
# Docker must use BuildKit: the cache mount is what the fonts stage and the seed build share.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

remote=${LAN_REMOTE:-lan}
cache=${FONTS_CACHE_DIR:-fonts-cache}
server_dir=${FONTS_SERVER_DIR:-/srv/fonts-cache}
host=${LAN_HOST:-}
if [ -z "$host" ]; then
  url=$(git remote get-url "$remote" 2> /dev/null || true)
  [ -n "$url" ] || {
    echo "fonts: no '$remote' remote; add one: git remote add $remote <ssh-host>:/srv/agentes.git" >&2
    exit 2
  }
  case $url in
    *:*) host=${url%%:*} ;;
    *)
      echo "fonts: '$remote' is not <host>:<path> ($url)" >&2
      exit 2
      ;;
  esac
fi

mkdir -p "$cache"
PYTHON=${PYTHON:-python3}
"$PYTHON" - "$cache" <<'PY'
import json
import os
import sys

sys.path.insert(0, "scripts/fonts")
import build

cache = sys.argv[1]
os.environ["FONTS_CACHE"] = cache
with open("scripts/fonts/fonts.lock.json") as f:
    data = json.load(f)
for entry in data["fonts"]:
    for name in build.sources(entry):
        build.checked(entry, name)
    print(entry["id"], "ok", file=sys.stderr)
PY

echo "fonts: sending $cache to $host:$server_dir"
# The server directory is the value this script chose and is quoted for the remote shell; expanding
# it here is intended.
# shellcheck disable=SC2029
tar czf - -C "$cache" . | ssh "$host" "mkdir -p '$server_dir' && tar xzf - -C '$server_dir'"

echo "fonts: seeding the server's BuildKit cache"
# Same for the seed build: the directory is quoted for the remote shell.
# shellcheck disable=SC2029
ssh "$host" "cd '$server_dir' && printf '%s\n' 'FROM python:3.13-slim' 'COPY . /seed' 'RUN --mount=type=cache,target=/fonts-cache cp -n /seed/* /fonts-cache/' | DOCKER_BUILDKIT=1 docker build -f - -t fonts-seed . >/dev/null && docker image rm fonts-seed >/dev/null"
echo "fonts: ready"
