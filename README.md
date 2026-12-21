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

Safety built in:

- **one deploy at a time** per app (a `flock` lock)
- **refuses to deploy over uncommitted changes** to tracked files on the server
- **fast-forward-only pulls**: stops if the server's history diverged from the remote
- **frontend builds go into a temp folder** and are swapped in only on success (the old one is kept as `-prev`)
- **a bad migration stops the deploy before the restart**, so the old process keeps serving
- **a health check after the restart**, with the service's journal printed if it fails
- **a rollback command printed** at the end (and a database restore command when migrations ran)

Deploys happen **in place** in the git checkout (no `releases/` folders and symlink switch), so the
same flow works for any stack.

## Layout

```
bin/deploy                 the entry point
lib/helpers.sh             output, dry-run aware command runner, lock, .env reader
lib/config.sh              config discovery, defaults, validation
lib/git.sh                 fast-forward pull, change detection
lib/backup.sh              pg_dump / mysqldump / tar, retention, S3 upload
lib/service.sh             systemd restart/reload, health check, hooks
lib/init.sh                --init: deploy key, SSH alias, first clone
stacks/{python,node,laravel}.sh
examples/                  python-angular.conf, laravel.conf, deploy.conf.example (every setting)
apps/                      server-local configs (git-ignored), used by `deploy <app>`
tests/run_tests.sh         end-to-end tests with stand-in commands
```

## Adding it to a project

Choose one of the two setups.

### A. One copy per server in `/opt/devops` (recommended)

Every app on the server shares one toolkit, and each app's config lives on the server.

Run these as the deploy user (e.g. `ubuntu`). The clone uses HTTPS, which needs no SSH key; under
`sudo`, an SSH clone would use root's keys and fail with `Permission denied (publickey)`.

```bash
cd /opt
sudo git clone https://github.com/<owner>/devops-deploy.git /opt/devops
sudo chown -R "$USER:$USER" /opt/devops
sudo ln -s /opt/devops/bin/deploy /usr/local/bin/deploy
cp /opt/devops/examples/python-angular.conf /opt/devops/apps/myapp.conf   # then edit it
```

Then set up the app itself (see [First-time setup](#first-time-setup-of-an-app)), and update the
toolkit later with `git -C /opt/devops pull`.

### B. As a git submodule of the project

The toolkit version is pinned with the app, and the config is committed in the repo.

```bash
git submodule add git@github.com:<owner>/devops-deploy.git devops
cp devops/examples/deploy.conf.example deploy.conf    # edit, then commit both
```

On the server, run `/opt/<app>/devops/bin/deploy` from the app folder (it picks up `./deploy.conf`),
or pass `--config /opt/<app>/deploy.conf`. `git submodule update --init` must be run once after the
first clone; later deploys update submodules themselves (`SUBMODULES=auto`). The whole toolkit is
loaded into memory before anything runs, so a deploy that updates the submodule can't break itself.

### First-time setup of an app

`deploy <app> --init` gets the app's code onto the server. It works in two runs:

1. **First run:** creates an SSH deploy key for this app (`~/.ssh/deploy_<app>`), adds an SSH alias
   for it (`github.com-<app>` in `~/.ssh/config`), records the Git host's key in `known_hosts`, and
   prints the public key with a link to the repo's deploy-key page:
   ```
   deploy myapp --init
   ```
   Add the key there (read-only is enough).
2. **Second run:** checks that the key can read the repo, then clones `REPO` into `APP_DIR`, creating
   the folder with `sudo` if needed and owned by you. It prints what's left: create `.env`, create
   the backup folder, check the systemd unit.
   ```
   deploy myapp --init
   ```
3. **First deploy:** `deploy myapp --full`.

The config needs `REPO` and `APP_DIR`:

```bash
APP_DIR=/opt/myapp
REPO=git@github.com:owner/myapp.git
```

Each app gets its own key and alias because GitHub accepts a deploy key on one repository only, so
several apps can live on one server. The clone's remote is `git@github.com-<app>:owner/myapp.git`,
so later deploys use the same key. Run `--init` as the deploy user, not with `sudo`, so the key and
the checkout belong to that user. An `https://` `REPO` (a public repo) skips the key step. Running
`--init` again on a set-up app is harmless.

`--init` doesn't create the systemd unit, the nginx site or the database; set those up once by hand.

### Server prerequisites

- The deploy user can `git fetch` the repo (a deploy key) and owns the checkout.
- The deploy user can run `systemctl` for its services without a password, for example in
  `/etc/sudoers.d/myapp`:
  ```
  ubuntu ALL=(root) NOPASSWD: /usr/bin/systemctl restart myapp, /usr/bin/systemctl reload nginx
  ```
- For backups: `postgresql-client-16` (the `pg_dump` major version must be at least the server's;
  RDS PostgreSQL 16 needs 16+) or `mysql-client`, plus the `aws` CLI if uploading to S3. Create the
  backup folder once: `sudo install -d -o ubuntu /var/backups/myapp`.

## Configuration

A config is a bash file of `KEY=value` lines. Only `STACKS` is required; everything else has a default.
[`examples/deploy.conf.example`](examples/deploy.conf.example) lists every setting. Secrets don't go
in it: database credentials are read from the app's `.env` when a backup runs.

The config used is, in order: `deploy <app>` → `apps/<app>.conf` (or `$DEVOPS_APPS_DIR/<app>.conf`),
`--config FILE`, `$DEPLOY_CONFIG`, then `./deploy.conf`.

A Python API with an Angular frontend ([`examples/python-angular.conf`](examples/python-angular.conf)):

```bash
APP_NAME=myapp
APP_DIR=/opt/myapp
BRANCH=main
STACKS="python node"           # backend first: the API restarts before the frontend builds

PY_DIR=backend
PY_WATCH=backend               # only backend changes restart the API

NODE_DIR=frontend
NODE_BUILD_CMD="npx ng build --output-path {out}"
NODE_DIST=dist/frontend

SERVICES=myapp
HEALTH_URL=http://127.0.0.1:8000/api/health

BACKUP_ENABLED=true
BACKUP_DIR=/var/backups/myapp
BACKUP_KEEP=10
BACKUP_PATHS="backend/uploads"
DB_URL_VAR=DATABASE_URL        # read from .env; postgresql+asyncpg://...rds.amazonaws.com/...?ssl=require
# BACKUP_S3_URI=s3://my-backups/myapp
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

Take a backup without deploying: `deploy myapp --backup-only`.

## Usage

```
deploy [APP | --config FILE] [options]
  --full          redo every step even if nothing changed (first deploy, hand edits)
  --restart       restart the services even without code changes (e.g. after editing .env)
  --backup        take a backup this time, even if BACKUP_ENABLED=false
  --no-backup     skip backups this time, even if BACKUP_ENABLED=true
  --backup-only   take a backup now and exit (no pull)
  --init          first-time setup: create a deploy key for REPO, then clone it into APP_DIR
  --dry-run, -n   fetch and print the plan; change nothing
```

From your machine: `ssh ubuntu@<server> deploy myapp`.

`--dry-run` fetches the remote branch and prints every command a real deploy would run (the
migration, backup, restart and build), without moving the checkout or running any of them.

### Hooks

`HOOK_AFTER_PULL`, `HOOK_BEFORE_MIGRATE` (runs only when migrations changed) and `HOOK_AFTER_DEPLOY`
are bash commands run in `APP_DIR`, with `OLD_REV` and `NEW_REV` set. For example:
`HOOK_AFTER_DEPLOY='curl -fsS -X POST "$SLACK_WEBHOOK" -d "{\"text\":\"deployed $NEW_REV\"}"'`.

### Rolling back

The deploy prints the exact command:

```
To roll back the code: git -C /opt/myapp reset --hard 1a2b3c4 && /opt/devops/bin/deploy --config ... --full
```

If migrations ran, first roll the database back (run your down-migrations, or restore the backup
with the printed `pg_restore` / `mysql` command). Otherwise the old code starts against the new schema,
and `alembic upgrade head` can't find the newer revision.

## Tests

```bash
tests/run_tests.sh
```

These tests build throwaway Python + Angular and Laravel repos in a temp folder, put stand-ins
for `systemctl`, `sudo`, `curl`, `pg_dump`, `npm`, `npx` and `composer` on `PATH`, and check full,
incremental, dry-run, backup/retention and failure deploys (dirty tree, lock, diverged history,
failed build, failed health check) and the two `--init` runs (deploy key, then clone). Lint with `shellcheck -x bin/deploy lib/*.sh stacks/*.sh tests/*.sh`.
The scripts avoid bash 4+ features, so the tests also run on macOS's bash 3.2.
