# shellcheck shell=bash
# shellcheck disable=SC2034  # RESTART_NEEDED and DID_WORK are read by bin/deploy
# Node / Angular / React / Vite builds. A static frontend is built into a temp folder and swapped
# in only when the build succeeds, so the web server keeps serving the old build meanwhile.
#   package.json / lock changed -> npm ci
#   NODE_WATCH changed          -> build (and restart SERVICES when NODE_IS_SERVICE=true)

node_defaults() {
  : "${NODE_DIR:=.}"
  : "${NODE_INSTALL_CMD:=npm ci --no-audit --no-fund --loglevel=error}"
  : "${NODE_BUILD_CMD:=npm run build}"   # {out} = temp output folder, e.g. npx ng build --output-path {out}
  : "${NODE_DIST:=}"                      # final output folder relative to NODE_DIR, e.g. dist/frontend
  : "${NODE_WATCH:=$NODE_DIR}"
  : "${NODE_IS_SERVICE:=false}"           # true for a Node server (Express, Nest, Next...): build, then restart
  NODE_FORCE=0
}

node_install() {
  if [ ! -d "$APP_DIR/$NODE_DIR/node_modules" ] || changed "$NODE_DIR/package.json" "$NODE_DIR/package-lock.json"; then
    step "Installing npm packages ($NODE_DIR)"
    run_sh "$NODE_DIR" "$NODE_INSTALL_CMD" || fail "npm install failed."
    NODE_FORCE=1
  fi
}

node_schema_changed() { return 1; }
node_migrate() { :; }

# shellcheck disable=SC2086  # a list of paths
node_wants_build() { [ "$NODE_FORCE" = 1 ] || changed $NODE_WATCH; }

node_do_build() {
  step "Building $NODE_DIR"
  case "$NODE_BUILD_CMD" in
    *'{out}'*)
      [ -n "$NODE_DIST" ] || fail "NODE_BUILD_CMD uses {out} but NODE_DIST is not set."
      local dist="$APP_DIR/$NODE_DIR/$NODE_DIST"
      run rm -rf "$dist-next"
      run_sh "$NODE_DIR" "${NODE_BUILD_CMD//\{out\}/$NODE_DIST-next}" ||
        fail "Build failed; the previous build is still being served."
      run rm -rf "$dist-prev"
      if [ -d "$dist" ]; then run mv "$dist" "$dist-prev"; fi
      run mv "$dist-next" "$dist"
      info "Swapped in the new build (previous kept at $NODE_DIST-prev)."
      ;;
    *)
      run_sh "$NODE_DIR" "$NODE_BUILD_CMD" || fail "Build failed."
      ;;
  esac
  DID_WORK=1
}

# A Node server builds before the restart; a static frontend builds after the API is back up.
node_prepare() {
  if is_true "$NODE_IS_SERVICE" && { node_wants_build || [ "${FORCE_RESTART:-0}" = 1 ]; }; then
    node_wants_build && node_do_build
    RESTART_NEEDED=1
    DID_WORK=1
  fi
}

node_build() {
  if ! is_true "$NODE_IS_SERVICE" && node_wants_build; then node_do_build; fi
}
