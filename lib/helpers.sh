# shellcheck shell=bash
# Output, command running and small utilities shared by every script.

if [ -t 1 ]; then
  C_BOLD=$'\033[1m' C_RED=$'\033[31m' C_YELLOW=$'\033[33m' C_CYAN=$'\033[36m' C_OFF=$'\033[0m'
else
  C_BOLD='' C_RED='' C_YELLOW='' C_CYAN='' C_OFF=''
fi

title() { printf '\n%s%s%s\n' "$C_BOLD$C_YELLOW" "$*" "$C_OFF"; }
step()  { printf '\n%s==> %s%s\n' "$C_BOLD" "$*" "$C_OFF"; }
info()  { printf '    %s\n' "$*"; }
warn()  { printf '%sWarning: %s%s\n' "$C_YELLOW" "$*" "$C_OFF" >&2; }

# Lines printed when the deploy fails (e.g. "the app is still in maintenance mode").
FAIL_HINTS=""
add_fail_hint() { FAIL_HINTS="${FAIL_HINTS}${1}"$'\n'; }

fail() {
  printf '\n%sDeploy failed: %s%s\n' "$C_RED" "$*" "$C_OFF" >&2
  if [ -n "$FAIL_HINTS" ]; then printf '%s' "$FAIL_HINTS" >&2; fi
  exit 1
}

# run CMD ARGS... : runs a command, or only prints it with --dry-run.
run() {
  if [ "${DRY_RUN:-0}" = 1 ]; then
    printf '    %s[dry-run]%s %s\n' "$C_CYAN" "$C_OFF" "$*"
    return 0
  fi
  "$@"
}

# run_sh DIR "COMMAND STRING" : runs a command from the config file with bash, inside DIR
# (relative to APP_DIR, or absolute).
run_sh() {
  local dir="$1" cmd="$2"
  case "$dir" in /*) ;; *) dir="$APP_DIR/$dir" ;; esac
  if [ "${DRY_RUN:-0}" = 1 ]; then
    printf '    %s[dry-run]%s (cd %s && %s)\n' "$C_CYAN" "$C_OFF" "$dir" "$cmd"
    return 0
  fi
  (cd "$dir" && bash -c "$cmd")
}

# as_root CMD ARGS... : runs with sudo unless already root (SUDO="" in the config disables sudo).
as_root() {
  if [ "$(id -u)" = 0 ] || [ -z "${SUDO-sudo}" ]; then
    run "$@"
  else
    run "${SUDO:-sudo}" "$@"
  fi
}

is_true() {
  case "${1:-}" in 1 | true | TRUE | True | yes | YES | on | ON) return 0 ;; *) return 1 ;; esac
}

need_cmd() { command -v "$1" >/dev/null 2>&1; }

# abs_path PATH : PATH made absolute against APP_DIR.
abs_path() {
  case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "$APP_DIR" "$1" ;; esac
}

# One deploy at a time per app. flock on Linux; a lock directory where flock is missing (macOS).
take_lock() {
  local lock="${LOCK_FILE:-/tmp/${APP_NAME}-deploy.lock}"
  if need_cmd flock; then
    exec 9>"$lock"
    flock -n 9 || fail "Another deploy of $APP_NAME is already running (lock: $lock)."
  else
    mkdir "$lock.d" 2>/dev/null || fail "Another deploy of $APP_NAME is already running (lock: $lock.d)."
    LOCK_DIR="$lock.d"
    trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT
  fi
}

# env_get FILE KEY : reads KEY from a dotenv file without executing it (last definition wins,
# surrounding quotes removed).
env_get() {
  [ -f "$1" ] || return 0
  sed -n -E "s/^[[:space:]]*(export[[:space:]]+)?$2[[:space:]]*=[[:space:]]*//p" "$1" | tail -n 1 |
    sed -E "s/"$'\r'"\$//; s/[[:space:]]+\$//; s/^\"(.*)\"\$/\\1/; s/^'(.*)'\$/\\1/"
}

urldecode() { printf '%b' "${1//%/\\x}"; }
