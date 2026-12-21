# shellcheck shell=bash
# Restarting the app and checking it came back.

restart_services() {
  local s
  if [ -n "$RESTART_CMD" ]; then
    step "Restarting ($RESTART_CMD)"
    run_sh . "$RESTART_CMD"
  fi
  for s in $SERVICES; do
    step "Restarting $s"
    as_root systemctl restart "$s"
  done
  for s in $RELOAD_SERVICES; do
    step "Reloading $s"
    as_root systemctl reload "$s"
  done
}

wait_healthy() {
  [ -n "$HEALTH_URL" ] || return 0
  step "Health check $HEALTH_URL"
  if [ "${DRY_RUN:-0}" = 1 ]; then
    run curl -fsS --max-time 2 "$HEALTH_URL"
    return 0
  fi
  local i=0
  while [ "$i" -lt "$HEALTH_TIMEOUT" ]; do
    if curl -fsS --max-time 2 "$HEALTH_URL" >/dev/null 2>&1; then
      info "Healthy."
      return 0
    fi
    sleep 1
    i=$((i + 1))
  done
  local s
  for s in $SERVICES; do
    journalctl -u "$s" -n 40 --no-pager 2>/dev/null || true
  done
  fail "$HEALTH_URL didn't answer within ${HEALTH_TIMEOUT}s (service logs above)."
}

run_hook() {
  local name="$1" cmd="$2"
  [ -n "$cmd" ] || return 0
  step "Hook: $name"
  run_sh . "$cmd" || fail "Hook $name failed."
}
