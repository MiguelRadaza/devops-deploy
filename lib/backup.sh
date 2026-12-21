# shellcheck shell=bash
# Backups before migrating: the database (pg_dump / mysqldump, local or RDS) and optional folders.
# Kept in BACKUP_DIR with BACKUP_KEEP copies of each kind, and optionally copied to S3.

# Sets DB_ENGINE, DB_HOST, DB_PORT, DB_NAME, DB_USER, DB_PASS, DB_SSLMODE from DB_URL, the
# project's .env (DB_ENV_STYLE=url: one URL variable; laravel: DB_CONNECTION, DB_HOST, ...).
db_resolve() {
  DB_HOST='' DB_PORT='' DB_NAME='' DB_USER='' DB_PASS='' DB_SSLMODE=''
  [ "$DB_ENGINE" = none ] && return 0
  local envfile url="$DB_URL"
  envfile="$(abs_path "$DB_ENV_FILE")"

  if [ -z "$url" ] && [ "$DB_ENV_STYLE" = laravel ]; then
    [ -f "$envfile" ] || fail "Backups need the database settings, but $envfile is missing."
    local conn
    conn="$(env_get "$envfile" DB_CONNECTION)"
    DB_HOST="$(env_get "$envfile" DB_HOST)"
    DB_PORT="$(env_get "$envfile" DB_PORT)"
    DB_NAME="$(env_get "$envfile" DB_DATABASE)"
    DB_USER="$(env_get "$envfile" DB_USERNAME)"
    DB_PASS="$(env_get "$envfile" DB_PASSWORD)"
    DB_SSLMODE="$(env_get "$envfile" DB_SSLMODE)"
    [ "$DB_ENGINE" != auto ] || DB_ENGINE="$(db_engine_from "${conn:-mysql}")"
  else
    if [ -z "$url" ]; then
      [ -f "$envfile" ] || fail "Backups need the database URL, but $envfile is missing."
      url="$(env_get "$envfile" "$DB_URL_VAR")"
      [ -n "$url" ] || fail "$DB_URL_VAR is not set in $envfile (set DB_URL or DB_URL_VAR in the config)."
    fi
    db_parse_url "$url"
  fi

  DB_ENGINE="$(db_engine_from "$DB_ENGINE")"
  case "$DB_ENGINE" in
    postgres) : "${DB_PORT:=5432}" ;;
    mysql) : "${DB_PORT:=3306}" ;;
    sqlite) warn "SQLite isn't dumped; add the database file to BACKUP_PATHS instead."; DB_ENGINE=none ;;
    none) ;;
    *) fail "Can't back up database engine '$DB_ENGINE' (supported: postgres, mysql)." ;;
  esac
  : "${DB_HOST:=127.0.0.1}"
  [ "$DB_ENGINE" = none ] || [ -n "$DB_NAME" ] || fail "No database name found for the backup."
}

db_engine_from() {
  case "$1" in
    postgres* | pgsql) echo postgres ;;
    mysql* | mariadb*) echo mysql ;;
    sqlite*) echo sqlite ;;
    *) echo "$1" ;;
  esac
}

# Parses scheme://user:pass@host:port/dbname?sslmode=require (also postgresql+asyncpg://...).
db_parse_url() {
  local url="$1" scheme rest query='' hostpart creds=''
  scheme="${url%%://*}"
  rest="${url#*://}"
  case "$rest" in *\?*) query="${rest#*\?}"; rest="${rest%%\?*}" ;; esac
  hostpart="${rest%%/*}"
  [ "$hostpart" = "$rest" ] || DB_NAME="$(urldecode "${rest#*/}")"
  case "$hostpart" in *@*) creds="${hostpart%@*}"; hostpart="${hostpart##*@}" ;; esac
  DB_USER="$(urldecode "${creds%%:*}")"
  case "$creds" in *:*) DB_PASS="$(urldecode "${creds#*:}")" ;; esac
  DB_HOST="${hostpart%%:*}"
  case "$hostpart" in *:*) DB_PORT="${hostpart##*:}" ;; esac
  local kv
  for kv in ${query//&/ }; do
    case "$kv" in sslmode=* | ssl=*) DB_SSLMODE="${kv#*=}" ;; esac
  done
  case "$DB_SSLMODE" in true | 1) DB_SSLMODE=require ;; false | 0) DB_SSLMODE=disable ;; esac
  [ "$DB_ENGINE" != auto ] || DB_ENGINE="$(db_engine_from "${scheme%%+*}")"
}

backup_stamp() { date +%Y%m%d-%H%M%S; }

# backup_run REASON : takes every configured backup. Sets BACKUP_DB_FILE for the rollback hint.
backup_run() {
  BACKUP_DB_FILE=''
  title "Backup ($1)"
  local stamp
  stamp="$(backup_stamp)-$(git -C "$APP_DIR" rev-parse --short "${OLD_REV:-HEAD}")"
  run mkdir -p "$BACKUP_DIR/db" "$BACKUP_DIR/files" ||
    fail "Can't create $BACKUP_DIR (create it once with: sudo install -d -o $(id -un) $BACKUP_DIR)."

  db_resolve
  if [ "$DB_ENGINE" != none ]; then
    backup_db "$stamp" || return 1
  fi
  if [ -n "$BACKUP_PATHS" ]; then
    backup_files "$stamp" || return 1
  fi
  [ "$DB_ENGINE" != none ] || [ -n "$BACKUP_PATHS" ] || warn "Backups are on but there is nothing to back up (DB_ENGINE=none, no BACKUP_PATHS)."
  return 0
}

backup_db() {
  local stamp="$1" out
  case "$DB_ENGINE" in
    postgres)
      need_cmd pg_dump || [ "${DRY_RUN:-0}" = 1 ] ||
        fail "pg_dump is not installed (sudo apt install postgresql-client-16; its major version must be >= the server's)."
      out="$BACKUP_DIR/db/$APP_NAME-$stamp.dump"
      step "Dumping PostgreSQL $DB_NAME on $DB_HOST:$DB_PORT"
      if [ "${DRY_RUN:-0}" = 1 ]; then
        run pg_dump -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -Fc --no-owner --no-privileges -f "$out"
      else
        PGPASSWORD="$DB_PASS" PGSSLMODE="${DB_SSLMODE:-prefer}" PGCONNECT_TIMEOUT=10 \
          pg_dump -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" \
          -Fc --no-owner --no-privileges -f "$out.partial" || { rm -f "$out.partial"; return 1; }
        mv "$out.partial" "$out"
      fi
      ;;
    mysql)
      need_cmd mysqldump || [ "${DRY_RUN:-0}" = 1 ] || fail "mysqldump is not installed (sudo apt install mysql-client)."
      out="$BACKUP_DIR/db/$APP_NAME-$stamp.sql.gz"
      step "Dumping MySQL $DB_NAME on $DB_HOST:$DB_PORT"
      local opts="--single-transaction --quick --routines --triggers --no-tablespaces"
      if [ "${DRY_RUN:-0}" = 1 ]; then
        run mysqldump "-h$DB_HOST" "-P$DB_PORT" "-u$DB_USER" "$opts" "$DB_NAME" "| gzip > $out"
      else
        # Credentials go in a private option file, not the command line (visible in ps).
        local cnf pass="${DB_PASS//\\/\\\\}"
        pass="${pass//\"/\\\"}"
        cnf="$(mktemp)"
        chmod 600 "$cnf"
        printf '[client]\nuser="%s"\npassword="%s"\nhost="%s"\nport=%s\n' "$DB_USER" "$pass" "$DB_HOST" "$DB_PORT" >"$cnf"
        # shellcheck disable=SC2086
        if ! mysqldump --defaults-extra-file="$cnf" $opts "$DB_NAME" | gzip >"$out.partial"; then
          rm -f "$cnf" "$out.partial"
          return 1
        fi
        rm -f "$cnf"
        mv "$out.partial" "$out"
      fi
      ;;
  esac
  [ "${DRY_RUN:-0}" = 1 ] || info "Saved $out ($(du -h "$out" | cut -f1))"
  BACKUP_DB_FILE="$out"
  backup_upload "$out" db
  backup_prune "$BACKUP_DIR/db"
}

backup_files() {
  local stamp="$1" out="$BACKUP_DIR/files/$APP_NAME-$1.tar.gz" p paths=''
  for p in $BACKUP_PATHS; do
    if [ -e "$(abs_path "$p")" ]; then paths="$paths $p"; else warn "Backup path not found, skipped: $p"; fi
  done
  [ -n "$paths" ] || return 0
  step "Archiving$paths"
  # shellcheck disable=SC2086
  if [ "${DRY_RUN:-0}" = 1 ]; then
    run tar -czf "$out" -C "$APP_DIR" $paths
  else
    tar -czf "$out.partial" -C "$APP_DIR" $paths || { rm -f "$out.partial"; return 1; }
    mv "$out.partial" "$out"
    info "Saved $out ($(du -h "$out" | cut -f1))"
  fi
  backup_upload "$out" files
  backup_prune "$BACKUP_DIR/files"
}

# An S3 upload failure only warns: the local copy is already there.
backup_upload() {
  [ -n "$BACKUP_S3_URI" ] || return 0
  local dest
  dest="${BACKUP_S3_URI%/}/$2/$(basename "$1")"
  step "Uploading to $dest"
  if [ "${DRY_RUN:-0}" != 1 ] && ! need_cmd aws; then
    warn "aws CLI not installed; the backup stays on this server only."
    return 0
  fi
  # shellcheck disable=SC2086
  run aws s3 cp --only-show-errors "$1" "$dest" $BACKUP_S3_ARGS || warn "Upload to S3 failed; the backup stays on this server only."
}

# Keeps the newest BACKUP_KEEP files of this app in DIR.
backup_prune() {
  local dir="$1" f n=0
  [ -d "$dir" ] || return 0
  # shellcheck disable=SC2012  # names are ours: <app>-<date>-<sha>.<ext>
  ls -1t "$dir/$APP_NAME"-* 2>/dev/null | while IFS= read -r f; do
    n=$((n + 1))
    [ "$n" -le "$BACKUP_KEEP" ] || run rm -f "$f"
  done
}

restore_hint() {
  [ -n "${BACKUP_DB_FILE:-}" ] || return 0
  case "$DB_ENGINE" in
    postgres) echo "To restore the database: pg_restore --clean --if-exists --no-owner -h $DB_HOST -p $DB_PORT -U $DB_USER -d $DB_NAME $BACKUP_DB_FILE" ;;
    mysql) echo "To restore the database: gunzip -c $BACKUP_DB_FILE | mysql -h $DB_HOST -P $DB_PORT -u $DB_USER -p $DB_NAME" ;;
  esac
}
