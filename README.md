# devops-deploy

One `deploy` command for every project on our Ubuntu servers. It pulls the latest code and redoes
only what the new commits touched:

| What changed                         | What runs                                                       |
|--------------------------------------|-----------------------------------------------------------------|
| dependency manifests                 | `pip install`, `composer install`, `npm ci`                     |
| migration files                      | a database backup first (if backups are on for the project)     |
| server code                          | migrations, then a service restart and a health check            |
| frontend code                        | a build into a temp folder, swapped in only when it succeeds     |
| nothing                              | nothing                                                         |

Supported stacks, combinable in one repo (e.g. `STACKS="python node"`):

- **python**: virtualenv, `requirements.txt`, Alembic (detected from `alembic.ini`), systemd service
- **node**: Angular / React / Vite builds (static, or a Node server with `NODE_IS_SERVICE=true`)
- **laravel**: Composer, Vite assets, `artisan migrate --force`, `artisan optimize`, queue restart, PHP-FPM reload

Modeled on [devops-laravel](https://github.com/kingtech-solutions-io/devops-laravel) (helpers, per-app
config files, a builder per app type) and on the `deploy.sh` of fullstackfs-tools, whose safety
checks it keeps:

- **one deploy at a time** per app (a `flock` lock)
- **refuses to deploy over uncommitted changes** to tracked files on the server
- **fast-forward-only pulls**: stops if the server's history diverged from the remote
- **frontend builds go into a temp folder** and are swapped in only on success (the old one is kept as `-prev`)
- **a bad migration stops the deploy before the restart**, so the old process keeps serving
- **a health check after the restart**, with the service's journal printed if it fails
- **a rollback command printed** at the end (and a database restore command when migrations ran)

Unlike devops-laravel, deploys happen **in place** in the git checkout (no `releases/` folders and
symlink switch). That is what fullstackfs already does, and it works for any stack.

## Layout

```
bin/deploy                 the entry point
lib/helpers.sh             output, dry-run aware command runner, lock, .env reader
lib/config.sh              config discovery, defaults, validation
lib/git.sh                 fast-forward pull, change detection
lib/backup.sh              pg_dump / mysqldump / tar, retention, S3 upload
lib/service.sh             systemd restart/reload, health check, hooks
stacks/{python,node,laravel}.sh
examples/                  fullstackfs.conf, laravel.conf, deploy.conf.example (every setting)
apps/                      server-local configs (git-ignored), used by `deploy <app>`
tests/run_tests.sh         end-to-end tests with stand-in commands
```

## Adding it to a project

Choose one of the two setups.

### A. One copy per server in `/opt/devops` (recommended)

Every app on the server shares one toolkit, and each app's config lives on the server. This is the
devops-laravel model.

```bash
sudo git clone git@github.com:<org>/devops-deploy.git /opt/devops
sudo ln -s /opt/devops/bin/deploy /usr/local/bin/deploy
sudo cp /opt/devops/examples/fullstackfs.conf /opt/devops/apps/fullstackfs.conf   # then edit it
deploy fullstackfs --dry-run
```

Update the toolkit with `sudo git -C /opt/devops pull`.

### B. As a git submodule of the project

The toolkit version is pinned with the app, and the config is committed in the repo.

```bash
git submodule add git@github.com:<org>/devops-deploy.git devops
cp devops/examples/deploy.conf.example deploy.conf    # edit, then commit both
```

On the server, run `/opt/<app>/devops/bin/deploy` from the app folder (it picks up `./deploy.conf`),
or pass `--config /opt/<app>/deploy.conf`. `git submodule update --init` must be run once after the
first clone; later deploys update submodules themselves (`SUBMODULES=auto`). The whole toolkit is
loaded into memory before anything runs, so a deploy that updates the submodule can't break itself.

### Server prerequisites

- The deploy user can `git fetch` the repo (a deploy key) and owns the checkout.
- The deploy user can run `systemctl` for its services without a password, for example in
  `/etc/sudoers.d/fullstackfs`:
  ```
  ubuntu ALL=(root) NOPASSWD: /usr/bin/systemctl restart fullstackfs, /usr/bin/systemctl reload nginx
  ```
- For backups: `postgresql-client-16` (the `pg_dump` major version must be at least the server's;
  RDS PostgreSQL 16 needs 16+) or `mysql-client`, plus the `aws` CLI if uploading to S3. Create the
  backup folder once: `sudo install -d -o ubuntu /var/backups/fullstackfs`.

## Configuration

A config is a bash file of `KEY=value` lines. Only `STACKS` is required; everything else has a default.
[`examples/deploy.conf.example`](examples/deploy.conf.example) lists every setting. Secrets don't go
in it: database credentials are read from the app's `.env` when a backup runs.

The config used is, in order: `deploy <app>` → `apps/<app>.conf` (or `$DEVOPS_APPS_DIR/<app>.conf`),
`--config FILE`, `$DEPLOY_CONFIG`, then `./deploy.conf`.

fullstackfs ([`examples/fullstackfs.conf`](examples/fullstackfs.conf)):

```bash
APP_NAME=fullstackfs
APP_DIR=/opt/fullstackfs
BRANCH=main
STACKS="python node"           # backend first: the API restarts before the frontend builds

PY_DIR=backend
PY_WATCH=backend               # only backend changes restart the API

NODE_DIR=frontend
NODE_BUILD_CMD="npx ng build --output-path {out}"
NODE_DIST=dist/frontend

SERVICES=fullstackfs
HEALTH_URL=http://127.0.0.1:5080/api/health

BACKUP_ENABLED=true
BACKUP_DIR=/var/backups/fullstackfs
BACKUP_KEEP=10
BACKUP_PATHS="backend/uploads"
DB_URL_VAR=DATABASE_URL        # read from .env; postgresql+asyncpg://...rds.amazonaws.com/...?ssl=require
# BACKUP_S3_URI=s3://kingtech-backups/fullstackfs
```

Laravel ([`examples/laravel.conf`](examples/laravel.conf)):

```bash
APP_DIR=/var/www/shop
STACKS="laravel"
DEPLOY_USER=shop
RELOAD_SERVICES="php8.3-fpm"
HEALTH_URL=http://127.0.0.1/up
BACKUP_ENABLED=false
DB_ENV_STYLE=laravel           # DB_CONNECTION, DB_HOST, DB_DATABASE, ... from .env
```

## Backups

Backups are a per-project choice: set `BACKUP_ENABLED=true|false` in the config, and override it for
one run with `--backup` or `--no-backup`. When backups are off, none of the steps below runs.

When backups are on:

- **When:** before migrating, and only when migration files changed (`BACKUP_ON=migrate`, the
  default; Alembic's `script_location`, or Laravel's `database/migrations`). Set
  `BACKUP_ON=always` to back up on every deploy that brings new code. `--full` counts as a change.
- **Database:** PostgreSQL with `pg_dump -Fc` (`.dump`, restore with `pg_restore`), MySQL/MariaDB with
  `mysqldump --single-transaction` (`.sql.gz`). The connection comes from `DB_URL`, or from `.env`:
  one URL variable (`DB_URL_VAR`, default `DATABASE_URL`; `postgresql+asyncpg://`, `?ssl=require` and
  URL-encoded passwords are handled), or Laravel's `DB_*` keys (`DB_ENV_STYLE=laravel`). Local and
  RDS databases work the same way. The password is passed through the environment (`PGPASSWORD`) or
  a private option file (MySQL), and is never printed or put on the command line.
- **Files:** `BACKUP_PATHS` (e.g. `backend/uploads`, `storage/app`) are tarred into one `.tar.gz`.
- **Where:** `BACKUP_DIR/db/` and `BACKUP_DIR/files/`, named `<app>-<date>-<time>-<commit>.*`. The
  newest `BACKUP_KEEP` of each kind are kept.
- **S3 (optional):** with `BACKUP_S3_URI=s3://bucket/prefix`, each file is also copied there with
  `aws s3 cp` (credentials from the instance role). Use an S3 lifecycle rule for retention there.
  A failed upload only warns, because the local copy exists.
- **Failure:** if the backup fails, the deploy stops before migrating (`BACKUP_REQUIRED=true`).

Take a backup without deploying: `deploy fullstackfs --backup-only`.

## Usage

```
deploy [APP | --config FILE] [options]
  --full          redo every step even if nothing changed (first deploy, hand edits)
  --restart       restart the services even without code changes (e.g. after editing .env)
  --backup        take a backup this time, even if BACKUP_ENABLED=false
  --no-backup     skip backups this time, even if BACKUP_ENABLED=true
  --backup-only   take a backup now and exit (no pull)
  --dry-run, -n   fetch and print the plan; change nothing
```

From your machine: `ssh ubuntu@<server> deploy fullstackfs`.

`--dry-run` fetches the remote branch and prints every command a real deploy would run (the
migration, backup, restart and build), without moving the checkout or running any of them.

### Hooks

`HOOK_AFTER_PULL`, `HOOK_BEFORE_MIGRATE` (runs only when migrations changed) and `HOOK_AFTER_DEPLOY`
are bash commands run in `APP_DIR`, with `OLD_REV` and `NEW_REV` set. For example:
`HOOK_AFTER_DEPLOY='curl -fsS -X POST "$SLACK_WEBHOOK" -d "{\"text\":\"deployed $NEW_REV\"}"'`.

### Rolling back

The deploy prints the exact command:

```
To roll back the code: git -C /opt/fullstackfs reset --hard 1a2b3c4 && /opt/devops/bin/deploy --config ... --full
```

If migrations ran, first roll the database back (run your down-migrations, or restore the backup
with the printed `pg_restore` / `mysql` command). Otherwise the old code starts against the new schema,
and `alembic upgrade head` can't find the newer revision.

## Migrating fullstackfs to this toolkit

1. On the new us-east-1 server, clone the toolkit to `/opt/devops` (setup A) and copy
   `examples/fullstackfs.conf` to `/opt/devops/apps/fullstackfs.conf`.
2. Set `DATABASE_URL` in `/opt/fullstackfs/.env` to the RDS endpoint
   (`postgresql+asyncpg://user:pass@<rds-endpoint>:5432/fullstackfs?ssl=require`), and install
   `postgresql-client-16`.
3. Run `deploy fullstackfs --dry-run`, then `deploy fullstackfs --full`.
4. The old `deploy.sh` in the app repo can stay as a fallback or be removed.

## Tests

```bash
tests/run_tests.sh
```

These tests build throwaway fullstackfs-like and Laravel-like repos in a temp folder, put stand-ins
for `systemctl`, `sudo`, `curl`, `pg_dump`, `npm`, `npx` and `composer` on `PATH`, and check full,
incremental, dry-run, backup/retention and failure deploys (dirty tree, lock, diverged history,
failed build, failed health check). Lint with `shellcheck -x bin/deploy lib/*.sh stacks/*.sh tests/*.sh`.
The scripts avoid bash 4+ features, so the tests also run on macOS's bash 3.2.
