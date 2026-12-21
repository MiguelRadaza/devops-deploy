# shellcheck shell=bash
# Finding, loading and checking a project's deploy config. The config is a bash file of KEY=value
# lines (see examples/). Settings left out get the defaults below; stack settings get their
# defaults from stacks/<stack>.sh.

# find_config NAME_OR_PATH : prints the config file to use.
#   1. --config PATH, or a NAME that is a file path
#   2. a NAME: $DEVOPS_APPS_DIR/NAME.conf (default: <toolkit>/apps/NAME.conf)
#   3. $DEPLOY_CONFIG
#   4. ./deploy.conf in the current folder
find_config() {
  local want="${1:-}"
  if [ -n "$want" ]; then
    if [ -f "$want" ]; then printf '%s' "$want"; return; fi
    local named="${DEVOPS_APPS_DIR:-$TOOLKIT_ROOT/apps}/$want.conf"
    if [ -f "$named" ]; then printf '%s' "$named"; return; fi
    fail "No config found for '$want' (looked for the file and for $named)."
  fi
  if [ -n "${DEPLOY_CONFIG:-}" ]; then
    [ -f "$DEPLOY_CONFIG" ] || fail "DEPLOY_CONFIG=$DEPLOY_CONFIG does not exist."
    printf '%s' "$DEPLOY_CONFIG"; return
  fi
  if [ -f ./deploy.conf ]; then printf '%s' "$PWD/deploy.conf"; return; fi
  fail "No config given. Pass --config FILE or an app name, set DEPLOY_CONFIG, or run from a folder with deploy.conf."
}

load_config() {
  CONFIG_FILE="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"

  # shellcheck source=/dev/null
  source "$CONFIG_FILE"

  # --- Project -----------------------------------------------------------------------------
  APP_DIR_FROM_CONFIG=0
  # shellcheck disable=SC2034  # read by lib/init.sh
  [ -z "${APP_DIR:-}" ] || APP_DIR_FROM_CONFIG=1
  : "${APP_DIR:=$(dirname "$CONFIG_FILE")}"
  if [ -d "$APP_DIR" ]; then
    APP_DIR="$(cd "$APP_DIR" && pwd)"
  elif [ "${INIT:-0}" = 1 ]; then
    case "$APP_DIR" in /*) ;; *) fail "APP_DIR must be an absolute path: $APP_DIR" ;; esac
  else
    fail "APP_DIR does not exist: $APP_DIR (first time? run with --init)"
  fi
  : "${APP_NAME:=$(basename "$APP_DIR")}"
  : "${REPO:=}"                   # git URL, used by --init to clone (git@github.com:owner/repo.git)
  : "${BRANCH:=}"                 # empty = the branch checked out on the server
  : "${REMOTE:=origin}"
  : "${STACKS:=}"                 # space separated, in order: laravel python node
  : "${DEPLOY_USER:=}"            # if set, refuse to run as anyone else
  : "${REQUIRED_FILES=.env}"      # files that must exist before deploying (space separated)
  : "${SUBMODULES:=auto}"         # auto | true | false

  # --- Services and health -----------------------------------------------------------------
  : "${SERVICES:=}"               # systemd units restarted when server code changed
  : "${RELOAD_SERVICES:=}"        # systemd units reloaded instead (php8.3-fpm, nginx, ...)
  : "${RESTART_CMD:=}"            # custom command instead of systemctl (run in APP_DIR)
  : "${HEALTH_URL:=}"
  : "${HEALTH_TIMEOUT:=30}"       # seconds

  # --- Hooks (run with bash in APP_DIR; OLD_REV / NEW_REV are exported) ---------------------
  : "${HOOK_AFTER_PULL:=}"
  : "${HOOK_BEFORE_MIGRATE:=}"
  : "${HOOK_AFTER_DEPLOY:=}"

  # --- Backups -----------------------------------------------------------------------------
  : "${BACKUP_ENABLED:=false}"
  : "${BACKUP_ON:=migrate}"       # migrate = only when migrations changed | always = every deploy that changes code
  : "${BACKUP_DIR:=/var/backups/$APP_NAME}"
  : "${BACKUP_KEEP:=7}"           # local copies kept per kind (db, files)
  : "${BACKUP_PATHS:=}"           # folders to archive, relative to APP_DIR (uploads, storage/app, ...)
  : "${BACKUP_S3_URI:=}"          # s3://bucket/prefix; empty = keep backups on the server only
  : "${BACKUP_S3_ARGS:=}"         # extra args for `aws s3 cp`, e.g. --sse AES256 --storage-class STANDARD_IA
  : "${BACKUP_REQUIRED:=true}"    # stop the deploy if the backup fails
  : "${DB_ENGINE:=auto}"          # auto | postgres | mysql | none
  : "${DB_URL:=}"                 # postgresql://user:pass@host:5432/db ; empty = read from DB_ENV_FILE
  : "${DB_ENV_FILE:=.env}"
  : "${DB_ENV_STYLE:=url}"        # url = one URL variable (DB_URL_VAR) | laravel = DB_HOST, DB_DATABASE, ...
  : "${DB_URL_VAR:=DATABASE_URL}"

  local s
  [ -n "$STACKS" ] || fail "STACKS is empty in $CONFIG_FILE (use any of: laravel python node)."
  for s in $STACKS; do
    case "$s" in
      laravel | python | node) "${s}_defaults" ;;
      *) fail "Unknown stack '$s' in STACKS (use any of: laravel python node)." ;;
    esac
  done
  case "$BACKUP_ON" in migrate | always) ;; *) fail "BACKUP_ON must be migrate or always." ;; esac
  case "$BACKUP_KEEP" in '' | *[!0-9]*) fail "BACKUP_KEEP must be a number." ;; esac
  case "$HEALTH_TIMEOUT" in '' | *[!0-9]*) fail "HEALTH_TIMEOUT must be a number of seconds." ;; esac

  export APP_DIR APP_NAME
}
