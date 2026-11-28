# Deploying this checkout on a server in a private network

A push to `main` runs CI; when it passes, the [Deploy workflow](../../.github/workflows/deploy.yml)
opens SSH to a server GitHub's own runners can't reach (a `192.168.x.x` address, say) and runs
[`deploy/deploy.sh`](../deploy.sh) there. The script builds the commit's image, migrates the database
while the running version still serves, recreates the containers, waits for health, and goes back to
the previous image and commit by itself when the new version doesn't come up. People open the
instance over Tailscale HTTPS: no domain and no published port.

The pieces:

- [`.github/workflows/deploy.yml`](../../.github/workflows/deploy.yml): the job, its secrets and its
  variables.
- [`deploy/deploy.sh`](../deploy.sh): the deploy on the server, with the checks and the rollback.
- [`docker-compose.yml`](../../docker-compose.yml): the stack; its `tailscale` profile puts the app on
  the tailnet with a certificate.
- [`SELF_HOSTING.md`](../../SELF_HOSTING.md): every setting, and the same steps by hand.

The Deploy workflow must be on the default branch before GitHub runs it: a `workflow_run` workflow is
taken from the default branch, so merge it into `main` first.

## What it needs

- A 64-bit Linux server, 2 vCPU, 4 GB of RAM and 20 GB of disk to start. The image build downloads
  about 2 GB of dependencies.
- Docker Engine with the Compose v2 plugin, 2.23.1 or newer. A control panel (BT Panel, for example)
  can install both from its Docker application; otherwise use Docker's own packages.
- Git, and outbound HTTPS to GitHub, the package registries, Tailscale and the model providers.
- A Tailscale account with MagicDNS and HTTPS certificates on (the Tailscale admin console, DNS page).
- A self-hosted GitHub Actions runner in the same network as the server. It runs this workflow only;
  CI stays on GitHub's runners.

GitHub disables workflows in a fork until they are enabled: open the repository's **Actions** tab and
press **I understand my workflows, go ahead and enable them**. CI is the repository's full suite; on a
private fork it uses that repository's Actions minutes.

## 1. The server's checkout

```sh
sudo mkdir -p /srv/agentes && sudo chown "$USER":"$USER" /srv/agentes
git clone https://github.com/<owner>/<repository>.git /srv/agentes
cd /srv/agentes
```

The directory's name is Compose's project name, so the volumes are prefixed with it (`agentes_pgdata`,
`agentes_files`, `agentes_tailscale-state`). `deploy.sh` runs `git fetch origin main` by itself; a private
repository needs a read-only deploy key on the server
(`git remote set-url origin git@github.com:<owner>/<repository>.git`, the key in `~/.ssh`).

The SSH user that deploys must own this checkout, write `.env` beside it, and run Docker (be in the
`docker` group, or be root).

## 2. `.env`

```sh
cd /srv/agentes
(umask 077 && printf 'AGENTES_SECRET=%s\nPOSTGRES_PASSWORD=%s\nPUBLIC_URL=%s\nCOMPOSE_PROFILES=tailscale\nTS_AUTHKEY=%s\nAGENTES_IMAGE=agentes:current\nRUN_MIGRATIONS_ON_BOOT=false\n' \
  "$(openssl rand -base64 48)" "$(openssl rand -hex 24)" "https://agentes.<tailnet>.ts.net" "<tailscale auth key>" > .env)
```

- `AGENTES_SECRET` signs sessions and encrypts every key a workspace stores (model providers,
  connectors, mailboxes, databases). Back it up apart from the database, and never change it on a
  running instance.
- `POSTGRES_PASSWORD` goes into the database URL, so it stays hex.
- `PUBLIC_URL` is the exact address people open: `https://<TS_HOSTNAME>.<tailnet>.ts.net`, with
  `TS_HOSTNAME` defaulting to `agentes`. Sign-in, the only browser origin allowed to change anything,
  and every link the app sends come from it.
- `AGENTES_IMAGE=agentes:current` and `RUN_MIGRATIONS_ON_BOOT=false` are what `deploy.sh` requires (it
  checks both): every deploy migrates before the switch, and a rollback runs the previous version on
  a database the newer one may have migrated.
- `TS_AUTHKEY` joins the tailnet on the first start. Empty it once the node has joined: it keeps its
  state in the `tailscale-state` volume, and the key is shown only once.
- On a 4 GB server add `AGENTES_MEMORY=3g`: the default cap is `8g`, above the machine's memory, and
  the app should brake before the kernel does.

Don't know the tailnet's name yet? Start Tailscale alone, read the name it got, then write
`PUBLIC_URL` and empty `TS_AUTHKEY`:

```sh
docker compose up -d tailscale
docker compose exec -T tailscale tailscale status --json | grep -A1 '"CertDomains"'
```

The name it prints (for example `agentes.tail1234.ts.net`) with `https://` in front is `PUBLIC_URL`.

## 3. The first deploy

```sh
cd /srv/agentes
bash deploy/deploy.sh
```

No argument deploys `origin/main`'s tip. The first build downloads the dependencies and takes a few
minutes; the script then migrates, recreates the containers and waits for the app's health check.
`docker compose ps` shows `postgres`, `agentes` and `tailscale` healthy. The HTTPS certificate can
take another minute.

From a device signed in to the same tailnet (the server's own host may not resolve its userspace
Tailscale address):

```sh
curl -fsS https://agentes.<tailnet>.ts.net/api/health
```

Open that address and create the first account: it owns the instance. Sign-up is closed after it
(`ALLOW_SIGNUP=false`), and people join by invitation (SELF_HOSTING.md, Sign-up).

## 4. The runner

1. Repository → **Settings → Actions → Runners → New self-hosted runner**, Linux x86-64. The page
   prints the download and configuration commands for this repository.
2. Give it the label `lan` (`./config.sh --url … --token … --labels lan`). The workflow runs on
   `["self-hosted","lan"]` unless `DEPLOY_RUNNER` says otherwise.
3. Install it as a service (`sudo ./svc.sh install <user>`, `sudo ./svc.sh start`).

The runner can live on the server itself or on another machine in the same network. It needs `ssh`
and nothing else: the build runs on the server.

**Keep CI off this runner.** `ci.yml`'s jobs use the repository variable `CI_RUNNER`; do not set it to
this runner. On a public repository a pull request's code runs the `pull_request` workflow, and
GitHub's own runners are the right place for that, not a machine inside this network. The deploy
workflow never runs pull request code: it is triggered only by a green push to `main` or by hand
from `main`.

## 5. The key and the settings

On any machine:

```sh
ssh-keygen -t ed25519 -C agentes-deploy -f ~/.ssh/agentes-deploy -N ''
ssh-copy-id -i ~/.ssh/agentes-deploy.pub <deploy-user>@<server>
ssh-keyscan -p <port> <server> > agentes-known_hosts
```

**Secrets** (Settings → Secrets and variables → Actions → Secrets):

| Secret | Value |
| --- | --- |
| `DEPLOY_HOST` | The server's address in the private network. |
| `DEPLOY_USER` | The user whose key was just installed. |
| `DEPLOY_SSH_KEY` | The contents of `~/.ssh/agentes-deploy` (the private key). |
| `DEPLOY_KNOWN_HOSTS` | Recommended: the contents of `agentes-known_hosts`. Without it the first connection is accepted on trust. |

**Variables** (the same page → Variables):

| Variable | Default | What it does |
| --- | --- | --- |
| `DEPLOY_PORT` | `22` | The SSH port. |
| `DEPLOY_PATH` | `/srv/agentes` | The server's checkout. |
| `DEPLOY_RUNNER` | `["self-hosted","lan"]` | A JSON list of the runner's labels. |
| `DEPLOY_FORCED_COMMAND` | | `true` when `authorized_keys` restricts the key to the script (below). |

**An approval before each deploy** (optional): Settings → Environments → New environment
`production`, with required reviewers. The job names that environment, so a deploy waits for them.

**Branch protection** (recommended): require CI's **CI result** check on `main`. The deploy runs the
default branch's own copy of the workflow, so a protected `main` is also what protects the key.

To keep the key from opening a shell, restrict it to the script in the server's
`~/.ssh/authorized_keys` (the pattern at the top of `deploy/deploy.sh`):

```
command="/srv/agentes/deploy/deploy.sh $SSH_ORIGINAL_COMMAND",restrict <the public key line>
```

and set the `DEPLOY_FORCED_COMMAND` variable to `true`: the job then sends only the commit SHA. The
script refuses anything that is not a commit on `main`. Adjust the path if `DEPLOY_PATH` differs.

## 6. What a deploy does

- A push to `main` runs CI. When CI passes, Deploy starts on the self-hosted runner (the
  `workflow_run` trigger).
- The job SSHes to the server and runs `deploy/deploy.sh <sha>` in `DEPLOY_PATH`.
- The script fetches `origin main` and refuses a commit that is not on `main`, or one older than the
  checkout. While a backup's `pg_dump` runs it waits (up to 5 minutes) before migrating.
- It builds `agentes:next`, runs the migrations with the running version still serving, moves
  `agentes:current` to the new image, and brings the services up with `--wait`, past the image's
  120-second health-check start period.
- A version that doesn't become healthy goes back: the previous image is tagged `agentes:current`,
  the checkout returns to the previous commit, and its services are brought up again. The deploy's
  log says so and the job fails.
- The optional `speech` service is built after the app is live and never holds a deploy.

Requests fail for a few seconds while the new container boots, and up to about 25 more while agent
runs finish. A version that never gets healthy keeps the app down for up to 150 seconds more, until
the rollback.

**By hand:** Actions → Deploy → Run workflow, from `main`, with a full commit SHA or empty for
`main`'s tip. The same command works from a machine in the network:

```sh
ssh <deploy-user>@<server> "cd /srv/agentes && bash deploy/deploy.sh"
```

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
  outbound. Keep SSH reachable from the runner.
- A panel cron job is a fallback for the runner: `cd /srv/agentes && bash deploy/deploy.sh` runs the
  same deploy, but it doesn't wait for CI.

## 9. When something is wrong

| What you see | What happened | What to do |
| --- | --- | --- |
| The Deploy job stays queued | No runner with every label is online. | Settings → Actions → Runners: the runner is Idle, and its labels include `lan` (or set `DEPLOY_RUNNER`). |
| `deploy: not on main` | The SHA isn't on `main` (a manual run with another branch's commit). | Merge it, or deploy `main`'s tip. |
| `deploy: .env needs AGENTES_IMAGE=agentes:current and RUN_MIGRATIONS_ON_BOOT=false` | The server's `.env` is missing one of the two lines. | Add it exactly (top of `deploy/deploy.sh`). |
| `Permission denied (publickey)` | The key in `DEPLOY_SSH_KEY` isn't in the user's `authorized_keys`, or the user or port is wrong. | Check `ssh -i <key> -p <port> <user>@<host>`. |
| `docker: command not found`, or Compose older than 2.23.1 | Docker or the Compose plugin is missing or old. | Install or upgrade Docker; `docker compose version --short`. |
| "Invalid origin" on sign-in | `PUBLIC_URL` isn't the exact address opened. | Fix it in `.env` and deploy again; list other addresses in `EXTRA_TRUSTED_ORIGINS`. |
| The HTTPS address doesn't answer | The tailnet's HTTPS certificates are off, or the certificate is still being issued. | Enable HTTPS on the DNS page of the admin console; `docker compose logs tailscale`. |
| `tailscale` is unhealthy and the deploy rolls back | `TS_AUTHKEY` is expired, revoked or already used, or the hostname is taken. | Generate a new auth key and deploy again; `docker compose logs tailscale`. |
| The app restarts, or Postgres is slow | `AGENTES_MEMORY` is at or above the server's memory. | `AGENTES_MEMORY=3g` on a 4 GB server. |
| The deploy failed and the app is down | The new version didn't get healthy, and the rollback didn't either. | `docker compose logs agentes`; bring the previous image up with the commands in §7. |

Every setting is in `.env.example` and SELF_HOSTING.md; the deploy's own checks and limits are at the
top of `deploy/deploy.sh`.
