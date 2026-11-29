#!/usr/bin/env bash
# Deploys a commit of main that GitHub CI passed to a server on the local network. GitHub's arm64
# runner builds the image (the Image workflow); this machine downloads that artifact, loads it on
# the server and runs deploy/deploy.sh there with the loaded image. The server neither builds nor
# fetches GitHub. deploy.sh migrates while the running version serves, swaps, waits for health and
# rolls back by itself (the top of that file).
#
# Needs gh (for CI, the image run and its artifact), ssh and gzip; no Docker on this machine.
#
# Usage: deploy/lan/deploy-from-mac.sh [<sha>] [--wait]
#
#   <sha>     a full commit that is main's tip (default: HEAD)
#   --wait    wait for CI and the image while they are still in progress instead of stopping
#
# Settings, from the environment:
#   LAN_HOST         SSH destination (a ~/.ssh/config Host alias, or user@host);
#                    default: the host of the `lan` git remote
#   LAN_PATH         the server's checkout (default /srv/agentes)
#   LAN_REMOTE       the git remote pushed to (default lan)
#   CI_WAIT_MINUTES  how long --wait watches CI and the image (default 60, each)
#
# Setup is in deploy/lan/README.md: a `lan` remote to <host>:<checkout>.git, the server's checkout
# fetching from that bare repository, and an SSH key that reaches it.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

sha_arg=""
wait=false
for arg in "$@"; do
  case $arg in
    --wait) wait=true ;;
    -h | --help) sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "deploy: unknown option: $arg" >&2; exit 2 ;;
    *)
      [ -z "$sha_arg" ] || { echo "deploy: more than one commit" >&2; exit 2; }
      sha_arg=$arg
      ;;
  esac
done

command -v gh > /dev/null || { echo "deploy: gh is missing (https://cli.github.com)" >&2; exit 2; }
command -v ssh > /dev/null || { echo "deploy: ssh is missing" >&2; exit 2; }

sha=$(git rev-parse --verify "${sha_arg:-HEAD}^{commit}")
[[ $sha =~ ^[0-9a-f]{40}$ ]] || { echo "deploy: not a full commit: $sha" >&2; exit 2; }

remote=${LAN_REMOTE:-lan}
path=${LAN_PATH:-/srv/agentes}
[[ $path =~ ^/[A-Za-z0-9._/-]+$ ]] || { echo "deploy: LAN_PATH is not absolute: $path" >&2; exit 2; }

host=${LAN_HOST:-}
if [ -z "$host" ]; then
  url=$(git remote get-url "$remote" 2> /dev/null || true)
  [ -n "$url" ] || {
    echo "deploy: no '$remote' remote; add one: git remote add $remote <ssh-host>:$path.git" >&2
    exit 2
  }
  case $url in
    *:*) host=${url%%:*} ;;
    *)
      echo "deploy: '$remote' is not <host>:<path> ($url)" >&2
      exit 2
      ;;
  esac
fi

repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
[ -n "$repo" ] || { echo "deploy: cannot tell the GitHub repository" >&2; exit 2; }

# The tip of main only: an older green commit is a rollback, which deploy/deploy.sh's
# refs/deploy/previous handles. main...sha is "identical" when sha is main's tip.
state=$(gh api "repos/$repo/compare/main...$sha" --jq .status)
if [ "$state" != identical ]; then
  echo "deploy: ${sha:0:7} is not the tip of main ($state); pull main and deploy its tip" >&2
  exit 1
fi

# The latest push-triggered CI run of that commit; a manual run gives no deploy.
run_info() {
  gh run list --repo "$repo" --workflow ci.yml --commit "$sha" --limit 20 \
    --json databaseId,status,conclusion,event,url \
    --jq '[.[] | select(.event == "push")][0] | [.databaseId, .status, (.conclusion // "-"), .url] | @tsv' |
    head -1
}
info=$(run_info)
[ -n "$info" ] || { echo "deploy: no CI run for ${sha:0:7} yet; push it to the main branch first" >&2; exit 1; }
IFS=$'\t' read -r run status conclusion url <<< "$info"

if [ "$status" != completed ]; then
  if [ "$wait" != true ]; then
    echo "deploy: CI is $status: $url (run again with --wait, or wait and retry)" >&2
    exit 1
  fi
  minutes=${CI_WAIT_MINUTES:-60}
  deadline=$((SECONDS + minutes * 60))
  echo "deploy: waiting for CI ($url)"
  while [ "$status" != completed ]; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "deploy: CI is still $status after $minutes minutes: $url" >&2
      exit 1
    fi
    sleep 20
    info=$(gh run view "$run" --repo "$repo" --json status,conclusion,url --jq \
      '[.status, (.conclusion // "-"), .url] | @tsv' 2> /dev/null || true)
    [ -n "$info" ] && IFS=$'\t' read -r status conclusion url <<< "$info"
  done
fi
[ "$conclusion" = success ] || { echo "deploy: CI $conclusion: $url" >&2; exit 1; }

if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
  echo "deploy: this checkout is shallow; if the push is refused, run git fetch --unshallow origin" >&2
fi

# The Image workflow's artifact for the same commit: GitHub's arm64 runner built it.
image_info=$(gh run list --repo "$repo" --workflow image.yml --commit "$sha" --limit 20 \
  --json databaseId,status,conclusion,event,url \
  --jq '[.[] | select(.event == "push")][0] | [.databaseId, .status, (.conclusion // "-"), .url] | @tsv' |
  head -1)
[ -n "$image_info" ] || { echo "deploy: no Image run for ${sha:0:7} yet; push it to main first" >&2; exit 1; }
IFS=$'\t' read -r image_run image_status image_conclusion image_url <<< "$image_info"

if [ "$image_status" != completed ]; then
  if [ "$wait" != true ]; then
    echo "deploy: the image is $image_status: $image_url (run again with --wait, or wait and retry)" >&2
    exit 1
  fi
  minutes=${CI_WAIT_MINUTES:-60}
  deadline=$((SECONDS + minutes * 60))
  echo "deploy: waiting for the image ($image_url)"
  while [ "$image_status" != completed ]; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "deploy: the image is still $image_status after $minutes minutes: $image_url" >&2
      exit 1
    fi
    sleep 20
    image_info=$(gh run view "$image_run" --repo "$repo" --json status,conclusion,url --jq \
      '[.status, (.conclusion // "-"), .url] | @tsv' 2> /dev/null || true)
    [ -n "$image_info" ] && IFS=$'\t' read -r image_status image_conclusion image_url <<< "$image_info"
  done
fi
[ "$image_conclusion" = success ] || { echo "deploy: the image run $image_conclusion: $image_url" >&2; exit 1; }

echo "deploy: ${sha:0:7} passed CI and has its image; pushing to $remote"
git push --quiet "$remote" "$sha:refs/heads/main"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
echo "deploy: downloading the image artifact"
downloaded=false
for attempt in 1 2 3 4 5; do
  rm -rf "${tmp:?}"/*
  if gh run download "$image_run" --repo "$repo" --name "agentes-image-$sha" --dir "$tmp"; then
    downloaded=true
    break
  fi
  [ "$attempt" -eq 5 ] && break
  echo "deploy: the artifact download failed; retrying in 5s ($attempt/5)" >&2
  sleep 5
done
[ "$downloaded" = true ] || { echo "deploy: could not download the image artifact" >&2; exit 1; }
echo "deploy: loading the image on $host"
gzip -dc "$tmp/agentes-image.tar.gz" | ssh "$host" 'docker load'

# The path and the commit are validated above and quoted for the remote shell; expanding them here
# is intended.
# shellcheck disable=SC2029
ssh "$host" "cd '$path' && DEPLOY_IMAGE='local:agentes:$sha' bash deploy/deploy.sh '$sha'"
