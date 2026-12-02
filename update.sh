#!/usr/bin/env bash
# Install a chosen Disk Watch version from the local Git checkout, preview it,
# or roll back to the previously installed one. See docs/operations.md.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: sudo bash update.sh [--check] [--latest | --version TAG | --main]
       sudo bash update.sh --rollback

  (no option)     Same as --latest.
  --latest        Install the newest release tag (vX.Y.Z).
  --version TAG   Install exactly this release tag.
  --main          Install the current tip of origin/main (unreleased code).
  --check         Show what would be installed and the commits in between;
                  install nothing. Combine with --latest/--version/--main.
  --rollback      Reinstall the version that was installed before the last
                  update.

After installing, a test scan is run (systemctl start disk-watch.service).
If it fails, the previous version is reinstalled automatically.
Environment: DISK_WATCH_REPO (default /opt/disk-watch),
             DISK_WATCH_STATE_DIR (default /var/lib/disk-watch).
USAGE
}

# Everything runs inside main(): bash parses the whole function before
# executing it, so checking out another version (which rewrites this file)
# cannot change the code of the update that is already running.
main() {
  mode=latest target_tag='' check=0
  while (($#)); do
    case $1 in
      --latest) mode=latest; shift ;;
      --main) mode=main; shift ;;
      --version)
        (($# >= 2)) && [[ -n $2 ]] || { echo 'Missing value for --version' >&2; exit 2; }
        mode=version target_tag=$2; shift 2 ;;
      --rollback) mode=rollback; shift ;;
      --check) check=1; shift ;;
      --help|-h) usage; exit 0 ;;
      *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
  done
  [[ $mode != rollback || $check == 0 ]] || { echo '--check cannot be combined with --rollback' >&2; exit 2; }
  if [[ $mode == version && ! $target_tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Invalid release tag: $target_tag (expected vX.Y.Z)" >&2; exit 2
  fi

  [[ ${EUID} -eq 0 ]] || { echo 'Run with sudo' >&2; exit 1; }
  REPO_DIR=${DISK_WATCH_REPO:-/opt/disk-watch}
  STATE_DIR=${DISK_WATCH_STATE_DIR:-/var/lib/disk-watch}
  DEPLOY_STATE="$STATE_DIR/deploy.state"
  [[ -d "$REPO_DIR/.git" ]] || { echo "Not a Git checkout: $REPO_DIR" >&2; exit 1; }
  cd "$REPO_DIR"

  # This runs as root: never run repository hooks or a configured fsmonitor.
  git_safe() { git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }

  require_clean() { # $1 = context for the message
    local status
    status=$(git_safe status --porcelain) || { echo "Cannot inspect Git checkout ($1); nothing installed" >&2; exit 1; }
    [[ -z $status ]] || { echo "Checkout has local modifications ($1); nothing installed" >&2; exit 1; }
  }

  # deploy.state: "current <sha> <label>" and "previous <sha> <label>" lines.
  read_state() { # $1 = current|previous; prints "sha label" or nothing
    [[ -f $DEPLOY_STATE ]] || return 0
    awk -v k="$1" '$1==k && $2 ~ /^[0-9a-f]{40}$/ {print $2, $3; exit}' "$DEPLOY_STATE"
  }
  write_state() { # $1 cur sha, $2 cur label, $3 prev sha, $4 prev label
    install -d -m 700 -- "$STATE_DIR"
    printf 'current %s %s\nprevious %s %s\n' "$1" "$2" "$3" "$4" > "$DEPLOY_STATE.tmp"
    chmod 600 -- "$DEPLOY_STATE.tmp"
    mv -f -- "$DEPLOY_STATE.tmp" "$DEPLOY_STATE"
  }

  # Checkout a commit, validate it and install it. Returns nonzero on failure.
  install_commit() { # $1 sha
    git_safe checkout --quiet --detach "$1" || { echo "Cannot check out $1" >&2; return 1; }
    require_clean 'after checkout'
    bash ./install.sh --preflight || { echo "Preflight failed for $1" >&2; return 1; }
    bash ./install.sh || { echo "Install failed for $1" >&2; return 1; }
  }

  # A quick end-to-end check of the installed monitor: one real scan.
  smoke_test() {
    systemctl start disk-watch.service || {
      echo 'Test scan failed: see journalctl -u disk-watch.service -n 30' >&2; return 1;
    }
  }

  require_clean 'before update'
  installed=$(read_state current)
  installed_sha=${installed%% *} installed_label=${installed#* }
  recorded=1
  if [[ -z $installed ]]; then
    # Nothing recorded yet (fresh clone or an older installer): the installed
    # files are unknown, so always install the target. The checkout's HEAD is
    # the best guess for a restore if that install fails.
    recorded=0
    installed_sha=$(git_safe rev-parse HEAD) installed_label=unrecorded
  fi

  if [[ $mode == rollback ]]; then
    previous=$(read_state previous)
    [[ -n $previous ]] || { echo "No previous version recorded in $DEPLOY_STATE; nothing to roll back to" >&2; exit 1; }
    target_sha=${previous%% *} target_label=${previous#* }
  else
    git_safe fetch --quiet --tags --prune origin || { echo 'git fetch failed; nothing installed' >&2; exit 1; }
    case $mode in
      latest)
        target_tag=$(git_safe tag --list 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | head -n 1)
        [[ -n $target_tag ]] || { echo 'No release tag found; use --version or --main' >&2; exit 1; }
        ;;
    esac
    if [[ $mode == main ]]; then
      target_sha=$(git_safe rev-parse --verify --quiet 'refs/remotes/origin/main^{commit}') || {
        echo 'origin/main not found' >&2; exit 1; }
      target_label="main@$(git_safe rev-parse --short "$target_sha")"
    else
      target_sha=$(git_safe rev-parse --verify --quiet "refs/tags/$target_tag^{commit}") || {
        echo "Release tag not found: $target_tag" >&2; exit 1; }
      target_label=$target_tag
    fi
  fi

  echo "Installed: $installed_label ($(git_safe rev-parse --short "$installed_sha"))"
  echo "Target:    $target_label ($(git_safe rev-parse --short "$target_sha"))"
  if ((check)); then
    ((recorded)) || echo 'No version recorded by update.sh yet: the target will be installed. Compared with the checkout:'
    if [[ $installed_sha == "$target_sha" ]]; then
      if ((recorded)); then echo 'Already installed; nothing to do.'; else echo 'The checkout is already at the target commit.'; fi
    elif git_safe merge-base --is-ancestor "$installed_sha" "$target_sha"; then
      echo 'Changes:'; git_safe log --oneline --no-decorate "$installed_sha..$target_sha"
    else
      echo 'Target is older than or diverges from the installed version (downgrade):'
      git_safe log --oneline --no-decorate "$target_sha..$installed_sha"
    fi
    exit 0
  fi
  if ((recorded)) && [[ $installed_sha == "$target_sha" && $mode != rollback ]]; then
    echo 'Already installed; nothing to do.'
    exit 0
  fi

  if install_commit "$target_sha" && smoke_test; then
    write_state "$target_sha" "$target_label" "$installed_sha" "$installed_label"
    echo "Disk Watch $target_label installed. Previous: $installed_label (sudo bash $REPO_DIR/update.sh --rollback)"
    exit 0
  fi

  echo "Update to $target_label failed; reinstalling $installed_label" >&2
  if install_commit "$installed_sha" && smoke_test; then
    echo "Restored $installed_label. Nothing else changed." >&2
  else
    echo "AUTOMATIC RESTORE FAILED. Monitoring may be down. Checkout: $REPO_DIR, previous commit: $installed_sha" >&2
  fi
  exit 1
}

main "$@"
