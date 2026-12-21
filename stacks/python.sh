# shellcheck shell=bash
# shellcheck disable=SC2034  # RESTART_NEEDED and DID_WORK are read by bin/deploy
# Python app in a virtualenv, run by systemd, with Alembic (or any) migrations.
#   requirements changed      -> pip install
#   PY_WATCH changed          -> migrate, restart SERVICES
#   migrations folder changed -> counts as a schema change (backup first when BACKUP_ON=migrate)

python_defaults() {
  : "${PY_DIR:=.}"                       # folder of the Python app, relative to APP_DIR
  : "${PY_BIN:=python3}"                 # interpreter used to create the venv
  : "${PY_VENV:=.venv}"                  # relative to PY_DIR
  : "${PY_REQUIREMENTS:=requirements.txt}"
  : "${PY_INSTALL_CMD:=}"                # empty = <venv>/bin/pip install -r PY_REQUIREMENTS
  : "${PY_MIGRATE_CMD=auto}"             # auto = alembic upgrade head when alembic.ini exists; "" = none
  : "${PY_MIGRATIONS:=auto}"             # auto = script_location from alembic.ini
  : "${PY_WATCH:=$PY_DIR}"               # changes here restart the service
  PY_FORCE=0
  if [ "$PY_MIGRATE_CMD" = auto ]; then
    if [ -f "$APP_DIR/$PY_DIR/alembic.ini" ]; then
      PY_MIGRATE_CMD="$PY_VENV/bin/python -m alembic upgrade head"
    else
      PY_MIGRATE_CMD=''
    fi
  fi
  if [ "$PY_MIGRATIONS" = auto ]; then
    PY_MIGRATIONS=''
    if [ -f "$APP_DIR/$PY_DIR/alembic.ini" ]; then
      local loc
      loc="$(sed -n -E 's/^script_location[[:space:]]*=[[:space:]]*//p' "$APP_DIR/$PY_DIR/alembic.ini" | head -n 1)"
      loc="${loc#%(here)s/}"
      [ -z "$loc" ] || PY_MIGRATIONS="$PY_DIR/$loc"
    fi
  fi
}

python_install() {
  local venv="$APP_DIR/$PY_DIR/$PY_VENV"
  if [ ! -x "$venv/bin/python" ]; then
    step "Creating the Python virtualenv ($PY_DIR/$PY_VENV)"
    run "$PY_BIN" -m venv "$venv"
    PY_FORCE=1
  fi
  if [ "$PY_FORCE" = 1 ] || changed "$PY_DIR/$PY_REQUIREMENTS"; then
    step "Installing Python packages"
    if [ -n "$PY_INSTALL_CMD" ]; then
      run_sh "$PY_DIR" "$PY_INSTALL_CMD"
    else
      run "$venv/bin/pip" install --quiet -r "$APP_DIR/$PY_DIR/$PY_REQUIREMENTS"
    fi
    PY_CODE_CHANGED=1
  fi
}

python_code_changed() {
  # shellcheck disable=SC2086  # a list of paths
  [ "${PY_CODE_CHANGED:-0}" = 1 ] || [ "$PY_FORCE" = 1 ] || [ "${FORCE_RESTART:-0}" = 1 ] || changed $PY_WATCH
}

python_schema_changed() {
  [ -n "$PY_MIGRATE_CMD" ] || return 1
  if [ -n "$PY_MIGRATIONS" ]; then changed "$PY_MIGRATIONS"; else python_code_changed; fi
}

# The app may migrate on startup too; migrating here first means a bad migration stops the deploy
# while the old process is still up and serving.
python_migrate() {
  [ -n "$PY_MIGRATE_CMD" ] && python_code_changed || return 0
  step "Migrating the database (python)"
  run_sh "$PY_DIR" "$PY_MIGRATE_CMD" || fail "Migration failed; the running app was not restarted."
}

python_prepare() {
  if python_code_changed; then
    RESTART_NEEDED=1
    DID_WORK=1
  fi
}

python_build() { :; }
