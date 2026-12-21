# shellcheck shell=bash
# shellcheck disable=SC2034  # RESTART_NEEDED and DID_WORK are read by bin/deploy
# Laravel / PHP app served by PHP-FPM (set RELOAD_SERVICES="php8.3-fpm" in the config).
#   composer.json / lock changed  -> composer install
#   package.json / lock changed   -> npm ci
#   any PHP code changed          -> migrate --force, npm run build, artisan optimize, queue:restart,
#                                    reload PHP-FPM
#   database/migrations changed   -> counts as a schema change (backup first when BACKUP_ON=migrate)

laravel_defaults() {
  : "${LARAVEL_DIR:=.}"
  : "${PHP_BIN:=php}"
  : "${COMPOSER_INSTALL_CMD:=composer install --no-dev --prefer-dist --optimize-autoloader --no-interaction --no-progress}"
  : "${LARAVEL_NPM:=auto}"                # auto = when package.json exists | true | false
  : "${LARAVEL_NPM_INSTALL_CMD:=npm ci --no-audit --no-fund --loglevel=error}"
  : "${LARAVEL_NPM_BUILD_CMD:=npm run build}"
  : "${LARAVEL_ASSETS_WATCH:=resources package.json package-lock.json vite.config.js vite.config.ts}"
  : "${LARAVEL_MIGRATE_CMD=$PHP_BIN artisan migrate --force}"
  : "${LARAVEL_MIGRATIONS:=database/migrations}"
  : "${LARAVEL_OPTIMIZE_CMD=$PHP_BIN artisan optimize}"
  : "${LARAVEL_QUEUE_RESTART:=true}"
  : "${LARAVEL_MAINTENANCE:=false}"        # true = artisan down while migrating
  : "${LARAVEL_WATCH:=$LARAVEL_DIR}"
  LARAVEL_FORCE=0 LARAVEL_NPM_FORCE=0 LARAVEL_IS_DOWN=0
  if [ "$LARAVEL_NPM" = auto ]; then
    if [ -f "$APP_DIR/$LARAVEL_DIR/package.json" ]; then LARAVEL_NPM=true; else LARAVEL_NPM=false; fi
  fi
}

laravel_path() { if [ "$LARAVEL_DIR" = . ]; then printf '%s' "$1"; else printf '%s/%s' "$LARAVEL_DIR" "$1"; fi; }

laravel_install() {
  [ -f "$APP_DIR/$LARAVEL_DIR/artisan" ] || [ "${DRY_RUN:-0}" = 1 ] || fail "No artisan file in $APP_DIR/$LARAVEL_DIR."
  if [ ! -d "$APP_DIR/$LARAVEL_DIR/vendor" ] || changed "$(laravel_path composer.json)" "$(laravel_path composer.lock)"; then
    step "Installing Composer packages"
    run_sh "$LARAVEL_DIR" "$COMPOSER_INSTALL_CMD" || fail "composer install failed."
    LARAVEL_FORCE=1
  fi
  if is_true "$LARAVEL_NPM"; then
    if [ ! -d "$APP_DIR/$LARAVEL_DIR/node_modules" ] || changed "$(laravel_path package.json)" "$(laravel_path package-lock.json)"; then
      step "Installing npm packages"
      run_sh "$LARAVEL_DIR" "$LARAVEL_NPM_INSTALL_CMD" || fail "npm install failed."
      LARAVEL_NPM_FORCE=1
    fi
  fi
}

laravel_code_changed() {
  # shellcheck disable=SC2086  # a list of paths
  [ "$LARAVEL_FORCE" = 1 ] || [ "${FORCE_RESTART:-0}" = 1 ] || changed $LARAVEL_WATCH
}

laravel_schema_changed() {
  [ -n "$LARAVEL_MIGRATE_CMD" ] && changed "$(laravel_path "$LARAVEL_MIGRATIONS")"
}

laravel_migrate() {
  [ -n "$LARAVEL_MIGRATE_CMD" ] && laravel_code_changed || return 0
  if is_true "$LARAVEL_MAINTENANCE"; then
    step "Maintenance mode on"
    run_sh "$LARAVEL_DIR" "$PHP_BIN artisan down --retry=15"
    LARAVEL_IS_DOWN=1
    add_fail_hint "The app is still in maintenance mode: cd $APP_DIR/$LARAVEL_DIR && $PHP_BIN artisan up"
  fi
  step "Migrating the database (laravel)"
  run_sh "$LARAVEL_DIR" "$LARAVEL_MIGRATE_CMD" || fail "Migration failed."
}

laravel_prepare() {
  laravel_code_changed || return 0
  if is_true "$LARAVEL_NPM"; then
    local w watch=''
    for w in $LARAVEL_ASSETS_WATCH; do watch="$watch $(laravel_path "$w")"; done
    # shellcheck disable=SC2086
    if [ "$LARAVEL_NPM_FORCE" = 1 ] || changed $watch; then
      step "Building front-end assets"
      run_sh "$LARAVEL_DIR" "$LARAVEL_NPM_BUILD_CMD" || fail "Asset build failed."
    fi
  fi
  if [ -n "$LARAVEL_OPTIMIZE_CMD" ]; then
    step "Caching config, routes and views"
    run_sh "$LARAVEL_DIR" "$LARAVEL_OPTIMIZE_CMD" || fail "artisan optimize failed."
  fi
  if is_true "$LARAVEL_QUEUE_RESTART"; then
    step "Restarting queue workers"
    run_sh "$LARAVEL_DIR" "$PHP_BIN artisan queue:restart"
  fi
  if [ "$LARAVEL_IS_DOWN" = 1 ]; then
    step "Maintenance mode off"
    run_sh "$LARAVEL_DIR" "$PHP_BIN artisan up"
    LARAVEL_IS_DOWN=0
  fi
  RESTART_NEEDED=1
  DID_WORK=1
}

laravel_build() { :; }
