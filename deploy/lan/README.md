# Deploying this checkout to a server on the local network

A push to `main` runs CI (tests, types, lint, migrations) and the [Image
workflow](../../.github/workflows/image.yml) on GitHub. The Image workflow builds the app image for
**linux/arm64** on GitHub's arm64 runner and uploads it as an artifact. Once both are green, the
computer with the checkout runs [`deploy-from-mac.sh`](deploy-from-mac.sh): it checks that the
commit is main's tip and that CI and the image succeeded, pushes the commit to the server's bare
repository over the local network, downloads the image artifact, loads it on the server, and runs
[`deploy/deploy.sh`](../deploy.sh) there with the loaded image. The server never builds the app and
never fetches GitHub: it runs the image, migrates the database while the running version still
serves, recreates the containers, waits for health, and goes back to the previous image and commit
by itself when the new version doesn't come up. People open the instance over Tailscale HTTPS.

The server's memory is only for running the app and Postgres; the image is built where there is
enough memory (GitHub's runner), so a small machine is fine.

The pieces:

- [`image.yml`](../../.github/workflows/image.yml): the arm64 image and its artifact.
- [`deploy-from-mac.sh`](deploy-from-mac.sh): the deploy, on the computer with the checkout.
- [`deploy/deploy.sh`](../deploy.sh): the server side, with the migration, the swap and the rollback.
- [`docker-compose.yml`](../../docker-compose.yml): the stack; its `tailscale` profile puts the app
  on the tailnet with a certificate.
- [`SELF_HOSTING.md`](../../SELF_HOSTING.md): every setting.

## What it needs

- The computer that deploys: `git`, `gh` (authenticated for the repository), `ssh` and `gzip`.
- The server: a 64-bit **arm64** Linux machine (the image is built for it), Docker Engine with the
  Compose v2 plugin 2.23.1 or newer, and about 20 GB of disk. The database and Tailscale images
  come from Docker Hub or a mirror; the app image arrives from this computer.
- A Tailscale account with MagicDNS and HTTPS certificates on (the Tailscale admin console, DNS
  page).
- The GitHub repository must be public for the arm64 runner. A private repository can set the
  `IMAGE_RUNNER` variable to another arm64 runner; building for arm64 on an x64 runner through
  QEMU is slow and not recommended.
- The server does not need GitHub access, a build toolchain, or a proxy.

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
  brakes at 70% of it.

## 3. The database and Tailscale images

The app image is loaded from this computer's artifact (§6). The `postgres` and `tailscale` services
still come from a registry. If Docker Hub is blocked, pull those two from a mirror and give them
their own tags, which a server-local `docker-compose.override.yml` then uses:

```sh
pull() { docker pull "$1" && docker tag "$1" "$2"; }
pull docker.m.daocloud.io/pgvector/pgvector:0.8.7-pg18 pgvector/pgvector:0.8.7-pg18
pull docker.m.daocloud.io/tailscale/tailscale:v1.104.7 tailscale/tailscale:v1.104.7
```

```yaml
# docker-compose.override.yml, server-local and untracked
services:
  postgres:
    image: pgvector/pgvector:0.8.7-pg18
  tailscale:
    image: tailscale/tailscale:v1.104.7
```

The tags are the same versions the compose file pins; only the digests are dropped, for the mirror
copies. When the server reaches Docker Hub directly, delete this file and pull normally. The app
image is loaded as `agentes:<commit>`; `deploy.sh` tags it `agentes:current`.

## 4. This computer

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

`gh auth login` once; the deploy script reads CI, the image run and its artifact through the GitHub
API. In a network where GitHub needs a proxy, export `HTTPS_PROXY` for the script (the artifact
download follows it). If the proxy is flaky for the API, add `NO_PROXY=api.github.com` to that
export: the API goes direct and only the artifact download uses the proxy.

The deploy:

```sh
deploy/lan/deploy-from-mac.sh --wait
```

Without an argument it deploys `HEAD`, which must be the tip of `main` **and pushed to GitHub** (CI
and the Image workflow run on that push). `--wait` watches CI and the image while they are still
running; `CI_WAIT_MINUTES` (default 60, each) bounds the waits. `LAN_HOST`, `LAN_PATH` (default
`/srv/agentes`) and `LAN_REMOTE` (default `lan`) override the settings above. A shallow checkout can
push new commits on top of its tip; if a push is refused, `git fetch --unshallow origin` once.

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

Until then the app answers only on the server's loopback. Reach it through an SSH tunnel:
`ssh -L 3000:127.0.0.1:3000 agentes-lan`, then open `http://127.0.0.1:3000` (the `PUBLIC_URL` in
§2 matches that origin).

## 6. What a deploy does

- A push to `main` runs CI and the Image workflow on GitHub, in parallel. The deploy script refuses
  a commit that is not main's tip, whose push-triggered CI run didn't succeed, or whose Image run
  didn't succeed.
- It pushes the commit to `<server>:/srv/agentes.git` over SSH on the local network.
- It downloads the Image workflow's `agentes-image-<commit>` artifact, streams it to the server's
  `docker load` (the image is tagged `agentes:<commit>`), and runs `deploy/deploy.sh` with
  `DEPLOY_IMAGE=local:agentes:<commit>`.
- On the server, `deploy/deploy.sh` fetches the bare repository, refuses a commit not on `main`, and
  waits while a backup's `pg_dump` runs (up to 5 minutes) before migrating.
- It tags the loaded image `agentes:next`, runs the migrations with the running version still
  serving, moves `agentes:current` to it, and brings the services up with `--wait`, past the image's
  120-second health-check start period.
- A version that doesn't become healthy goes back: the previous image is tagged `agentes:current`,
  the checkout returns to the previous commit, and its services are brought up again. The deploy's
  log says so and the command fails.
- The optional `speech` service is built on the server after the app is live and never holds a
  deploy; it is off unless its profile is on.

Requests fail for a few seconds while the new container boots, and up to about 25 more while agent
runs finish. A version that never gets healthy keeps the app down for up to 150 seconds more, until
the rollback.

**By hand**, from the server: with an image already loaded, `cd /srv/agentes &&
DEPLOY_IMAGE=local:agentes:<commit> bash deploy/deploy.sh <commit>` does the same; without
`DEPLOY_IMAGE`, `deploy.sh` builds the image on the server instead (needs BuildKit and enough
memory).

## 7. Backups and a way back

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

## 8. With BT Panel (or another control panel)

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

## 9. When something is wrong

| What you see | What happened | What to do |
| --- | --- | --- |
| `not the tip of main` | The local commit isn't pushed, or `main` moved. | Push it to `main` (which starts CI and the image), pull, and deploy the tip. |
| `no CI run … yet` / `no Image run … yet` | The commit isn't on `main`, so no push-triggered run exists. | Push to `main`; use `--wait`. |
| `CI failure` / `the image run failure` | The run the message links failed. | Read it; fix and push again. |
| The image build fails on its fonts or npm | GitHub's runner reaches both; the failure is the code or a locked file. | Read the Image run's log. |
| The artifact is missing | It expired (14 days) or the run was superseded. | Push again or rerun the Image workflow for the commit. |
| `docker load` fails | The server is out of disk, or the stream was cut. | Free disk; run the deploy again (it re-downloads). |
| A push is refused / the checkout is shallow | The server's `main` moved. | `git fetch --unshallow origin`; check the bare repository. |
| `Permission denied (publickey)` | The key in `~/.ssh/config` isn't in the server user's `authorized_keys`. | Check `ssh agentes-lan`. |
| "Invalid origin" on sign-in | `PUBLIC_URL` isn't the exact address opened. | Fix it in `.env` and deploy again; other addresses go in `EXTRA_TRUSTED_ORIGINS`. |
| `tailscale` is unhealthy | `TS_AUTHKEY` is expired, revoked or already used, or HTTPS/MagicDNS is off. | A new key and §5; `docker compose logs tailscale`. |
| The app restarts, or Postgres is slow | `AGENTES_MEMORY` is at or above the server's memory. | Lower it; on a 4 GB server, `2g`. |
| The deploy failed and the app is down | The new version didn't get healthy, and the rollback didn't either. | `docker compose logs agentes`; bring the previous image up with §7. |

Every setting is in `.env.example` and SELF_HOSTING.md; the deploy's own checks and limits are at the
top of `deploy/deploy.sh`.
