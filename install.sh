#!/usr/bin/env bash
# One-time setup on the server - Debian, Ubuntu or Raspberry Pi OS (safe to re-run):
# venv + dependencies, dashboard service, and GitHub auto-update timer.
# Usage (inside the cloned repo): ./install.sh                         normal dashboard
#                                  ./install.sh --agent                 agent for a main dashboard (no own UI)
#                                  ./install.sh --agent --from <ip>     agent that only accepts the main dashboard's address
#                                                                       (also a domain, e.g. dash.example.com behind DynDNS)
# Works on a Raspberry Pi as well as on Debian 12+ / Ubuntu 22.04+ machines and VMs (x86_64, arm64).
#
# Root never runs code from the dashboard folder: that folder belongs to the dashboard
# user, so anything root executes from there would let that user become root.
# Instead root keeps its own clone straight from GitHub in $SRC (root-owned). All
# root-run scripts (update.sh, apt-run.sh, this script) and unit files come from there.

set -euo pipefail

[ "$(id -u)" -eq 0 ] || exec sudo "$0" "$@"

STATE=/var/lib/hostcore
SRC="$STATE/src"
CRED="$STATE/github-credentials"

# Renamed to HostCore (v1.16.0): root's folder moves from /var/lib/pi-dashboard (root copy, trust
# anchor, token, country list, backup cache). A link stays behind, so old paths keep working -
# also for this script, when the updater of the old version started it from there.
OLD_STATE=/var/lib/pi-dashboard
if [ -d "$OLD_STATE" ] && [ ! -L "$OLD_STATE" ] && [ ! -e "$STATE" ]; then
    mv "$OLD_STATE" "$STATE"
    ln -s "$STATE" "$OLD_STATE"
    echo "📦 Moved $OLD_STATE -> $STATE"
fi
# -P: through that link, the root copy is still recognised as the root copy
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# The updater before v1.16.0 passes the folder as PI_DASHBOARD_DIR
HOSTCORE_DIR="${HOSTCORE_DIR:-${PI_DASHBOARD_DIR:-}}"

# Options: --agent, --from <ip|net|domain>
AGENT_FROM=""
ARGS=("$@")
for i in "${!ARGS[@]}"; do
    [ "${ARGS[$i]}" = "--from" ] && AGENT_FROM="${ARGS[$((i + 1))]:-}"
done

# apt on a fresh VM or cloud image: the package lists may be empty - fetch them once
APT_UPDATED=""
apt_install() {
    if [ -z "$APT_UPDATED" ]; then
        apt-get update -qq || echo "   ⚠️  apt-get update failed"
        APT_UPDATED=1
    fi
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@"
}

# --- Base requirements (fresh Debian/Ubuntu servers and VMs lack some of them) ------
case "$(uname -m)" in
    x86_64|aarch64) ;;
    *) echo "⚠️  $(uname -m) is not tested (supported: x86_64, aarch64 / 64-bit Raspberry Pi OS)." ;;
esac
command -v apt-get >/dev/null || { echo "❌ Needs a Debian-based system (Debian, Ubuntu, Raspberry Pi OS)."; exit 1; }
MISSING=()
command -v git >/dev/null || MISSING+=(git)
command -v python3 >/dev/null || MISSING+=(python3)
command -v curl >/dev/null || MISSING+=(curl)
[ -e /etc/ssl/certs/ca-certificates.crt ] || MISSING+=(ca-certificates)
command -v hostname >/dev/null || MISSING+=(hostname)
command -v ssh-keygen >/dev/null || MISSING+=(openssh-client)   # checks release signatures
if [ ${#MISSING[@]} -gt 0 ]; then
    echo "📦 Installing base packages: ${MISSING[*]}..."
    apt_install "${MISSING[@]}"
fi
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' \
    || { echo "❌ Python 3.10 or newer needed (found $(python3 -V 2>&1)) – Debian 12+ / Ubuntu 22.04+."; exit 1; }

# Dashboard folder (the user's clone): where this script was started from, or - when
# running from the root copy - what the last install recorded.
if [ "$SELF" = "$SRC" ]; then
    DIR="${HOSTCORE_DIR:-$(cat "$STATE/dir" 2>/dev/null || true)}"
else
    DIR="$SELF"
fi
[ -d "$DIR/.git" ] || { echo "❌ Dashboard folder not found ($DIR). Run install.sh from the cloned repo."; exit 1; }
OWNER="$(stat -c %U "$DIR")"
[ "$OWNER" != root ] || { echo "❌ $DIR belongs to root. Clone the repo as your normal user."; exit 1; }
OWNER_HOME="$(getent passwd "$OWNER" | cut -d: -f6)"
as_owner() { setpriv --reuid="$(id -u "$OWNER")" --regid="$(id -g "$OWNER")" --init-groups env HOME="$OWNER_HOME" "$@"; }

if ! as_owner env GIT_TERMINAL_PROMPT=0 git -C "$DIR" ls-remote origin >/dev/null 2>&1; then
    echo "🔑 Cannot read the GitHub repo (private?). A token is needed for auto-updates."
    if [ -t 0 ]; then as_owner "$DIR/set-token.sh"; else echo "   Run ./set-token.sh later."; fi
fi

# --- Root copy of the repo ---------------------------------------------------------
if [ "$SELF" != "$SRC" ]; then
    echo "🔒 Root copy of the repo from GitHub ($SRC)..."
    install -d -o root -g root -m 755 "$STATE"
    # The token is read as the user (never follows a link to a root-only file) and
    # stored root-only, outside the repo copy.
    ( umask 077; as_owner cat "$DIR/.git/github-credentials" 2>/dev/null > "$CRED.tmp" || : > "$CRED.tmp" )
    mv "$CRED.tmp" "$CRED"

    URL="$(as_owner git -C "$DIR" remote get-url origin)"
    case "$URL" in
        git@github.com:*) URL="https://github.com/${URL#git@github.com:}" ;;
    esac
    BRANCH="$(as_owner git -C "$DIR" rev-parse --abbrev-ref HEAD)"
    rgit() { GIT_TERMINAL_PROMPT=0 git -c credential.helper= -c credential.helper="store --file=$CRED" "$@"; }

    if [ ! -d "$SRC/.git" ]; then
        rm -rf "$SRC"
        rgit clone --quiet --branch "$BRANCH" "$URL" "$SRC" \
            || { echo "❌ Cannot clone $URL as root. Token set? (./set-token.sh)"; exit 1; }
    else
        git -C "$SRC" remote set-url origin "$URL"
        if rgit -C "$SRC" fetch --quiet origin "$BRANCH"; then
            git -C "$SRC" checkout --quiet -B "$BRANCH" "origin/$BRANCH"
        else
            echo "   ⚠️  GitHub not reachable, using the existing root copy"
        fi
    fi
    git -C "$SRC" config credential.helper "store --file=$CRED"
    chown -R root:root "$SRC"
    chmod -R go-w "$SRC"
    # A fresh install follows releases only; existing installs keep their channel
    if [ ! -f "$STATE/dir" ] && ! as_owner test -e "$DIR/.update-channel"; then
        as_owner sh -c 'echo stable > "$1/.update-channel"' sh "$DIR"
        echo "📦 Update channel: stable releases (Einstellungen → Auto-Update)"
    fi
    echo "$DIR" > "$STATE/dir"

    # Continue with the GitHub version of this script
    exec env HOSTCORE_DIR="$DIR" "$SRC/install.sh" "$@"
fi

# --- From here on: running from the root copy ---------------------------------------
src_git_install() { git -C "$SRC" "$@"; }
# Signed releases (update-lib.sh): store the release keys once as trust anchor (root-owned) -
# from then on update.sh installs only releases signed with them on the stable channel - and
# follow a key change brought by a release signed with the old key. A fork with unsigned
# releases gets no anchor; /var/lib/hostcore/allowed_signers.off turns it off.
if [ -f "$SRC/update-lib.sh" ]; then
    # shellcheck source=update-lib.sh
    . "$SRC/update-lib.sh"
    rotate_signers src_git_install || true
    [ -e "$SIGNERS.off" ] || create_anchor src_git_install
fi

echo "📦 Python venv & dependencies (user: $OWNER, dir: $DIR)..."
# Recreate a venv that is missing or broken (e.g. copied over from a Mac)
if ! as_owner "$DIR/venv/bin/python" -m pip --version >/dev/null 2>&1; then
    echo "🔧 venv missing or broken, recreating..."
    as_owner rm -rf "$DIR/venv"
    python3 -c 'import ensurepip' 2>/dev/null || apt_install python3-venv
    as_owner python3 -m venv "$DIR/venv"
fi
as_owner "$DIR/venv/bin/pip" install -q -r "$DIR/requirements.txt"
as_owner chmod +x "$DIR/start.sh" "$DIR/set-token.sh" "$DIR/set-password.sh" "$DIR/agent.sh" "$DIR/doctor.sh"

# Agent mode: agent.json in the dashboard folder (kept across updates)
AGENT_TOKEN=""
case " $* " in
    *" --agent "*) AGENT_TOKEN="$(as_owner "$DIR/venv/bin/python" "$DIR/backend/agent.py" enable)" ;;
esac
[ -z "$AGENT_TOKEN" ] && [ -f "$DIR/agent.json" ] && AGENT_TOKEN="$(as_owner "$DIR/venv/bin/python" "$DIR/backend/agent.py" token || true)"
if [ -n "$AGENT_TOKEN" ] && [ -n "$AGENT_FROM" ]; then
    as_owner "$DIR/venv/bin/python" "$DIR/backend/agent.py" allow "$AGENT_FROM" >/dev/null \
        || { echo "❌ --from: keine gültige IP-Adresse, Netz oder Domain ($AGENT_FROM)."; exit 1; }
fi
# Agent behind an active ufw: open the dashboard port (only for the main dashboard with --from)
if [ -n "$AGENT_TOKEN" ] && command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
    if [ -n "$AGENT_FROM" ] && [[ "$AGENT_FROM" =~ ^[0-9a-fA-F:.]+(/[0-9]+)?$ ]]; then
        ufw allow from "$AGENT_FROM" to any port 8000 proto tcp comment "HostCore agent" >/dev/null
    else
        # A domain (changing address): ufw only knows addresses - the agent itself checks the name
        [ -n "$AGENT_FROM" ] && echo "   (--from ist eine Domain: die Firewall lässt Port 8000 offen, der Agent prüft die Adresse selbst)"
        ufw allow 8000/tcp comment "HostCore agent" >/dev/null
    fi
    echo "🧱 ufw: port 8000 open for ${AGENT_FROM:-every address}"
fi

echo "⚙️  Installing systemd units..."
# Renamed to HostCore (v1.16.0): take the old units out. Nothing is stopped here - the old update
# service may be what runs this script, and the old dashboard is stopped by starting hostcore.service
# below (Conflicts=), so the port changes hands in one step. Country blocking stays as it was.
GEO_WAS_ON=""
systemctl is-enabled --quiet pi-dashboard-geoblock.service 2>/dev/null && GEO_WAS_ON=1
for old in raspberry-dashboard.service pi-dashboard-update.timer pi-dashboard-update.service pi-dashboard-apt@.service pi-dashboard-geoblock.service; do
    [ -e "/etc/systemd/system/$old" ] || continue
    systemctl disable --quiet "$old" 2>/dev/null || true
    rm -f "/etc/systemd/system/$old"
    echo "   old unit $old removed"
done
# A timer stopped does not touch a run of its service that is in progress
systemctl stop pi-dashboard-update.timer 2>/dev/null || true
for unit in hostcore.service hostcore-update.service hostcore-update.timer hostcore-apt@.service hostcore-geoblock.service; do
    sed -e "s|__USER__|$OWNER|g" -e "s|__DIR__|$DIR|g" -e "s|__SRC__|$SRC|g" "$SRC/$unit" > "/etc/systemd/system/$unit"
done

# Country blocking in the firewall uses ipset (small, only with ufw)
if command -v ufw >/dev/null && ! command -v ipset >/dev/null; then
    echo "🌍 Installing ipset for country blocking..."
    apt_install ipset || echo "   ⚠️  ipset install failed, country blocking stays unavailable"
fi

# Persistent web terminal: the shell lives in tmux, so a dropped connection does not end it
if ! command -v tmux >/dev/null; then
    echo "🖥️  Installing tmux for persistent terminal sessions..."
    apt_install tmux || echo "   ⚠️  tmux install failed, terminal sessions end with the connection"
fi

# Tasks and terminal sessions run as systemd user units of the dashboard user, so they keep
# running when the dashboard restarts - that needs the user's own systemd manager (lingering)
if command -v loginctl >/dev/null && [ "$(loginctl show-user "$OWNER" -p Linger --value 2>/dev/null)" != "yes" ]; then
    echo "⏳ Enabling lingering for $OWNER (background tasks survive dashboard restarts)..."
    loginctl enable-linger "$OWNER" || echo "   ⚠️  enable-linger failed, tasks end when the dashboard restarts"
fi

# NVMe health: smartctl needs root, so allow exactly one read-only command
if [ -e /dev/nvme0 ] && ! command -v smartctl >/dev/null; then
    echo "💽 Installing smartmontools for NVMe health..."
    apt_install smartmontools || echo "   ⚠️  smartmontools install failed, NVMe health stays limited"
fi

# Narrow sudo rules: restart the dashboard (Update button / webhook), run apt via its
# systemd unit (System-Updates panel), read NVMe SMART data
SYSTEMCTL="$(command -v systemctl)"
SUDOERS=/etc/sudoers.d/hostcore
{
    echo "$OWNER ALL=(root) NOPASSWD: $SYSTEMCTL restart hostcore"
    echo "$OWNER ALL=(root) NOPASSWD: $SYSTEMCTL start --no-block hostcore-apt@update.service"
    echo "$OWNER ALL=(root) NOPASSWD: $SYSTEMCTL start --no-block hostcore-apt@upgrade.service"
    # Service tiles: start/stop/restart exactly the units the dashboard tracks, plus "run update now"
    echo "$OWNER ALL=(root) NOPASSWD: $SYSTEMCTL start --no-block hostcore-update.service"
    # Storage cleanup: exactly these two commands
    echo "$OWNER ALL=(root) NOPASSWD: $(command -v journalctl) --vacuum-time=14d"
    echo "$OWNER ALL=(root) NOPASSWD: $(command -v apt-get) clean"
    # CPU mode: write the governor file of each cpufreq policy (exact paths, no wildcards)
    for policy in /sys/devices/system/cpu/cpufreq/policy*/scaling_governor; do
        [ -e "$policy" ] && echo "$OWNER ALL=(root) NOPASSWD: $(command -v tee) $policy"
    done
    # Unit list from the root copy; names are checked so nothing else can end up in the rule
    for unit in $(as_owner env PYTHONDONTWRITEBYTECODE=1 "$DIR/venv/bin/python" -c "import sys; sys.path.insert(0, '$SRC/backend'); import services_manager as s; print(' '.join(s.controllable_units()))"); do
        [[ "$unit" =~ ^[A-Za-z0-9@._-]+$ ]] || continue
        for action in start stop restart; do
            echo "$OWNER ALL=(root) NOPASSWD: $SYSTEMCTL $action --no-block $unit"
        done
    done
    # Firewall + fail2ban panels: one helper from the root copy that checks every argument
    echo "$OWNER ALL=(root) NOPASSWD: $SRC/pi-helper.sh *"
    if [ -e /dev/nvme0 ] && command -v smartctl >/dev/null; then
        echo "$OWNER ALL=(root) NOPASSWD: $(command -v smartctl) -j -a /dev/nvme0"
    fi
} > "$SUDOERS.tmp"
visudo -cqf "$SUDOERS.tmp" && mv "$SUDOERS.tmp" "$SUDOERS" && chmod 440 "$SUDOERS"
# Rules file before v1.16.0 (only once the new one is in place)
[ -s "$SUDOERS" ] && rm -f /etc/sudoers.d/pi-dashboard-restart

systemctl daemon-reload
systemctl enable --now hostcore-update.timer
[ -n "$GEO_WAS_ON" ] && systemctl enable --quiet hostcore-geoblock.service
systemctl enable hostcore
# Also stops a dashboard still running under its old name (raspberry-dashboard, Conflicts=)
systemctl restart hostcore

# Login: ask for a password on first install (interactive runs only) - an agent has no login
if [ -z "$AGENT_TOKEN" ] && [ ! -f "$DIR/auth.json" ]; then
    if [ -t 0 ]; then
        echo "🔐 Dashboard-Login einrichten:"
        as_owner "$DIR/set-password.sh" set-password || echo "   ⚠️  Später nachholen: ./set-password.sh"
    else
        echo "🔐 Noch kein Login gesetzt – das Dashboard bleibt gesperrt, bis du ./set-password.sh ausführst."
    fi
fi

IP="$(hostname -I | awk '{print $1}')"
echo ""
if [ -n "$AGENT_TOKEN" ]; then
    echo "✅ Done! HostCore-Agent läuft. Im Haupt-Dashboard unter Einstellungen → Remote-Server eintragen:"
    echo "   Adresse: http://${IP}:8000"
    echo "   Token:   $AGENT_TOKEN      (später wieder anzeigen: ./agent.sh token)"
    echo "   Erlaubt: $(as_owner "$DIR/venv/bin/python" "$DIR/backend/agent.py" allowed)   (ändern: ./agent.sh allow <IP des Haupt-Dashboards>)"
else
echo "✅ Done! Dashboard: http://${IP}:8000"
fi
echo "🔄 Auto-update: checks GitHub every minute -> journalctl -u hostcore-update -f"
