#!/usr/bin/env bash
# Updates a TeamCity runner (build agent) in an LXC container: system packages and the service memory limit.
# The agent itself is updated by the TeamCity server.
# Proxmox host (copies itself into the container as /usr/local/sbin/teamcity-agent-update and runs there):
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/update/runner-ct/teamcity-agent-update.sh)" _ <CTID>
# Inside the container: update | teamcity-agent-update
set -Eeuo pipefail
AGENT_HOME=/opt/teamcity-agent
SELF_PATH=/usr/local/sbin/teamcity-agent-update
say() { echo "  $*"; }
die() { echo "  ✖ $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "Run as root."

# Script source: the file, or the "bash -c" string. BASH_SOURCE is read here, not in the function:
# under "bash -c" a function sees "environment" there, which may be a file in the current directory.
SELF_FILE="${BASH_SOURCE[0]:-}"
self_content() {
  if [[ -n "$SELF_FILE" && -f "$SELF_FILE" ]]; then cat "$SELF_FILE"
  elif [[ -n "${BASH_EXECUTION_STRING:-}" ]]; then printf '%s\n' "$BASH_EXECUTION_STRING"
  else return 1; fi
}

if [[ "${1:-}" =~ ^[0-9]+$ ]]; then
  CTID="$1"
  command -v pct >/dev/null || die "A container ID is only accepted on the Proxmox host."
  pct status "$CTID" 2>/dev/null | grep -q running || die "Container ${CTID} does not exist or is not running (for a VM use update/runner-vm)."
  pct exec "$CTID" -- test -x "$AGENT_HOME/bin/agent.sh" || die "Container ${CTID} has no TeamCity agent in ${AGENT_HOME}."
  tmp="$(mktemp)"
  trap 'rm -f "$tmp"' EXIT
  self_content >"$tmp" || die "Cannot read the script source (run it from a file or via bash -c)."
  pct push "$CTID" "$tmp" "$SELF_PATH" --perms 0755
  say "Updating the runner in container ${CTID}"
  # Not exec: the EXIT trap removes the temporary file.
  rc=0
  pct exec "$CTID" -- "$SELF_PATH" || rc=$?
  exit "$rc"
fi
command -v pveversion >/dev/null && die "This is a Proxmox host: pass the runner container ID, e.g. $0 111"

# Keep the latest copy in /usr/local/sbin so that "update" uses it.
if [[ "$(realpath "${SELF_FILE:-/nonexistent}" 2>/dev/null || true)" != "$SELF_PATH" ]]; then
  if content="$(self_content)"; then
    printf '%s\n' "$content" >"$SELF_PATH.new" && chmod 755 "$SELF_PATH.new" && mv "$SELF_PATH.new" "$SELF_PATH"
  fi
fi

[[ -x "$AGENT_HOME/bin/agent.sh" ]] || die "No TeamCity agent in ${AGENT_HOME}."
export DEBIAN_FRONTEND=noninteractive
java_before="$(dpkg-query -W -f='${Version}' openjdk-21-jdk-headless temurin-21-jdk 2>/dev/null || true)"
LOG=/var/log/teamcity-agent-update.log
say "… Updating system packages (details: ${LOG})"
# --with-new-pkgs: upgrades that need a new dependency are installed too, not held back (nothing is removed).
if ! { apt-get update && apt-get -y -o Dpkg::Options::=--force-confold --with-new-pkgs upgrade; } >"$LOG" 2>&1; then
  tail -n 20 "$LOG" >&2
  die "Package update failed (full log: ${LOG})."
fi
java_after="$(dpkg-query -W -f='${Version}' openjdk-21-jdk-headless temurin-21-jdk 2>/dev/null || true)"
say "✔ Packages up to date (upgraded: $(grep -c '^Setting up' "$LOG" || true))"

# Older installations used Type=forking, under which systemd stops the agent during its self-upgrade.
RESTART_NEEDED=0
UNIT=/etc/systemd/system/teamcity-agent.service
if grep -qx 'Type=forking' "$UNIT" 2>/dev/null; then
  sed -i -E \
    -e 's/^Type=forking$/Type=oneshot\nRemainAfterExit=yes\nSuccessExitStatus=0 143/' \
    -e '/^(PIDFile|Restart|RestartSec)=/d' \
    -e 's|^ExecStop=([^-])|ExecStop=-\1|' \
    "$UNIT"
  systemctl daemon-reload
  say "✔ Agent service switched to the unit recommended by JetBrains (survives agent upgrades)"
  RESTART_NEEDED=1
fi

# Service memory limit = container RAM (it may have changed since installation).
if [[ -x /usr/local/sbin/teamcity-agent-memlimit ]]; then /usr/local/sbin/teamcity-agent-memlimit; fi

if [[ "$java_before" != "$java_after" ]]; then
  say "Java was updated – the agent picks it up after a restart."
  RESTART_NEEDED=1
fi
if ((RESTART_NEEDED)); then
  say "Restart the agent when no build is running: systemctl restart teamcity-agent"
fi
# The unit stays "active" after start (RemainAfterExit), so look for the agent's Java process.
if pgrep -u teamcity-agent -x java >/dev/null; then state=running; else state="not running"; fi
say "Agent: ${state}. The agent itself is updated by the TeamCity server."
