# Deploying this checkout to a server on the local network

A push to `main` runs CI on GitHub's runners. Once it is green, the computer with the checkout runs
[`deploy-from-mac.sh`](deploy-from-mac.sh): it checks that the commit is main's tip and that its CI
run passed, pushes the commit to the server's bare repository over the local network, and runs
[`deploy/deploy.sh`](../deploy.sh) there. The script builds the commit's image, migrates the
database while the running version still serves, recreates the containers, waits for health, and
goes back to the previous image and commit by itself when the new version doesn't come up. People
open the instance over Tailscale HTTPS: no domain and no published port.

The server never fetches GitHub: the code arrives over the local network from the computer that
deploys. GitHub is the CI gate and the shared source of truth, nothing more; there is no
self-hosted runner and no `Deploy` workflow.

The pieces:

- [`deploy-from-mac.sh`](deploy-from-mac.sh): the deploy, run on the computer with the checkout.
- [`deploy/deploy.sh`](../deploy.sh): the server side, with the migration, the swap and the rollback.
- [`docker-compose.yml`](../../docker-compose.yml): the stack; its `tailscale` profile puts the app
  on the tailnet with a certificate.
- [`SELF_HOSTING.md`](../../SELF_HOSTING.md): every setting, and the same steps by hand.

## What it needs

- The computer that deploys: `git`, `gh` (authenticated for the repository), and SSH access to the
  server.
- The server: a 64-bit Linux machine, 2 vCPU, 4 GB of RAM and 20 GB of disk to start; Docker Engine
  with the Compose v2 plugin, 2.23.1 or newer. Here the register is 3.5 GiB of memory, so `.env`
  sets `AGENTES_MEMORY=2g` (below).
- The server reaches Docker Hub or a mirror, an npm registry or a mirror, and PyPI or a mirror for
  the first build, and Tailscale. It does not need GitHub: the code is pushed over the local
  network.
- A Tailscale account with MagicDNS and HTTPS certificates on (the Tailscale admin console, DNS
  page).

## 1. The server's checkout and the bare repository

If the server can clone from GitHub:

```sh
git clone --branch main https://github.com/<owner>/<repository>.git /srv/agentes
```

If `github.com` is blocked on the server (a proxy on this computer, `<mac-lan-ip>:7897`, reaches it),
clone through that proxy. This is the only time the server needs GitHub:

```sh
git -c http.proxy=http://<mac-lan-ip>:7897 clone --branch main --single-branch \
  https://github.com/<owner>/<repository>.git /srv/agentes
```

Then make the bare repository this computer pushes to, and point the checkout's `origin` at it, so
`deploy.sh`'s `git fetch origin main` never leaves the machine:

```sh
git clone --bare /srv/agentes /srv/agentes.git
cd /srv/agentes
git remote set-url origin /srv/agentes.git
git fetch origin
```

The directory's name is Compose's project name, so the volumes are prefixed with it (`agentes_pgdata`,
`agentes_files`, `agentes_tailscale-state`).

## 2. `.env`

```sh
cd /srv/agentes
(umask 077 && printf 'AGENTES_SECRET=%s\nPOSTGRES_PASSWORD=%s\nPUBLIC_URL=%s\nSOURCE_URL=%s\nAGENTES_IMAGE=agentes:current\nRUN_MIGRATIONS_ON_BOOT=false\nAGENTES_MEMORY=2g\n' \
  "$(openssl rand -base64 48)" "$(openssl rand -hex 24)" "http://127.0.0.1:3000" \
  "https://github.com/<owner>/<repository>" > .env)
```

- `AGENTES_SECRET` signs sessions and encrypts every key a workspace stores (model providers,
  connectors, mailboxes, databases). Back it up apart from the database, and never change it on a
  running instance.
- `POSTGRES_PASSWORD` goes into the database URL, so it stays hex.
- `PUBLIC_URL` starts as `http://127.0.0.1:3000`, for the first boot and the health check. It becomes
  the tailnet address in §5.
- `SOURCE_URL` is where the About screen points for this instance's source (AGPL-3.0 §13).
- `AGENTES_IMAGE=agentes:current` and `RUN_MIGRATIONS_ON_BOOT=false` are what `deploy.sh` requires (it
  checks both): every deploy migrates before the switch, and a rollback runs the previous version on
  a database the newer one may have migrated.
- `AGENTES_MEMORY=2g` leaves memory for Postgres, the panel and the system on a 4 GB server; the app
  brakes at 70% of it. Raise it when the machine has more.

## 3. Images when Docker Hub is blocked

Docker Hub is blocked in some networks. Pull the images from a mirror and give them their own tags,
which `docker-compose.override.yml` then uses:

```sh
pull() { docker pull "$1" && docker tag "$1" "$2"; }
pull docker.m.daocloud.io/oven/bun:1.4.4 oven/bun:1.4.4
pull docker.m.daocloud.io/library/python:3.13-slim python:3.13-slim
pull docker.m.daocloud.io/pgvector/pgvector:0.8.7-pg18 pgvector/pgvector:0.8.7-pg18
pull docker.m.daocloud.io/tailscale/tailscale:v1.102.5 tailscale/tailscale:v1.102.5
```

A server-local, untracked `docker-compose.override.yml` replaces the digest-pinned images with those
tags (Compose reads it automatically; it stays when `deploy.sh` checks out another commit):

```yaml
services:
  postgres:
    image: pgvector/pgvector:0.8.7-pg18
  tailscale:
    image: tailscale/tailscale:v1.102.5
```

The tags are the same versions the compose file pins; only the digests are dropped, for the mirror
copies. When the server reaches Docker Hub directly, delete this file and pull normally.

## 4. The first build

If npm is blocked, point Bun at a mirror with a server-local, untracked `.npmrc` (Bun reads it from
the project root, and `COPY . .` puts it in the build):

```sh
printf 'registry=https://registry.npmmirror.com/\n' > /srv/agentes/.npmrc
```

Keep the two server-local files out of `git status`:

```sh
printf '.npmrc\ndocker-compose.override.yml\n' >> /srv/agentes/.git/info/exclude
```

The fonts stage uses PyPI and `raw.githubusercontent.com`. Run the first build with this computer's
proxy (its proxy must accept connections from the server; Clash's **Allow LAN** does):

```sh
cd /srv/agentes
HTTPS_PROXY=http://<mac-lan-ip>:7897 HTTP_PROXY=http://<mac-lan-ip>:7897 \
  NO_PROXY=localhost,127.0.0.1,postgres,agentes DEPLOY_BUILD_NETWORK=host \
  DOCKER_BUILDKIT=1 bash deploy/deploy.sh
```

`DEPLOY_BUILD_NETWORK=host` runs the build's steps in the server's own network, where the proxy is
reachable; the build container's network is not. `deploy.sh` also passes `HTTP_PROXY`, `HTTPS_PROXY`
and `NO_PROXY` to the build as build arguments: they reach the build's steps and never its running
containers. Both are optional and only for a build that needs the proxy.

The fonts stage keeps its downloaded sources in a BuildKit cache mount (`/fonts-cache`), so a build
that fails on the network resumes where it stopped. `DOCKER_BUILDKIT=1` in the command above is
required for that.

If the server's own path to `raw.githubusercontent.com` is slow or blocked, fetch the sources on this
computer and seed the server's cache:

```sh
HTTPS_PROXY=http://<proxy> deploy/lan/fetch-fonts.sh
```

It downloads every file `scripts/fonts/fonts.lock.json` names through this computer's proxy, checks
each SHA-256, sends them to the server's `/srv/fonts-cache`, and writes them into the BuildKit
`/fonts-cache` mount. The server's build then reads the cache and never fetches a font. Re-run it
after the lock changes. On a Mac whose `python3` is Python.org's (no CA bundle), run it with
`PYTHON=/usr/bin/python3` or `SSL_CERT_FILE=/etc/ssl/cert.pem`.

The fonts stage is cached after it succeeds; later builds reuse it, and `.npmrc` covers npm. The
first build downloads about 2 GB of dependencies and takes a while.

`docker compose ps` then shows `postgres` and `agentes` healthy, and
`curl -fsS http://127.0.0.1:3000/api/health` answers `{"status":"ok",…}`.

## 5. Tailscale

1. In the Tailscale admin console's DNS page, turn on **MagicDNS** and **HTTPS Certificates**.
2. Under **Settings → Keys**, generate an auth key (`tskey-auth-…`; reusable off is fine).
3. Add to `.env`:

   ```sh
   COMPOSE_PROFILES=tailscale
   TS_AUTHKEY=<the key>
   PUBLIC_URL=https://agentes.<tailnet>.ts.net
   ```

   `TS_HOSTNAME` defaults to `agentes`; the address is the node's name with the tailnet's. If you
   don't know it yet, start Tailscale alone and read it:
   `docker compose up -d tailscale`, then
   `docker compose exec -T tailscale tailscale status --json | grep -A1 '"CertDomains"'`.
4. Deploy again. The node joins and serves the app with a Tailscale certificate. Empty
   `TS_AUTHKEY` afterwards: the node keeps its state in the `tailscale-state` volume.
5. From a device signed in to the same tailnet, `curl -fsS https://agentes.<tailnet>.ts.net/api/health`
   answers, and that address opens the app. The first account created owns the instance; sign-up is
   closed after it (`ALLOW_SIGNUP=false`), and people join by invitation.

## 6. This computer

One-time setup:

```sh
ssh-keygen -t ed25519 -C agentes-deploy -f ~/.ssh/agentes-deploy -N ''
ssh-copy-id -i ~/.ssh/agentes-deploy.pub <deploy-user>@<server>
```

`~/.ssh/config` (so `git push lan` and `ssh` use that key):

```
Host agentes-lan
  HostName <server>
  User <deploy-user>
  IdentityFile ~/.ssh/agentes-deploy
  IdentitiesOnly yes
```

The `lan` remote, in the checkout:

```sh
git remote add lan agentes-lan:/srv/agentes.git
```

`gh auth login` once; the deploy script reads the CI run through the GitHub API. In a network where
`api.github.com` needs a proxy, export `HTTPS_PROXY` for the script.

The deploy:

```sh
deploy/lan/deploy-from-mac.sh --wait
```

Without an argument it deploys `HEAD`, which must be the tip of `main` **and pushed to GitHub** (the
CI run it checks is the push-triggered run). `--wait` watches a CI run still in progress;
`CI_WAIT_MINUTES` (default 60) bounds it. `LAN_HOST`, `LAN_PATH` (default `/srv/agentes`) and
`LAN_REMOTE` (default `lan`) override the settings above. A shallow checkout can push new commits on
top of its tip; if a push is refused, `git fetch --unshallow origin` once.

## 7. What a deploy does

- A push to `main` runs CI; the deploy script refuses a commit that is not main's tip or whose
  push-triggered CI run didn't succeed.
- It pushes the commit to `<server>:/srv/agentes.git` over SSH on the local network.
- On the server, `deploy/deploy.sh` fetches that bare repository, refuses a commit not on `main`, and
  waits while a backup's `pg_dump` runs (up to 5 minutes) before migrating.
- It builds `agentes:next`, runs the migrations with the running version still serving, moves
  `agentes:current` to the new image, and brings the services up with `--wait`, past the image's
  120-second health-check start period.
- A version that doesn't become healthy goes back: the previous image is tagged `agentes:current`,
  the checkout returns to the previous commit, and its services are brought up again. The deploy's
  log says so and the command fails.
- The optional `speech` service is built after the app is live and never holds a deploy.

Requests fail for a few seconds while the new container boots, and up to about 25 more while agent
runs finish. A version that never gets healthy keeps the app down for up to 150 seconds more, until
the rollback.

**By hand**, from the server: `cd /srv/agentes && bash deploy/deploy.sh` deploys the bare
repository's `main` tip, without the CI check the script makes.

## 8. Backups and a way back

- **`AGENTES_SECRET`** must be backed up apart from the database: a database restored without it has
  every workspace's stored keys unreadable.
- **The database and the files volume:** the `backup` profile dumps the database to an
  S3-compatible bucket a day (`S3_BACKUP_BUCKET` and the `S3_*` settings; SELF_HOSTING.md, Backups).
  Without a bucket, a panel's scheduled task can do it:
  `docker compose exec -T postgres pg_dump -U agentes -d agentes -Fc > agentes-$(date +%F).dump`
  and the `files` volume (`docker volume ls | grep files`) packed with `tar`.
- **One step back**, from the server, to the version that ran before the current one:

```sh
cd /srv/agentes
git checkout --quiet --detach refs/deploy/previous && docker tag agentes:previous agentes:current
docker compose up --detach --wait $(docker compose config --services | grep -vx speech)
```

Migrations do not reverse: the previous version runs on the migrated database. That is why `ci.yml`
checks that a migration keeps the running version working (`scripts/check-migrations.ts`).

## 9. With BT Panel (or another control panel)

- The stack belongs to Docker Compose, not to the panel: run the commands in the panel's terminal,
  and its Docker page lists the containers. Do not split the services into separate panel apps: the
  app and Postgres share a Compose network and the `files` volume.
- Nothing needs an inbound port: the Tailscale container reaches `agentes:3000` on the Compose
  network and serves HTTPS on the tailnet. The app's published port stays on `127.0.0.1`.
- Do not put the panel's Nginx in front of port 3000 while Tailscale serves the address: a second
  origin is an address the app doesn't trust, and sign-in fails with "Invalid origin". To use a
  domain instead, see SELF_HOSTING.md's nginx and Caddy sections.
- The panel's firewall can stay closed to the internet; Tailscale reaches its coordination servers
  outbound. Keep SSH reachable from the computer that deploys.

## 10. When something is wrong

| What you see | What happened | What to do |
| --- | --- | --- |
| `not the tip of main` | The local commit isn't pushed, or `main` moved. | Push it to `main` (which starts CI), pull, and deploy the tip. |
| `no CI run for … yet` | The commit isn't on `main`, so no push-triggered run exists. | Push to `main`; use `--wait`. |
| `CI failure` | The push-triggered CI run failed. | Read the run the message links; fix and push again. |
| The push is refused | The checkout is shallow, or the server's `main` moved. | `git fetch --unshallow origin`; check the server's bare repository. |
| `Permission denied (publickey)` | The key in `~/.ssh/config` isn't in the server user's `authorized_keys`. | Check `ssh agentes-lan`. |
| The initial clone is very slow | `github.com` is blocked on the server. | Clone through this computer's proxy (§1). |
| Docker pulls fail | Docker Hub is blocked. | Pull the mirror images and keep the override (§3). |
| The build can't fetch fonts or PyPI | The first build needs this computer's proxy. | Run it with `HTTPS_PROXY`/`HTTP_PROXY` (§4). |
| `bun install` can't reach npm | npm is blocked. | The `.npmrc` mirror (§4). |
| `deploy: .env needs AGENTES_IMAGE=agentes:current and RUN_MIGRATIONS_ON_BOOT=false` | The server's `.env` is missing one of the two lines. | Add it exactly (top of `deploy.sh`). |
| "Invalid origin" on sign-in | `PUBLIC_URL` isn't the exact address opened. | Fix it in `.env` and deploy again; list other addresses in `EXTRA_TRUSTED_ORIGINS`. |
| `tailscale` is unhealthy | `TS_AUTHKEY` is expired, revoked or already used, or HTTPS/MagicDNS is off. | A new key and §5; `docker compose logs tailscale`. |
| The app restarts, or Postgres is slow | `AGENTES_MEMORY` is at or above the server's memory. | Lower it; on a 4 GB server, `2g`. |
| The deploy failed and the app is down | The new version didn't get healthy, and the rollback didn't either. | `docker compose logs agentes`; bring the previous image up with §8. |

Every setting is in `.env.example` and SELF_HOSTING.md; the deploy's own checks and limits are at the
top of `deploy/deploy.sh`.
