#!/usr/bin/env bash
# Pull new commits from GitHub and restart the dashboard if anything changed.
# Runs every minute via hostcore-update.timer (as root). Manual:
#   sudo systemctl start hostcore-update.service
#
# Runs from root's own clone (/var/lib/hostcore/src, see install.sh). Two copies
# are updated: the root copy (root-run scripts + unit files, only ever from GitHub)
# and the dashboard folder (the running app, updated as its owner).

set -euo pipefail

[ "$(id -u)" -eq 0 ] || exec sudo "$0" "$@"

STATE=/var/lib/hostcore
SRC="$STATE/src"
CRED="$STATE/github-credentials"
# Renamed to HostCore (v1.16.0): root's folder moved from /var/lib/pi-dashboard - normally
# install.sh does that, this only catches a server where it did not get that far
OLD_STATE=/var/lib/pi-dashboard
if [ -d "$OLD_STATE" ] && [ ! -L "$OLD_STATE" ] && [ ! -e "$STATE" ]; then
    mv "$OLD_STATE" "$STATE"
    ln -s "$STATE" "$OLD_STATE"
    echo "📦 Moved $OLD_STATE -> $STATE"
fi
# -P: started through that link (old unit file), this is still the root copy
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# Started from the dashboard folder (old habit): hand over to the root copy
if [ "$SELF" != "$SRC" ]; then
    [ -x "$SRC/update.sh" ] || { echo "❌ No root copy yet - run ./install.sh first."; exit 1; }
    exec "$SRC/update.sh" "$@"
fi

# The dashboard user must pass through $STATE to reach pi-helper.sh (sudo rule): country
# blocking before v1.13.1 set it to 700, after which every helper call said "Helfer fehlt"
[ "$(stat -c %a "$STATE")" = 755 ] || chmod 755 "$STATE"

DIR="${HOSTCORE_DIR:-${PI_DASHBOARD_DIR:-$(cat "$STATE/dir" 2>/dev/null || true)}}"
[ -d "$DIR/.git" ] || { echo "❌ Dashboard folder unknown - run install.sh."; exit 1; }

# Renamed to HostCore (v1.16.0): the update to it re-runs install.sh, which swaps the units. If
# that run did not finish (old unit or sudo rules still there, new units missing), run it again -
# at most once an hour; the old timer, still loaded in systemd, keeps starting this script meanwhile.
if [ -e /etc/systemd/system/raspberry-dashboard.service ] || [ -e /etc/sudoers.d/pi-dashboard-restart ] \
   || [ ! -e /etc/systemd/system/hostcore.service ] || [ ! -e /etc/systemd/system/hostcore-update.timer ]; then
    stamp="$STATE/rename-tried"
    if [ ! -f "$stamp" ] || [ -z "$(find "$stamp" -mmin -60 2>/dev/null)" ]; then
        touch "$stamp"
        echo "⚙️  Units still under their old names - re-running install.sh..."
        HOSTCORE_DIR="$DIR" "$SRC/install.sh"
        exit 0
    fi
fi
OWNER="$(stat -c %U "$DIR")"
OWNER_HOME="$(getent passwd "$OWNER" | cut -d: -f6)"
SERVICE="hostcore"

# git/pip in the dashboard folder run as its owner so file ownership and SSH keys stay correct.
# setpriv instead of sudo: no PAM session, so the journal isn't flooded every minute.
as_owner() { setpriv --reuid="$(id -u "$OWNER")" --regid="$(id -g "$OWNER")" --init-groups env HOME="$OWNER_HOME" "$@"; }
git_() { as_owner git -C "$DIR" "$@"; }
src_git() { GIT_TERMINAL_PROMPT=0 git -C "$SRC" "$@"; }

# A new token from ./set-token.sh: copy it to root's credential file (read as the user)
NEW_CRED="$(as_owner cat "$DIR/.git/github-credentials" 2>/dev/null || true)"
if [ -n "$NEW_CRED" ] && [ "$NEW_CRED" != "$(cat "$CRED" 2>/dev/null || true)" ]; then
    ( umask 077; printf '%s\n' "$NEW_CRED" > "$CRED.tmp" )
    mv "$CRED.tmp" "$CRED"
    echo "🔑 Token updated"
fi

# Update channel (Einstellungen -> Auto-Update, file .update-channel in the dashboard folder):
#   main   - every commit of the branch (default for existing installs)
#   stable - only releases: the newest tag vX.Y.Z on the branch, never back to an older one
CHANNEL="$(as_owner cat "$DIR/.update-channel" 2>/dev/null | tr -d '[:space:]' || true)"
[ "$CHANNEL" = "stable" ] || CHANNEL="main"

# Release selection, signature check and key change: shared with install.sh and the tests
# shellcheck source=update-lib.sh
. "$SRC/update-lib.sh"

# Renamed or moved repository on GitHub: git keeps working through GitHub's redirect, but only
# until someone creates a repository under the old name. Once a day ask the API for the current
# name (it follows the rename) and switch both copies over before that can happen.
follow_rename() {
    local stamp="$STATE/repo-checked" url path auth json name new
    [ -f "$stamp" ] && [ -n "$(find "$stamp" -mmin -1440 2>/dev/null)" ] && return 0
    touch "$stamp"
    url="$(src_git remote get-url origin)"
    [[ "$url" =~ ^https://github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/?$ ]] || return 0
    path="${BASH_REMATCH[1]}/${BASH_REMATCH[2]%.git}"
    auth=()
    # Private repo: the stored token (https://user:TOKEN@github.com) authorises the API call
    if [ -s "$CRED" ]; then
        local token
        token="$(sed -n 's#^https://[^:]*:\([^@]*\)@github\.com.*#\1#p' "$CRED" | head -n1)"
        [ -n "$token" ] && auth=(-H "Authorization: Bearer $token")
    fi
    json="$(curl -fsSL --max-time 15 "${auth[@]}" -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$path" 2>/dev/null)" || return 0
    name="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("full_name", ""))' <<<"$json" 2>/dev/null)"
    [[ "$name" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 0
    [ "${name,,}" = "${path,,}" ] && return 0
    new="https://github.com/$name.git"
    echo "🔀 Repository moved: $path -> $name, updating the remote address"
    src_git remote set-url origin "$new"
    case "$(git_ remote get-url origin)" in
        git@github.com:*) git_ remote set-url origin "git@github.com:$name.git" ;;
        https://github.com/*) git_ remote set-url origin "$new" ;;
    esac
}
follow_rename || true

# A git killed mid-fetch (power cut, timeout, the dashboard's own fetch before v1.15.2) leaves a
# *.lock file behind, and every later fetch fails with "cannot lock ref ... File exists" - the
# updater stopped for good. No git in these copies runs anywhere near this long.
clear_stale_locks() {
    local lock
    while IFS= read -r lock; do
        rm -f "$lock" && echo "🔓 Removed stale git lock ${lock#"$1"/}"
    done < <(find "$1/.git" -path "$1/.git/objects" -prune -o -name '*.lock' -type f -mmin +30 -print 2>/dev/null)
}
clear_stale_locks "$SRC"
clear_stale_locks "$DIR"

# Fetch with a stall limit (a dead connection otherwise hangs the run, and with it the timer) and
# one retry. A fetch that still fails (DNS, Wi-Fi, GitHub hiccup) is not an error yet: the timer
# tries again in a minute. Only several failures in a row fail the run, so the dashboard tile,
# the self-test and doctor.sh report it.
FAILS="$STATE/fetch-failures"
fetch_() {  # $1 = git wrapper, $2 = branch
    "$1" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=60 fetch --quiet --tags --force origin "$2" && return 0
    sleep 10
    "$1" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=60 fetch --quiet --tags --force origin "$2"
}
fetch_failed() {
    local n
    n="$(cat "$FAILS" 2>/dev/null || true)"
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    n=$((n + 1))
    echo "$n" > "$FAILS"
    if [ "$n" -ge 5 ]; then
        echo "❌ git fetch failed $n times in a row" >&2
        exit 1
    fi
    echo "⚠️  git fetch failed ($n in a row) - trying again with the next run" >&2
    exit 0
}

# --- Root copy ---
SRC_BRANCH="$(src_git rev-parse --abbrev-ref HEAD)"
fetch_ src_git "$SRC_BRANCH" || fetch_failed
rotate_signers src_git      # a release signed with the old key may bring a new release key
SRC_OLD="$(src_git rev-parse HEAD)"
SRC_NEW="$(target src_git "$SRC_BRANCH" "$SRC_OLD")"

# --- Dashboard folder ---
BRANCH="$(git_ rev-parse --abbrev-ref HEAD)"
fetch_ git_ "$BRANCH" || fetch_failed
rm -f "$FAILS"
LOCAL="$(git_ rev-parse HEAD)"
REMOTE="$(target git_ "$BRANCH" "$LOCAL")"

[ "$LOCAL" = "$REMOTE" ] && [ "$SRC_OLD" = "$SRC_NEW" ] && exit 0

RESTART=0
if [ "$LOCAL" != "$REMOTE" ]; then
    echo "🔄 Update ${LOCAL:0:7} -> ${REMOTE:0:7} [$CHANNEL] ($(git_ log -1 --format=%s "$REMOTE"))"
    # Install new dependencies BEFORE switching code, so a failed pip leaves the
    # old version running and the update is retried on the next run.
    if git_ diff --name-only "$LOCAL" "$REMOTE" | grep -qx "requirements.txt"; then
        echo "📦 requirements.txt changed, installing dependencies..."
        REQ="$(mktemp)"
        trap 'rm -f "$REQ"' EXIT
        git_ show "$REMOTE:requirements.txt" > "$REQ"
        chmod 644 "$REQ"
        as_owner "$DIR/venv/bin/pip" install -q -r "$REQ"
    fi
    # The server is a deploy target: GitHub is the source of truth (also handles force-pushes)
    git_ reset --hard --quiet "$REMOTE"
    RESTART=1
fi

if [ "$SRC_OLD" != "$SRC_NEW" ]; then
    CHANGED="$(src_git diff --name-only "$SRC_OLD" "$SRC_NEW")"
    src_git reset --hard --quiet "$SRC_NEW"
    # Units, sudo rules (built from services_manager.py) or install.sh itself changed
    if grep -qE '\.(service|timer)$|^install\.sh$|^(backend/)?services_manager\.py$' <<<"$CHANGED"; then
        echo "⚙️  Setup changed, re-running install.sh..."
        HOSTCORE_DIR="$DIR" "$SRC/install.sh"
        RESTART=0  # install.sh restarts the dashboard
    fi
fi

[ "$RESTART" -eq 1 ] && systemctl restart "$SERVICE"
echo "✅ Now running ${REMOTE:0:7}"
