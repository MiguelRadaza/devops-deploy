# shellcheck shell=bash
# deploy APP --init : first-time setup of an app on a server, in two runs.
#   Run 1: creates an SSH deploy key for this app and prints it. Add it to the repo's deploy keys.
#   Run 2: checks the key works and clones REPO into APP_DIR. Then add .env and deploy with --full.
# Each app gets its own key and SSH host alias (github.com-APP), because GitHub accepts a deploy key
# on one repository only.

init_app() {
  [ -n "$REPO" ] || fail "Set REPO in $CONFIG_FILE (e.g. REPO=git@github.com:owner/repo.git)."
  [ "${APP_DIR_FROM_CONFIG:-0}" = 1 ] || fail "Set APP_DIR in $CONFIG_FILE (e.g. APP_DIR=/opt/$APP_NAME)."
  if [ "$(id -u)" = 0 ]; then
    warn "Running as root: the key and the checkout will belong to root. Run as the deploy user, without sudo."
  fi
  title "Setting up $APP_NAME"
  info "Repo: $REPO"
  info "Into: $APP_DIR"

  local url="$REPO" host='' path=''
  case "$REPO" in
    https://* | http://* | file://* | /*)
      info "Not an SSH URL: no deploy key needed (the repo must be public, or the URL must carry credentials)."
      ;;
    *@*:*)
      host="${REPO#*@}"
      host="${host%%:*}"
      path="${REPO#*:}"
      init_deploy_key "$host" "$path"
      url="${REPO%%@*}@$host-$APP_NAME:$path"
      ;;
    *) fail "Can't read REPO=$REPO (use git@host:owner/repo.git or https://...)." ;;
  esac

  init_clone "$url"
  init_next_steps
}

init_deploy_key() {
  local host="$1" path="$2" alias="$1-$APP_NAME"
  local key="${DEPLOY_KEY:-$HOME/.ssh/deploy_$APP_NAME}"
  local ssh_config="$HOME/.ssh/config" known="$HOME/.ssh/known_hosts"

  run mkdir -p "$HOME/.ssh"
  run chmod 700 "$HOME/.ssh"
  if [ -f "$key" ]; then
    info "Deploy key: $key (exists)"
  else
    step "Creating deploy key $key"
    run ssh-keygen -q -t ed25519 -N "" -C "deploy-$APP_NAME@$(hostname)" -f "$key"
  fi

  if [ -f "$ssh_config" ] && grep -q "^Host $alias\$" "$ssh_config"; then
    info "SSH alias: $alias (exists in $ssh_config)"
  else
    step "Adding SSH alias $alias to $ssh_config"
    if [ "${DRY_RUN:-0}" = 1 ]; then
      run "append Host $alias (HostName $host, IdentityFile $key) to $ssh_config"
    else
      printf '\nHost %s\n  HostName %s\n  User git\n  IdentityFile %s\n  IdentitiesOnly yes\n' \
        "$alias" "$host" "$key" >>"$ssh_config"
      chmod 600 "$ssh_config"
    fi
  fi

  if ! { [ -f "$known" ] && ssh-keygen -F "$host" -f "$known" >/dev/null 2>&1; }; then
    step "Adding $host to known_hosts"
    if [ "${DRY_RUN:-0}" = 1 ]; then
      run ssh-keyscan "$host" ">> $known"
    else
      ssh-keyscan -t ed25519,ecdsa,rsa "$host" 2>/dev/null >>"$known" || fail "Couldn't reach $host to read its host key."
      chmod 600 "$known"
      ssh-keygen -l -F "$host" -f "$known" 2>/dev/null | grep -v '^#' | sed 's/^/    /' || true
      info "Check these fingerprints against the host's published ones (GitHub: docs.github.com, \"GitHub's SSH key fingerprints\")."
    fi
  fi

  step "Checking the key can read the repo"
  if GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes}" git ls-remote "git@$alias:$path" HEAD >/dev/null 2>&1; then
    info "Access OK."
    return 0
  fi

  local settings="the repository's deploy keys settings"
  case "$host" in
    github.com) settings="https://github.com/${path%.git}/settings/keys/new" ;;
    gitlab.com) settings="https://gitlab.com/${path%.git}/-/settings/repository (Deploy keys)" ;;
    bitbucket.org) settings="https://bitbucket.org/${path%.git}/admin/access-keys/" ;;
  esac
  echo
  echo "------------------------ ADD THIS KEY TO THE REPO'S DEPLOY KEYS ------------------------"
  if [ -f "$key.pub" ]; then cat "$key.pub"; else echo "(created on the real run: $key.pub)"; fi
  echo "-----------------------------------------------------------------------------------------"
  echo "1. Open $settings"
  echo "2. Title: $APP_NAME@$(hostname). Paste the key above. Leave \"Allow write access\" off."
  echo "3. Run again: $DEPLOY_CMD $(init_app_arg) --init"
  exit 0
}

init_clone() {
  local url="$1"
  if [ -d "$APP_DIR/.git" ]; then
    info "$APP_DIR is already a git checkout."
    if [ "$(git -C "$APP_DIR" remote get-url "$REMOTE" 2>/dev/null)" != "$url" ]; then
      step "Pointing $REMOTE at $url"
      run git -C "$APP_DIR" remote set-url "$REMOTE" "$url"
    fi
    return 0
  fi
  if [ -d "$APP_DIR" ] && [ -n "$(ls -A "$APP_DIR" 2>/dev/null)" ]; then
    fail "$APP_DIR exists and isn't empty; move its files away or pick another APP_DIR."
  fi
  if [ ! -d "$APP_DIR" ]; then
    if [ "${DRY_RUN:-0}" = 1 ] || ! mkdir -p "$APP_DIR" 2>/dev/null; then
      step "Creating $APP_DIR"
      as_root install -d -o "$(id -un)" -g "$(id -gn)" "$APP_DIR" || fail "Couldn't create $APP_DIR."
    fi
  fi
  step "Cloning into $APP_DIR"
  if [ -n "$BRANCH" ]; then
    GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes}" run git clone --origin "$REMOTE" --branch "$BRANCH" "$url" "$APP_DIR" || fail "git clone failed."
  else
    GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes}" run git clone --origin "$REMOTE" "$url" "$APP_DIR" || fail "git clone failed."
  fi
}

init_next_steps() {
  step "Next steps"
  local f n=1
  for f in $REQUIRED_FILES; do
    if [ ! -e "$(abs_path "$f")" ]; then
      echo "$n. Create $(abs_path "$f")"
      n=$((n + 1))
    fi
  done
  if is_true "$BACKUP_ENABLED" && [ ! -d "$BACKUP_DIR" ]; then
    echo "$n. Create the backup folder: sudo install -d -o $(id -un) $BACKUP_DIR"
    n=$((n + 1))
  fi
  if [ -n "$SERVICES" ]; then
    echo "$n. Make sure the systemd unit(s) exist and are enabled: $SERVICES"
    n=$((n + 1))
  fi
  echo "$n. First deploy: $DEPLOY_CMD $(init_app_arg) --full"
}

# How the user named the app on the command line, to repeat it in instructions.
init_app_arg() {
  if [ -n "${APP_ARG:-}" ]; then printf '%s' "$APP_ARG"; else printf -- '--config %s' "$CONFIG_FILE"; fi
}
