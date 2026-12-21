# Nightly AI tools update, run as the user by launchd (org.nixos.update-ai-tools).
# Run it now with: launchctl kickstart gui/$(id -u)/org.nixos.update-ai-tools
#
# In its own clone of the config repo: move the nix-ai-tools lock entry (and
# nothing else), commit, build the AI tools bundle, load the system's written pi
# extensions into its new pi, and build the system configuration from that
# commit (the guard: main must always build), push, then install exactly the
# revision it verified into the AI profile and copy its apps to /Applications.
# The profile holds only nix-ai-tools packages; skills, prompts and extensions
# change only when the user switches. Nothing is ever applied to the system. A
# failed build or check pushes and installs nothing; a failed install leaves the
# previous profile and apps in place. Any failure exits non-zero, and a rerun
# starts over safely; retrying and alerting belong to the caller (the module's
# `wrapper` option).

# Site configuration comes from the launchd agent's environment (set by
# modules/darwin/update-ai-tools.nix); a scratch repo, profile and state
# directory can be substituted for tests.
usage="set by the update-ai-tools launchd agent; run it with launchctl kickstart gui/\$(id -u)/org.nixos.update-ai-tools"
repo_url="${UPDATE_AI_TOOLS_REPO:?$usage}"
attr="${UPDATE_AI_TOOLS_ATTR:?$usage}"
system_attr="${UPDATE_AI_TOOLS_SYSTEM_ATTR:?$usage}"
extensions_attr="${UPDATE_AI_TOOLS_PI_EXTENSIONS_ATTR:?$usage}"
profile="${UPDATE_AI_TOOLS_PROFILE:-$HOME/.local/state/nix/profiles/ai}"
state="${AI_TOOLS_STATE:-$HOME/.local/state/ai-tools}"
checkout="${UPDATE_AI_TOOLS_CHECKOUT:-$state/checkout}"
applications="${UPDATE_AI_TOOLS_APPLICATIONS:-/Applications}"

mkdir -p "$state"
set -o errtrace   # the ERR trap must fire inside functions too
step="start"
trap 'echo "FAILED at $step" >&2' ERR

echo "==> $(date '+%Y-%m-%d %H:%M')"

# Build the bundle, load the written pi extensions into its pi, and build the
# system configuration, all from one committed revision; every step must
# succeed before that revision is pushed or installed. The out-links keep the
# results from Nix's own clean-up, which runs when the disk is low and deletes
# any build that nothing points at.
verified_rev=""
verify() {
  local rev="$1"
  [ "$rev" = "$verified_rev" ] && return 0
  step="build ai-tools ($rev)"
  local out extensions
  out=$(nix build --out-link "$state/bundle" --print-out-paths "git+file://$checkout?rev=$rev#$attr")
  step="smoke ai-tools ($rev)"
  ai-tools-smoke "$out"
  step="pi extension guard ($rev)"
  extensions=$(nix build --out-link "$state/extensions" --print-out-paths "git+file://$checkout?rev=$rev#$extensions_attr")
  ai-tools-extension-check "$out" "$extensions"
  step="system build guard ($rev)"
  nix build --no-link "git+file://$checkout?rev=$rev#$system_attr"
  verified_rev="$rev"
}

# Move the nix-ai-tools lock entry and commit when it changed; sets
# lock_changed. Only that entry: everything else in the lock reaches the
# machine through a deliberate commit and switch.
# Called as a plain statement, never as an if condition, so that errexit and
# the ERR trap still apply and a failure is never mistaken for "unchanged".
update_lock() {
  step="nix flake update"
  nix flake update nix-ai-tools
  lock_changed=false
  if ! git diff --quiet flake.lock; then
    step="commit"
    git commit --quiet -m "chore: update AI tools" flake.lock
    lock_changed=true
  fi
}

sync_with_origin() {
  if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ]; then
    git rebase --abort || true
  fi
  git fetch --quiet origin main
  git reset --quiet --hard origin/main
}

step="git fetch"
if [[ ! -d "$checkout/.git" ]]; then
  git clone --quiet "$repo_url" "$checkout"
fi
cd "$checkout"
sync_with_origin

update_lock
if [ "$lock_changed" = true ]; then
  verify "$(git rev-parse HEAD)"
  step="push"
  if ! git push --quiet origin HEAD:main; then
    # Someone pushed meanwhile. Start over from their main once; never rebase.
    echo "Push rejected; redoing the update on top of origin/main."
    sync_with_origin
    update_lock
    if [ "$lock_changed" = true ]; then
      verify "$(git rev-parse HEAD)"
      step="push (after redo)"
      git push --quiet origin HEAD:main
    else
      echo "Lock already current on origin/main."
    fi
  fi
  echo "Main is at $(git rev-parse --short HEAD)."
else
  echo "Lock file unchanged."
fi

# Install exactly the verified revision of main, changed tonight or not.
rev=$(git rev-parse HEAD)
verify "$rev"
step="install profile"
previous=$(readlink "$profile" 2>/dev/null || true)   # e.g. ai-41-link

# Puts the profile back on the generation it had before this run (by number:
# a plain rollback would go to the one before the newest, which after a manual
# rollback is not the same).
restore_profile() {
  if [ -n "$previous" ] && [ "$(readlink "$profile" 2>/dev/null || true)" != "$previous" ]; then
    local gen="${previous%-link}"
    gen="${gen##*-}"
    nix profile rollback --profile "$profile" --to "$gen"
    echo "Rolled the AI profile back to generation $gen." >&2
  fi
}

nix build --profile "$profile" "git+file://$checkout?rev=$rev#$attr"
step="smoke profile"
if ! ai-tools-smoke "$profile"; then
  restore_profile
  false
fi
echo "AI profile at $(readlink -f "$profile")."

# Apps that must live in /Applications (CuaDriver.app hard-codes that path and
# its daemon is launched by name). /Applications is admin-writable, so this
# runs as the user. Running the store copy would taint the store, so the app is
# copied. A copy is replaced whenever its version differs from the profile's,
# older or newer, so after a run the app always matches the profile. A manual
# `nix profile rollback` does not touch /Applications; the next run installs
# main into the profile again and the matching app with it.
app_version() { /usr/bin/plutil -extract CFBundleShortVersionString raw "$1/Contents/Info.plist"; }

# Moves an app to the Trash (never rm -rf). Moving a directory needs write
# access to it, so a read-only copy (the store's modes) is made writable first;
# macOS App Management refuses that chmod to a launchd job once the app has been
# launched, and then the Trash refuses too.
discard() {
  [ -e "$1" ] || return 0
  chmod -R u+w "$1" 2>/dev/null || true
  /usr/bin/trash "$1"
}

# Replace $2 with a copy of $1 so that a complete app is always in place:
# copy beside the target, stop the old daemon, rename the old app aside, rename
# the copy in, then move the old app to the Trash. mv -T (GNU) never moves into
# an existing directory. On failure: the old app is
# back in place, the copy is gone, app_error says why, and it returns 1.
# Called as an if condition, where errexit is off, so every command is checked.
install_app() {
  local src="$1" target="$2"
  local staged old
  staged="$(dirname "$target")/.$(basename "$target").new"
  old="$(dirname "$target")/.$(basename "$target").old"
  if ! discard "$staged" || ! discard "$old"; then
    app_error="a leftover $staged or $old could not be moved to the Trash; in Terminal run: chmod -R u+w <it> && /usr/bin/trash <it>"
    return 1
  fi
  if ! /usr/bin/ditto "$src" "$staged" || ! chmod -R u+w "$staged"; then
    # ditto keeps the store's read-only modes; the copy must stay deletable.
    app_error="could not copy $src to $staged"
    discard "$staged" || true
    return 1
  fi
  if [ -e "$target" ]; then
    # Bounded: a bundle macOS is still assessing can hang at exec.
    if [ -x "$target/Contents/MacOS/cua-driver" ]; then
      timeout --kill-after 5 30 "$target/Contents/MacOS/cua-driver" stop || true
    fi
    if ! mv -T "$target" "$old"; then
      app_error="could not move the old $target aside (macOS App Management may be blocking it)"
      discard "$staged" || true
      return 1
    fi
  fi
  if ! mv -T "$staged" "$target"; then
    app_error="could not move the new copy into $target"
    if [ -e "$old" ]; then mv -T "$old" "$target" || app_error="$app_error, and could not restore the old app from $old"; fi
    discard "$staged" || true
    return 1
  fi
  if ! discard "$old"; then
    echo "warning: could not move $old to the Trash; the next run fails until it is gone." >&2
  fi
}

step="install apps"
for app in "$profile"/Applications/*.app; do
  [ -e "$app" ] || continue
  target="$applications/$(basename "$app")"
  if [ -d "$target" ] && [ "$(app_version "$target")" = "$(app_version "$app")" ]; then
    continue
  fi
  app_error=""
  if ! install_app "$(readlink -f "$app")" "$target"; then
    echo "$app_error" >&2
    step="install $(basename "$app"): $app_error"
    # Keep the app and the profile in step: the profile goes back to the
    # generation whose app is still installed.
    restore_profile
    false
  fi
  echo "Installed $target $(app_version "$target")."
done

# The package repo can stop publishing while this job keeps succeeding with old
# tools, so the run fails when Claude Code, which ships most days, is older than
# the newest release the previous run saw.
step="Claude Code is current"
installed=$("$profile/bin/claude" --version | cut -d ' ' -f 1)
if [ -f "$state/claude-latest" ]; then
  expected=$(<"$state/claude-latest")
  if [ "$(printf '%s\n' "$expected" "$installed" | sort -V | tail -n 1)" != "$installed" ]; then
    echo "Claude Code is $installed, but $expected was already out at the previous run." >&2
    false
  fi
fi
latest=$(curl --fail --silent --show-error --max-time 30 https://downloads.claude.ai/claude-code-releases/latest)
printf '%s\n' "$latest" > "$state/claude-latest"

step="trim"
nix-env --profile "$profile" --delete-generations +2

echo "Done."
