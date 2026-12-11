#!/usr/bin/env bash
# Updates a TeamCity runner (build agent) in a VM: system packages (including Docker).
# The agent itself is updated by the TeamCity server.
# Proxmox host (copies itself into the VM via qemu-guest-agent as /usr/local/sbin/teamcity-agent-update
# and runs there; output is shown when it finishes):
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/update/runner-vm/teamcity-agent-update.sh)" _ <VMID>
# Inside the VM (root): teamcity-agent-update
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
  VMID="$1"
  command -v qm >/dev/null || die "A VM ID is only accepted on the Proxmox host."
  qm status "$VMID" 2>/dev/null | grep -q running || die "VM ${VMID} does not exist or is not running (for a container use update/runner-ct)."
  qm guest cmd "$VMID" ping >/dev/null 2>&1 || die "VM ${VMID} does not answer via qemu-guest-agent."
  # guest_exec [--pass-stdin 1] -- COMMAND… : prints the VM output, returns the command exit code.
  guest_exec() {
    qm guest exec "$VMID" --timeout 3600 "$@" | perl -MJSON::PP -0777 -ne '
      binmode STDOUT, ":encoding(UTF-8)"; binmode STDERR, ":encoding(UTF-8)";
      my $j = eval { decode_json($_) } or do { print STDERR "no response from the VM\n"; exit 255 };
      print $j->{"out-data"} // ""; print STDERR $j->{"err-data"} // "";
      exit($j->{exitcode} // 255);'
  }
  tmp="$(mktemp)"
  trap 'rm -f "$tmp"' EXIT
  self_content >"$tmp" || die "Cannot read the script source (run it from a file or via bash -c)."
  guest_exec --pass-stdin 1 -- /bin/sh -c "cat >'$SELF_PATH.new' && chmod 755 '$SELF_PATH.new' && mv '$SELF_PATH.new' '$SELF_PATH'" <"$tmp" ||
    die "Could not copy the script into VM ${VMID}."
  say "Updating the runner in VM ${VMID} (output when finished, usually 1–5 min)"
  guest_exec -- "$SELF_PATH"
  exit $?
fi
command -v pveversion >/dev/null && die "This is a Proxmox host: pass the runner VM ID, e.g. $0 123"

# Keep the latest copy in /usr/local/sbin for later updates.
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
# --with-new-pkgs: upgrades that need a new dependency (e.g. a new kernel) are installed too, not held back.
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

if [[ "$java_before" != "$java_after" ]]; then
  say "Java was updated – the agent picks it up after a restart."
  RESTART_NEEDED=1
fi
if [[ -f /var/run/reboot-required ]]; then
  say "The system requests a reboot (e.g. new kernel). Do it when no build is running: reboot"
elif ((RESTART_NEEDED)); then
  say "Restart the agent when no build is running: systemctl restart teamcity-agent"
fi
# The unit stays "active" after start (RemainAfterExit), so look for the agent's Java process.
if pgrep -u teamcity-agent -x java >/dev/null; then state=running; else state="not running"; fi
say "Agent: ${state}. The agent itself is updated by the TeamCity server."
