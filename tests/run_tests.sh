#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016  # A && ok || bad is the assertion style; stubs are single-quoted on purpose
# End-to-end tests of bin/deploy against throwaway projects
# (backend/ Python + Alembic, frontend/ Angular), with stand-ins for systemctl, sudo, curl,
# pg_dump, npm and npx on PATH. Nothing outside a temp folder is touched.
#
#   tests/run_tests.sh            run all scenarios
#   KEEP_TMP=1 tests/run_tests.sh keep the temp folder for inspection
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPLOY="$ROOT/bin/deploy"
TMP="$(mktemp -d)"
[ "${KEEP_TMP:-0}" = 1 ] && echo "temp: $TMP" || trap 'rm -rf "$TMP"' EXIT

pass=0
ok() { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; printf '%s\n' "--- output ---" "$OUT" "--------------"; exit 1; }
has() { case "$OUT" in *"$1"*) ok "$2" ;; *) bad "$2 (expected: $1)" ;; esac; }
hasnt() { case "$OUT" in *"$1"*) bad "$2 (unexpected: $1)" ;; *) ok "$2" ;; esac; }

# --- Stand-in commands --------------------------------------------------------------------------
STUBS="$TMP/stubs"
LOG="$TMP/calls.log"
mkdir -p "$STUBS"
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$STUBS/$1"; chmod +x "$STUBS/$1"; }
stub sudo 'exec "$@"'
stub systemctl 'echo "systemctl $*" >>"$CALLS_LOG"'
stub journalctl 'echo "journal for $*"'
stub curl 'echo "curl $*" >>"$CALLS_LOG"; [ "${HEALTH_FAIL:-0}" = 0 ]'
stub npm 'echo "npm $*" >>"$CALLS_LOG"; mkdir -p node_modules'
stub npx 'echo "npx $*" >>"$CALLS_LOG"
out=""; while [ $# -gt 0 ]; do [ "$1" = --output-path ] && out="$2"; shift; done
[ "${BUILD_FAIL:-0}" = 0 ] || exit 1
mkdir -p "$out/browser" && date >"$out/browser/index.html"'
stub pg_dump 'echo "pg_dump $* PGPASSWORD=$PGPASSWORD PGSSLMODE=$PGSSLMODE" >>"$CALLS_LOG"
out=""; while [ $# -gt 0 ]; do [ "$1" = -f ] && out="$2"; shift; done
echo dump >"$out"'
export PATH="$STUBS:$PATH" CALLS_LOG="$LOG"

# --- A project with an origin ---------------------------------------------------------------------
git init -q --bare -b main "$TMP/origin.git"
git clone -q "$TMP/origin.git" "$TMP/dev" 2>/dev/null
cd "$TMP/dev"
git config user.email t@example.com && git config user.name test
mkdir -p backend/app backend/migrations/versions frontend/src
printf '[alembic]\nscript_location = %%(here)s/migrations\n' >backend/alembic.ini
echo fastapi >backend/requirements.txt
echo 'print(1)' >backend/app/main.py
echo '{}' >frontend/package.json
echo '{}' >frontend/package-lock.json
echo app >frontend/src/main.ts
printf '.env\nbackend/.venv/\nbackend/uploads/\nfrontend/node_modules/\nfrontend/dist/\n' >.gitignore
git add -A && git commit -qm initial && git push -q origin main

git clone -q "$TMP/origin.git" "$TMP/server"
APP="$TMP/server"
echo 'DATABASE_URL="postgresql+asyncpg://app:p%40ss@db.example.us-east-1.rds.amazonaws.com:5432/myapp?ssl=require"' >"$APP/.env"
mkdir -p "$APP/backend/.venv/bin" "$APP/backend/uploads"
printf '#!/usr/bin/env bash\necho "venv-python $*" >>"$CALLS_LOG"\n' >"$APP/backend/.venv/bin/python"
printf '#!/usr/bin/env bash\necho "venv-pip $*" >>"$CALLS_LOG"\n' >"$APP/backend/.venv/bin/pip"
chmod +x "$APP/backend/.venv/bin/"*
echo photo >"$APP/backend/uploads/a.jpg"

CONF="$TMP/sample.conf"
sed -e "s|^APP_DIR=.*|APP_DIR=$APP|" -e "s|^BACKUP_DIR=.*|BACKUP_DIR=$TMP/backups|" \
  -e 's|^BACKUP_KEEP=.*|BACKUP_KEEP=2|' -e '/^HEALTH_TIMEOUT=/d' -e 's|^BRANCH=.*|BRANCH=main|' \
  "$ROOT/examples/python-angular.conf" >"$CONF"
echo "LOCK_FILE=$TMP/deploy.lock" >>"$CONF"

push() { # push FILE CONTENT MESSAGE
  (cd "$TMP/dev" && mkdir -p "$(dirname "$1")" && echo "$2" >>"$1" && git add -A && git commit -qm "$3" && git push -q origin main)
}
deploy() { : >"$LOG"; OUT="$("$DEPLOY" --config "$CONF" "$@" 2>&1)" && RC=0 || RC=$?; }

echo "1. First deploy (--full): everything runs"
deploy --full --no-backup
[ "$RC" = 0 ] || bad "exit code $RC"
has "Restarting myapp" "restart step"
OUT="$(cat "$LOG")"
has "venv-pip install --quiet -r $APP/backend/requirements.txt" "installs Python packages"
has "venv-python -m alembic upgrade head" "migrates"
has "systemctl restart myapp" "systemctl called"
has "curl -fsS --max-time 2 http://127.0.0.1:8000/api/health" "health check"
has "npx ng build --output-path dist/frontend-next" "builds into a temp folder"
[ -f "$APP/frontend/dist/frontend/browser/index.html" ] && ok "build swapped in" || bad "no build at dist/frontend"
[ ! -d "$TMP/backups" ] && ok "--no-backup took no backup" || bad "backup dir created"

echo "2. Dry run with a migration + frontend change: plan printed, nothing changed"
push backend/migrations/versions/002.py "rev 2" "add migration"
push frontend/src/main.ts "v2" "frontend change"
before="$(git -C "$APP" rev-parse HEAD)"
deploy --dry-run
[ "$RC" = 0 ] || bad "exit code $RC"
has "[dry-run] git merge --ff-only" "merge only printed"
has "Backup (migrations changed)" "backup planned because migrations changed"
has "[dry-run] pg_dump -h db.example.us-east-1.rds.amazonaws.com -p 5432 -U app -d myapp" "pg_dump of the RDS URL from .env"
hasnt "p@ss" "password not printed"
has "[dry-run] tar -czf" "uploads archive planned"
has "alembic upgrade head" "migration planned"
has "[dry-run] sudo systemctl restart myapp" "restart planned"
has "npx ng build --output-path dist/frontend-next" "build planned"
has "Dry run: would deploy" "summary"
[ "$(git -C "$APP" rev-parse HEAD)" = "$before" ] && ok "checkout not moved" || bad "HEAD moved in dry run"
[ ! -s "$LOG" ] && ok "no command actually ran" || { OUT="$(cat "$LOG")"; bad "commands ran in dry run"; }

echo "3. Real deploy of the same change: backup, then migrate, restart, build"
deploy
[ "$RC" = 0 ] || bad "exit code $RC"
has "To roll back the code: git -C $APP reset --hard" "rollback command printed"
has "To restore the database: pg_restore" "restore command printed"
ls "$TMP/backups/db/"myapp-*.dump >/dev/null 2>&1 && ok "database dump saved" || bad "no dump"
ls "$TMP/backups/files/"myapp-*.tar.gz >/dev/null 2>&1 && ok "uploads archived" || bad "no archive"
grep -q backend/uploads/a.jpg <<<"$(tar -tzf "$TMP/backups/files/"myapp-*.tar.gz)" && ok "archive has the uploads" || bad "archive content"
OUT="$(cat "$LOG")"
has "PGPASSWORD=p@ss PGSSLMODE=require" "URL-decoded password and sslmode passed via env"
[ "$(grep -n pg_dump "$LOG" | cut -d: -f1)" -lt "$(grep -n alembic "$LOG" | cut -d: -f1)" ] && ok "backup before migration" || bad "order"
[ -d "$APP/frontend/dist/frontend-prev" ] && ok "previous build kept as -prev" || bad "no -prev"

echo "4. Frontend-only change: no backup, no migration, no restart"
push frontend/src/main.ts "v3" "frontend only"
deploy
[ "$RC" = 0 ] || bad "exit code $RC"
has "No migration changes; skipping the backup" "backup skipped"
OUT="$(cat "$LOG")"
hasnt "alembic" "no migration"
hasnt "systemctl" "no restart"
has "npx ng build" "frontend rebuilt"

echo "5. Backend change without migrations; BACKUP_ON=always forces a backup; retention keeps 2"
push backend/app/main.py "print(2)" "backend code"
deploy --backup
[ "$RC" = 0 ] || bad "exit code $RC"
push backend/app/main.py "print(3)" "backend code 2"
sed -i.bak 's/^BACKUP_ON=.*/BACKUP_ON=always/' "$CONF"
deploy
[ "$RC" = 0 ] || bad "exit code $RC"
has "Backup (before deploy)" "BACKUP_ON=always backs up"
[ "$(find "$TMP/backups/db" -name 'myapp-*' | wc -l | tr -d ' ')" = 2 ] && ok "retention kept 2 dumps" || bad "retention"
sed -i.bak 's/^BACKUP_ON=.*/BACKUP_ON=migrate/' "$CONF"

echo "6. Nothing new: nothing to do"
deploy
[ "$RC" = 0 ] || bad "exit code $RC"
has "Already up to date" "up to date"
has "Nothing needed rebuilding or restarting." "no work"

echo "7. Safety checks"
echo "hand edit" >>"$APP/backend/app/main.py"
deploy
[ "$RC" != 0 ] && ok "refuses uncommitted changes" || bad "deployed a dirty tree"
has "uncommitted changes" "says why"
git -C "$APP" checkout -q -- backend/app/main.py

mkdir "$TMP/deploy.lock.d"
deploy
[ "$RC" != 0 ] && ok "refuses while another deploy holds the lock" || bad "lock ignored"
rmdir "$TMP/deploy.lock.d"

(cd "$APP" && git config user.email t@example.com && git config user.name test &&
  echo local >server-only.txt && git add server-only.txt && git commit -qm "server only")
push frontend/src/main.ts "v4" "diverge"
deploy
[ "$RC" != 0 ] && ok "refuses a diverged history (fast-forward only)" || bad "merged diverged history"
git -C "$APP" reset -q --hard HEAD~1

BUILD_FAIL=1 deploy
[ "$RC" != 0 ] && ok "failed build fails the deploy" || bad "build failure ignored"
[ -f "$APP/frontend/dist/frontend/browser/index.html" ] && ok "old build still served after a failed build" || bad "old build gone"

push backend/app/main.py "print(5)" "backend breaks"
HEALTH_TIMEOUT=2 HEALTH_FAIL=1 deploy
[ "$RC" != 0 ] && ok "failed health check fails the deploy" || bad "unhealthy deploy passed"
has "didn't answer within" "says the health check failed"

echo "8. --backup-only"
deploy --backup-only
[ "$RC" = 0 ] || bad "exit code $RC"
has "Backup (manual)" "manual backup"

echo "9. Laravel project, MySQL settings from .env, dry run"
stub composer 'echo "composer $*" >>"$CALLS_LOG"'
git init -q --bare -b main "$TMP/lv-origin.git"
git clone -q "$TMP/lv-origin.git" "$TMP/lv-dev" 2>/dev/null
(cd "$TMP/lv-dev" && git config user.email t@example.com && git config user.name test &&
  mkdir -p database/migrations app && echo '<?php' >artisan && echo '{}' >composer.json && echo '{}' >composer.lock &&
  echo '{}' >package.json && echo x >app/A.php && printf '.env\nvendor/\nnode_modules/\n' >.gitignore &&
  git add -A && git commit -qm init && git push -q origin main)
git clone -q "$TMP/lv-origin.git" "$TMP/lv"
printf 'DB_CONNECTION=mysql\nDB_HOST=shop.abc.us-east-1.rds.amazonaws.com\nDB_DATABASE=shop\nDB_USERNAME=shop\nDB_PASSWORD="s3cr3t"\n' >"$TMP/lv/.env"
LVCONF="$TMP/lv.conf"
sed -e "s|^APP_DIR=.*|APP_DIR=$TMP/lv|" -e '/^DEPLOY_USER=/d' -e "s|^BACKUP_PATHS=.*|BACKUP_DIR=$TMP/lv-backups|" \
  "$ROOT/examples/laravel.conf" >"$LVCONF"
echo "LOCK_FILE=$TMP/lv.lock" >>"$LVCONF"
(cd "$TMP/lv-dev" && echo m >database/migrations/2026_01_01_create_orders.php && git add -A && git commit -qm migration && git push -q origin main)
: >"$LOG"; OUT="$("$DEPLOY" --config "$LVCONF" --dry-run --backup 2>&1)" && RC=0 || RC=$?
[ "$RC" = 0 ] || bad "exit code $RC"
has "composer install --no-dev" "composer install (no vendor yet)"
has "npm ci" "npm install"
has "[dry-run] mysqldump -hshop.abc.us-east-1.rds.amazonaws.com -P3306 -ushop" "mysqldump from Laravel .env"
hasnt "s3cr3t" "password not printed"
has "php artisan migrate --force" "migrate"
has "npm run build" "assets"
has "php artisan optimize" "optimize"
has "php artisan queue:restart" "queue restart"
has "[dry-run] sudo systemctl reload php8.3-fpm" "PHP-FPM reload"
[ ! -s "$LOG" ] && ok "no command actually ran" || { OUT="$(cat "$LOG")"; bad "commands ran in dry run"; }
OUT="$("$DEPLOY" --config "$LVCONF" --dry-run 2>&1)" || true
hasnt "mysqldump" "BACKUP_ENABLED=false: no backup without --backup"

echo "10. --init: deploy key on the first run, clone on the second"
export HOME="$TMP/home"
mkdir -p "$HOME" "$TMP/sshroot/owner"
ln -s "$TMP/origin.git" "$TMP/sshroot/owner/myapp.git"
stub ssh '[ "${SSH_DENY:-0}" = 0 ] || { echo "Permission denied (publickey)." >&2; exit 255; }
for a; do last="$a"; done
echo "ssh $*" >>"$CALLS_LOG"
cd "$SSH_ROOT" && eval "$last"'
stub ssh-keyscan 'echo "$3 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"'
export SSH_ROOT="$TMP/sshroot"
NEWAPP="$TMP/srv/myapp"
INITCONF="$TMP/init.conf"
sed -e "s|^APP_DIR=.*|APP_DIR=$NEWAPP|" -e 's|^REPO=.*|REPO=git@fakehost:owner/myapp.git|' \
  -e "s|^BACKUP_DIR=.*|BACKUP_DIR=$TMP/init-backups|" "$ROOT/examples/python-angular.conf" >"$INITCONF"
: >"$LOG"; OUT="$(SSH_DENY=1 "$DEPLOY" --config "$INITCONF" --init 2>&1)" && RC=0 || RC=$?
[ "$RC" = 0 ] || bad "exit code $RC"
[ -f "$HOME/.ssh/deploy_myapp" ] && [ -f "$HOME/.ssh/deploy_myapp.pub" ] && ok "deploy key created" || bad "no key"
has "$(cut -d' ' -f1-2 "$HOME/.ssh/deploy_myapp.pub")" "public key printed"
has "ADD THIS KEY" "tells you to add it"
has "--init" "tells you to run again"
grep -q '^Host fakehost-myapp$' "$HOME/.ssh/config" && ok "per-app SSH alias" || bad "no alias"
grep -q 'IdentityFile .*deploy_myapp' "$HOME/.ssh/config" && ok "alias uses the app key" || bad "alias key"
grep -q '^fakehost ' "$HOME/.ssh/known_hosts" && ok "host key recorded" || bad "known_hosts"
[ ! -e "$NEWAPP" ] && ok "nothing cloned before access works" || bad "cloned too early"
: >"$LOG"; OUT="$("$DEPLOY" --config "$INITCONF" --init 2>&1)" && RC=0 || RC=$?
[ "$RC" = 0 ] || bad "exit code $RC"
has "Access OK." "access checked"
[ -f "$NEWAPP/backend/alembic.ini" ] && ok "repo cloned into APP_DIR" || bad "no clone"
[ "$(git -C "$NEWAPP" remote get-url origin)" = "git@fakehost-myapp:owner/myapp.git" ] && ok "remote uses the alias" || bad "remote url"
has "Create $NEWAPP/.env" "next step: .env"
has "--full" "next step: first deploy"
[ "$(grep -c '^Host fakehost-myapp$' "$HOME/.ssh/config")" = 1 ] && ok "alias not duplicated" || bad "alias duplicated"
OUT="$("$DEPLOY" --config "$INITCONF" --init 2>&1)" && RC=0 || RC=$?
[ "$RC" = 0 ] || bad "exit code $RC"
has "already a git checkout" "third run is harmless"

echo
echo "All $pass checks passed."
