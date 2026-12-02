#!/usr/bin/env bash
# Offline updater tests with real local Git repositories: release selection,
# preview, rollback, automatic restore after a failed install or test scan,
# and refusal of dirty checkouts. No root, network, systemd or real install.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
# Minimal Debian CI containers have no Git and no network to install it; the
# Ubuntu jobs always run this suite.
command -v git >/dev/null || { echo "SKIP: git not installed; updater tests not run"; exit 0; }
export GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.email test@example.invalid
git config --global user.name test
git config --global init.defaultBranch main
git config --global advice.detachedHead false

# The real updater enforces root. Remove that one line from a throwaway copy.
RUNNER="$TMP/update.sh"
guard="  [[ \${EUID} -eq 0 ]] || { echo 'Run with sudo' >&2; exit 1; }"
grep -Fxq "$guard" "$ROOT/update.sh" || fail 'root guard changed; review test isolation'
awk -v guard="$guard" '$0 == guard {print "  : # root check disabled in test copy"; next} {print}' "$ROOT/update.sh" > "$RUNNER"
[[ $(grep -c 'root check disabled in test copy' "$RUNNER") == 1 ]] || fail 'failed to isolate root guard'

# Upstream repository: three versions; v1 and v2 are tagged, v3 is only on main.
mkdir -p "$TMP/work" "$TMP/bin"
cat > "$TMP/work/install.sh" <<'MOCK'
#!/usr/bin/env bash
v=$(cat VERSION)
case "${1:-}" in
  --preflight) echo "preflight $v" >> "$MOCK_LOG"; [[ ! -e $MOCK_DIR/fail-preflight-$v ]] ;;
  '') echo "install $v" >> "$MOCK_LOG"; echo "$v" > "$MOCK_DIR/installed" ;;
  *) exit 67 ;;
esac
MOCK
git -C "$TMP/work" init -q
for v in 1 2 3; do
  echo "$v" > "$TMP/work/VERSION"
  git -C "$TMP/work" add -A
  git -C "$TMP/work" commit -q -m "version $v"
  [[ $v == 3 ]] || git -C "$TMP/work" tag "v0.$v.0"
done
git clone -q --bare "$TMP/work" "$TMP/origin.git"
git clone -q "$TMP/origin.git" "$TMP/opt"
git -C "$TMP/opt" checkout -q v0.1.0          # what the host runs today

# systemctl mock: the test scan fails when fail-smoke-<installed version> exists.
cat > "$TMP/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash
[[ "$*" == 'start disk-watch.service' ]] || exit 66
echo "smoke $(cat "$MOCK_DIR/installed")" >> "$MOCK_LOG"
[[ ! -e $MOCK_DIR/fail-smoke-$(cat "$MOCK_DIR/installed") ]]
MOCK
chmod +x "$TMP/bin/systemctl"
export PATH="$TMP/bin:$PATH" MOCK_DIR="$TMP" MOCK_LOG="$TMP/log"
export DISK_WATCH_REPO="$TMP/opt" DISK_WATCH_STATE_DIR="$TMP/state"
echo 1 > "$TMP/installed"
up() { : > "$MOCK_LOG"; bash "$RUNNER" "$@" > "$TMP/out" 2> "$TMP/err"; }
installed() { cat "$TMP/installed"; }
state() { awk -v k="$1" '$1==k {print $3}' "$TMP/state/deploy.state"; }

# A repository hook must never run as root during the update.
printf '#!/bin/sh\ntouch "%s/hook-ran"\n' "$TMP" > "$TMP/opt/.git/hooks/post-checkout"
chmod +x "$TMP/opt/.git/hooks/post-checkout"

# Invalid arguments are rejected before anything else.
! up --version 'v1;rm' || fail 'malformed tag accepted'
! up --rollback --check || fail '--check with --rollback accepted'
! up --bogus || fail 'unknown option accepted'

# Missing checkout.
! DISK_WATCH_REPO="$TMP/missing" bash "$RUNNER" > /dev/null 2> "$TMP/err" || fail 'missing checkout accepted'
grep -Fq 'Not a Git checkout' "$TMP/err" || fail 'missing checkout diagnostic'

# Preview installs nothing.
up --check || { cat "$TMP/err"; fail '--check failed'; }
grep -Fq 'Target:    v0.2.0' "$TMP/out" || fail '--check did not pick latest tag'
grep -Fq 'version 2' "$TMP/out" || fail '--check did not list the commits'
[[ ! -s $MOCK_LOG && $(installed) == 1 && ! -e $TMP/state/deploy.state ]] || fail '--check installed or saved state'

# Default: newest release tag, never untagged main.
up || { cat "$TMP/err"; fail 'default update failed'; }
[[ $(installed) == 2 ]] || fail 'default did not install v0.2.0'
grep -Fxq 'smoke 2' "$MOCK_LOG" || fail 'no test scan after install'
[[ $(state current) == v0.2.0 && $(state previous) == unrecorded ]] || fail 'state after first update'
[[ $(stat -c %a "$TMP/state/deploy.state") == 600 ]] || fail 'deploy.state not private'
[[ ! -e $TMP/hook-ran ]] || fail 'repository hook ran during update'

# Already installed: nothing happens.
up --latest && grep -Fq 'Already installed' "$TMP/out" && [[ ! -s $MOCK_LOG ]] || fail 'reinstalled same version'

# Explicit version (downgrade) and rollback.
up --version v0.1.0 && [[ $(installed) == 1 ]] || fail '--version v0.1.0'
[[ $(state current) == v0.1.0 && $(state previous) == v0.2.0 ]] || fail 'state after --version'
up --rollback && [[ $(installed) == 2 ]] || fail '--rollback'
[[ $(state current) == v0.2.0 && $(state previous) == v0.1.0 ]] || fail 'state after --rollback'
! up --version v9.9.9 || fail 'missing tag accepted'
grep -Fq 'Release tag not found' "$TMP/err" || fail 'missing tag diagnostic'

# Failed test scan on the new version: previous version is reinstalled.
touch "$TMP/fail-smoke-3"
! up --main || fail 'failed test scan reported success'
[[ $(installed) == 2 ]] || fail 'not restored after failed test scan'
grep -Fq 'Restored v0.2.0' "$TMP/err" || fail 'restore not reported'
[[ $(state current) == v0.2.0 ]] || fail 'state changed after failed update'
rm "$TMP/fail-smoke-3"

# Failed preflight: nothing of the new version is installed, old one is reinstalled.
touch "$TMP/fail-preflight-3"
! up --main || fail 'failed preflight reported success'
! grep -Fxq 'install 3' "$MOCK_LOG" || fail 'installed despite failed preflight'
[[ $(installed) == 2 ]] || fail 'not on previous version after failed preflight'
rm "$TMP/fail-preflight-3"

# Unreleased main on explicit request.
up --main && [[ $(installed) == 3 ]] || fail '--main'
[[ $(state current) == main@* ]] || fail 'main label'

# Dirty checkout is refused before fetching or installing.
echo local >> "$TMP/opt/VERSION"
! up --latest || fail 'dirty checkout accepted'
grep -Fq 'local modifications' "$TMP/err" && [[ ! -s $MOCK_LOG ]] || fail 'dirty checkout diagnostic or side effects'
git -C "$TMP/opt" checkout -q -- VERSION

# Rollback without recorded history.
rm "$TMP/state/deploy.state"
! up --rollback || fail 'rollback without history accepted'
grep -Fq 'No previous version recorded' "$TMP/err" || fail 'rollback diagnostic'

# Fresh clone whose HEAD already is the newest release: nothing is recorded,
# so the release must still be installed (not "already installed").
rm -rf "$TMP/fresh" "$TMP/state2"
git clone -q "$TMP/origin.git" "$TMP/fresh"
git -C "$TMP/fresh" checkout -q v0.2.0
echo 0 > "$TMP/installed"
: > "$MOCK_LOG"
DISK_WATCH_REPO="$TMP/fresh" DISK_WATCH_STATE_DIR="$TMP/state2" bash "$RUNNER" --check > "$TMP/out" 2>&1 || fail 'fresh --check failed'
grep -Fq 'No version recorded' "$TMP/out" && [[ ! -s $MOCK_LOG ]] || fail 'fresh --check output or side effects'
DISK_WATCH_REPO="$TMP/fresh" DISK_WATCH_STATE_DIR="$TMP/state2" bash "$RUNNER" > "$TMP/out" 2>&1 || { cat "$TMP/out"; fail 'fresh install failed'; }
[[ $(installed) == 2 ]] || fail 'fresh clone at newest tag was not installed'

echo 'PASS: updater release selection, preview, rollback and automatic restore (offline, real Git)'
