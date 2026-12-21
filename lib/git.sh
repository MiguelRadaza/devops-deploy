# shellcheck shell=bash
# Pulling the code (fast-forward only) and working out what changed.

check_clean_tree() {
  if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    git status --short --untracked-files=no >&2
    fail "The server has uncommitted changes to tracked files (above). Commit or discard them first."
  fi
}

# Sets OLD_REV and NEW_REV. With --dry-run the checkout is left alone: NEW_REV is the fetched
# remote branch, so the plan shows what a real deploy would do.
pull_code() {
  local branch="${BRANCH:-$(git rev-parse --abbrev-ref HEAD)}"
  [ "$branch" != HEAD ] || fail "The checkout is on a detached HEAD; set BRANCH in the config."
  OLD_REV="$(git rev-parse HEAD)"

  step "Pulling $branch from $REMOTE"
  git fetch --quiet "$REMOTE" "$branch" || fail "git fetch $REMOTE $branch failed."
  local target
  target="$(git rev-parse "FETCH_HEAD")"

  if [ "$(git rev-parse --abbrev-ref HEAD)" != "$branch" ]; then
    fail "The checkout is on '$(git rev-parse --abbrev-ref HEAD)', not '$branch'. Switch it by hand first."
  fi
  git merge-base --is-ancestor "$OLD_REV" "$target" ||
    fail "Can't fast-forward to $REMOTE/$branch (history diverged, or the server is ahead)."

  if [ "${DRY_RUN:-0}" = 1 ]; then
    run git merge --ff-only --quiet "$target"
    NEW_REV="$target"
  else
    git merge --ff-only --quiet "$target" || fail "Can't fast-forward to $REMOTE/$branch."
    NEW_REV="$(git rev-parse HEAD)"
  fi

  if [ "$OLD_REV" = "$NEW_REV" ]; then
    info "Already up to date at $(git log -1 --format='%h %s' "$NEW_REV")."
  else
    git log --oneline "$OLD_REV..$NEW_REV" | sed 's/^/    /'
  fi
  export OLD_REV NEW_REV

  if [ "$SUBMODULES" = true ] || { [ "$SUBMODULES" = auto ] && [ -f .gitmodules ]; }; then
    if [ "$OLD_REV" != "$NEW_REV" ] || [ "${FULL:-0}" = 1 ]; then
      step "Updating submodules"
      run git submodule update --init --recursive
    fi
  fi
}

# changed PATH... : true when the pull touched any of the paths (relative to APP_DIR), or on --full.
changed() {
  [ "${FULL:-0}" = 1 ] && return 0
  [ "$OLD_REV" != "$NEW_REV" ] || return 1
  ! git -C "$APP_DIR" diff --quiet "$OLD_REV" "$NEW_REV" -- "$@"
}

any_change() { [ "${FULL:-0}" = 1 ] || [ "$OLD_REV" != "$NEW_REV" ]; }
