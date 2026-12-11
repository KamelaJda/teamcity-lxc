#!/usr/bin/env bash
# TeamCity build agent connected to an existing TeamCity server.
# Runs from install/runner-ct/teamcity-agent.sh (community-scripts engine), on first boot of a VM from
# install/runner-vm/teamcity-agent-vm.sh, or standalone as root on Debian 12/13 or Ubuntu 24.04.
# The agent is downloaded from the server (/update/buildAgentFull.zip) and then updates itself.
# Env: TC_SERVER_URL (asked if empty), TC_AGENT_NAME (asked if empty, default: hostname),
#      TC_AGENT_DOCKER (yes|no, default no; in LXC requires nesting=1 and keyctl=1),
#      TC_SERVER_WAIT (seconds to wait for the server to become reachable, default 0)

if [[ -n "${FUNCTIONS_FILE_PATH:-}" ]]; then
  # Engine functions passed in by the host (lxc/install.func).
  # shellcheck source=/dev/null
  source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
  color
  verb_ip6
  catch_errors
  setting_up_container
  network_check
  update_os
  CS_MODE=1
else
  set -Eeuo pipefail
  CS_MODE=0
  LOG=/var/log/teamcity-agent-install.log
  : >"$LOG"
  silent() { "$@" >>"$LOG" 2>&1 || { echo "Error: $* (details: $LOG)" >&2; tail -n 20 "$LOG" >&2; return 1; }; }
  STD="silent"
  # Progress lines also go to a file, so the VM script can show them on the host.
  PROGRESS=/var/log/teamcity-agent-progress.log
  : >"$PROGRESS"
  msg_info() { echo -e "  … $*"; echo "… $*" >>"$PROGRESS"; }
  msg_ok() { echo -e "  ✔ $*"; echo "✔ $*" >>"$PROGRESS"; }
  msg_error() { echo -e "  ✖ $*" >&2; echo "✖ $*" >>"$PROGRESS"; }
  trap 'msg_error "Failed at line ${LINENO}: ${BASH_COMMAND}"' ERR
  [[ $EUID -eq 0 ]] || { msg_error "Run as root."; exit 1; }
  command -v apt-get >/dev/null || { msg_error "Only Debian and Ubuntu are supported."; exit 1; }
  export DEBIAN_FRONTEND=noninteractive
  msg_info "Updating package lists"
  $STD apt-get update
  msg_ok "Package lists updated"
fi

AGENT_HOME=/opt/teamcity-agent
AGENT_CONF="$AGENT_HOME/conf/buildAgent.properties"
TC_AGENT_DOCKER="${TC_AGENT_DOCKER:-no}"
[[ "$TC_AGENT_DOCKER" =~ ^(yes|no)$ ]] || { msg_error "TC_AGENT_DOCKER must be yes or no"; exit 1; }
[[ "${TC_SERVER_WAIT:-0}" =~ ^[0-9]+$ ]] || { msg_error "TC_SERVER_WAIT must be a number of seconds"; exit 1; }

# Server URL and agent name: env, existing config (re-run) or prompt.
if [[ -z "${TC_SERVER_URL:-}" && -f "$AGENT_CONF" ]]; then
  TC_SERVER_URL="$(sed -n 's/^serverUrl=//p' "$AGENT_CONF")"
fi
if [[ -z "${TC_SERVER_URL:-}" ]]; then
  TC_SERVER_URL=""
  if { : </dev/tty; } 2>/dev/null; then
    read -r -p "  TeamCity server URL (e.g. http://192.0.2.10:8111): " TC_SERVER_URL </dev/tty || TC_SERVER_URL=""
  fi
fi
TC_SERVER_URL="${TC_SERVER_URL%/}"
[[ "$TC_SERVER_URL" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]] ||
  { msg_error "Invalid server URL: '${TC_SERVER_URL}' (expected http(s)://host[:port])"; exit 1; }
if [[ -z "${TC_AGENT_NAME:-}" && -f "$AGENT_CONF" ]]; then
  TC_AGENT_NAME="$(sed -n 's/^name=//p' "$AGENT_CONF")"
  [[ "$TC_AGENT_NAME" == "Default Agent" ]] && TC_AGENT_NAME=""
fi
if [[ -z "${TC_AGENT_NAME:-}" ]]; then
  TC_AGENT_NAME=""
  if { : </dev/tty; } 2>/dev/null; then
    read -r -p "  Agent name in TeamCity [$(hostname)]: " TC_AGENT_NAME </dev/tty || TC_AGENT_NAME=""
  fi
fi
TC_AGENT_NAME="${TC_AGENT_NAME:-$(hostname)}"
[[ "$TC_AGENT_NAME" =~ ^[A-Za-z0-9._-]{1,128}$ ]] || { msg_error "Invalid agent name: '${TC_AGENT_NAME}'"; exit 1; }

# Checks that this machine reaches the server. Without a connection it waits up to TC_SERVER_WAIT seconds
# (time to allow this DHCP address in the firewall), then fails instead of hanging on a dropped connection.
check_server() {
  local code dev mac start=$SECONDS announced=0
  while :; do
    code="$(curl -s -o /dev/null -r 0-0 -w '%{http_code}' --connect-timeout 10 --max-time 30 \
      "${TC_SERVER_URL}/update/buildAgent.zip" 2>/dev/null || true)"
    case "$code" in
      200 | 206) return 0 ;;
      000 | "")
        if ((SECONDS - start < ${TC_SERVER_WAIT:-0})); then
          if ((announced == 0)); then
            dev="$(ip route show default 2>/dev/null | awk '{print $5; exit}')"
            mac="$(cat "/sys/class/net/${dev:-eth0}/address" 2>/dev/null || echo '?')"
            msg_info "Waiting up to $((${TC_SERVER_WAIT:-0} / 60)) min for ${TC_SERVER_URL} – allow this machine (IP $(hostname -I | awk '{print $1}'), MAC ${mac}) in the firewall"
            announced=1
          fi
          sleep 15
          continue
        fi
        msg_error "Cannot connect to ${TC_SERVER_URL} from this machine (firewall, VLAN or routing?)"
        ;;
      *) msg_error "Server ${TC_SERVER_URL} answered HTTP ${code} instead of the agent (is the license accepted?)" ;;
    esac
    exit 1
  done
}
SERVER_CHECKED=0
if command -v curl >/dev/null; then
  msg_info "Checking connection to ${TC_SERVER_URL}"
  check_server
  msg_ok "Server ${TC_SERVER_URL} is reachable"
  SERVER_CHECKED=1
fi

msg_info "Installing dependencies"
$STD apt-get install -y curl ca-certificates gnupg git unzip
msg_ok "Installed dependencies"
if ((SERVER_CHECKED == 0)); then check_server; fi

msg_info "Installing Java 21"
if apt-cache show openjdk-21-jdk-headless >/dev/null 2>&1; then
  $STD apt-get install -y openjdk-21-jdk-headless
else
  # Debian 12 has no OpenJDK 21: use Eclipse Temurin (Adoptium)
  # shellcheck source=/dev/null
  . /etc/os-release
  curl -fsSL https://packages.adoptium.net/artifactory/api/gpg/key/public |
    gpg --dearmor --yes -o /usr/share/keyrings/adoptium.gpg
  echo "deb [signed-by=/usr/share/keyrings/adoptium.gpg] https://packages.adoptium.net/artifactory/deb ${VERSION_CODENAME} main" \
    >/etc/apt/sources.list.d/adoptium.list
  $STD apt-get update
  $STD apt-get install -y temurin-21-jdk
fi
JAVA_HOME="$(dirname "$(dirname "$(readlink -f "$(command -v java)")")")"
java -version 2>&1 | grep 'version "21' >/dev/null || { msg_error "Java 21 is not the default Java ($JAVA_HOME)"; exit 1; }
msg_ok "Installed Java 21: $JAVA_HOME"

id teamcity-agent >/dev/null 2>&1 ||
  useradd --system --create-home --home-dir /var/lib/teamcity-agent --shell /bin/bash --user-group teamcity-agent

if [[ "$TC_AGENT_DOCKER" == yes ]]; then
  msg_info "Installing Docker"
  $STD apt-get install -y docker.io
  if apt-cache show docker-buildx >/dev/null 2>&1; then $STD apt-get install -y docker-buildx; fi
  systemctl enable -q --now docker
  usermod -aG docker teamcity-agent
  docker info >/dev/null 2>&1 || { msg_error "Docker is not working (in LXC enable nesting=1 and keyctl=1)"; exit 1; }
  msg_ok "Docker ready, agent is in the docker group"
fi

if [[ -x "$AGENT_HOME/bin/agent.sh" ]]; then
  msg_ok "Agent already in ${AGENT_HOME} (it updates itself from the server)"
else
  msg_info "Downloading the agent from ${TC_SERVER_URL}"
  rm -rf /opt/.teamcity-agent-dl.*
  TMP="$(mktemp -d /opt/.teamcity-agent-dl.XXXXXX)"
  # buildAgentFull.zip already contains the server plugins; buildAgent.zip is the fallback.
  if ! curl -fsL --retry 3 --connect-timeout 15 -o "$TMP/agent.zip" "${TC_SERVER_URL}/update/buildAgentFull.zip" &&
    ! curl -fsL --retry 3 --connect-timeout 15 -o "$TMP/agent.zip" "${TC_SERVER_URL}/update/buildAgent.zip"; then
    rm -rf "$TMP"
    msg_error "The server did not provide the agent at ${TC_SERVER_URL}/update/ (is it running with the license accepted?)"
    exit 1
  fi
  unzip -tq "$TMP/agent.zip" >/dev/null || { rm -rf "$TMP"; msg_error "The downloaded file is not a valid zip archive"; exit 1; }
  mkdir "$TMP/agent"
  unzip -q "$TMP/agent.zip" -d "$TMP/agent"
  [[ -f "$TMP/agent/bin/agent.sh" ]] || { rm -rf "$TMP"; msg_error "The archive contains no bin/agent.sh"; exit 1; }
  mv "$TMP/agent" "$AGENT_HOME"
  rm -rf "$TMP"
  msg_ok "Extracted the agent to ${AGENT_HOME}"
fi
chmod 755 "$AGENT_HOME"/bin/*.sh
find "$AGENT_HOME/launcher/bin" -type f -exec chmod 755 {} + 2>/dev/null || true

msg_info "Configuring the agent"
[[ -f "$AGENT_CONF" ]] || cp "$AGENT_HOME/conf/buildAgent.dist.properties" "$AGENT_CONF"
sed -i -E \
  -e "s|^serverUrl=.*|serverUrl=${TC_SERVER_URL}/|" \
  -e "s|^name=.*|name=${TC_AGENT_NAME}|" \
  "$AGENT_CONF"
grep -qxF "serverUrl=${TC_SERVER_URL}/" "$AGENT_CONF" || { msg_error "Could not set serverUrl"; exit 1; }
chown -R teamcity-agent:teamcity-agent "$AGENT_HOME"
chmod 750 "$AGENT_HOME"
# Unit as recommended by JetBrains: during a self-upgrade the agent process exits and a new one starts,
# so systemd must not treat the exit as the end of the service (Type=forking would stop it).
# update/runner-*/teamcity-agent-update.sh migrates older units to this one.
cat >/etc/systemd/system/teamcity-agent.service <<EOF
[Unit]
Description=TeamCity Build Agent
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
SuccessExitStatus=0 143
User=teamcity-agent
Group=teamcity-agent
Environment=JAVA_HOME=${JAVA_HOME}
ExecStart=${AGENT_HOME}/bin/agent.sh start
ExecStop=-${AGENT_HOME}/bin/agent.sh stop force
TimeoutStopSec=90

[Install]
WantedBy=multi-user.target
EOF
# In LXC Java sizes its default heap from the host RAM (sysinfo) because the container limit is outside
# its cgroup. A limit on the agent service is inherited by every build, so the heap follows container RAM.
cat >/usr/local/sbin/teamcity-agent-memlimit <<'MEMLIMIT'
#!/usr/bin/env bash
# Sets MemoryMax of teamcity-agent to the LXC container RAM (no-op outside LXC). Re-run after resizing RAM.
set -euo pipefail
[[ "$(systemd-detect-virt -c 2>/dev/null || true)" == lxc ]] || exit 0
mem_mb=$(($(awk '/^MemTotal:/ {print $2}' /proc/meminfo) / 1024))
limit_mb=$((mem_mb > 1024 ? mem_mb - 256 : mem_mb))
dir=/etc/systemd/system/teamcity-agent.service.d
conf="[Service]
# Container RAM (${mem_mb} MB) minus 256 MB, so Java in builds does not size its heap from the host RAM.
MemoryMax=${limit_mb}M"
if [[ "$(cat "$dir/10-memory.conf" 2>/dev/null || true)" != "$conf" ]]; then
  mkdir -p "$dir"
  printf '%s\n' "$conf" >"$dir/10-memory.conf"
  systemctl daemon-reload
  systemctl set-property --runtime teamcity-agent "MemoryMax=${limit_mb}M" 2>/dev/null || true
  echo "Agent memory limit: ${limit_mb} MB (container RAM: ${mem_mb} MB)"
fi
MEMLIMIT
chmod 755 /usr/local/sbin/teamcity-agent-memlimit

systemctl daemon-reload
/usr/local/sbin/teamcity-agent-memlimit >/dev/null
systemctl enable -q teamcity-agent
systemctl restart teamcity-agent
msg_ok "Started agent ${TC_AGENT_NAME}, server ${TC_SERVER_URL}"

# Update script ("update"): passed in TC_AGENT_UPDATE_SCRIPT, already in place (VM image),
# taken from a local checkout or fetched from the repository. Optional: the agent works without it.
AGENT_UPDATER=/usr/local/sbin/teamcity-agent-update
VARIANT=runner-vm
[[ "$(systemd-detect-virt -c 2>/dev/null || true)" == lxc ]] && VARIANT=runner-ct
REPO_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main}"
UPDATER_LOCAL=""
[[ -f "${BASH_SOURCE[0]:-}" ]] && UPDATER_LOCAL="$(dirname "${BASH_SOURCE[0]}")/../../update/${VARIANT}/teamcity-agent-update.sh"
if [[ -n "${TC_AGENT_UPDATE_SCRIPT:-}" ]]; then
  printf '%s\n' "$TC_AGENT_UPDATE_SCRIPT" >"$AGENT_UPDATER"
elif [[ -x "$AGENT_UPDATER" ]]; then
  :
elif [[ -n "$UPDATER_LOCAL" && -f "$UPDATER_LOCAL" ]]; then
  cp "$UPDATER_LOCAL" "$AGENT_UPDATER"
elif ! curl -fsSL --retry 3 -o "$AGENT_UPDATER" "${REPO_URL}/update/${VARIANT}/teamcity-agent-update.sh" 2>/dev/null; then
  rm -f "$AGENT_UPDATER"
fi
if [[ -f "$AGENT_UPDATER" ]]; then
  chmod 755 "$AGENT_UPDATER"
else
  msg_error "No update script (update/${VARIANT}); the agent works, update it from the host with the repository script"
fi

if [[ "$CS_MODE" == 1 ]]; then
  motd_ssh
  customize
  cleanup_lxc
  # customize writes an /usr/bin/update that would fetch a script from the community-scripts repository.
  printf '#!/usr/bin/env bash\nexec /usr/local/sbin/teamcity-agent-update "$@"\n' >/usr/bin/update
  chmod 755 /usr/bin/update
else
  echo
  msg_ok "Done. In TeamCity: Agents → Unauthorized → authorize ${TC_AGENT_NAME}"
  echo "    Agent log: ${AGENT_HOME}/logs/teamcity-agent.log"
  if [[ -x "$AGENT_UPDATER" ]]; then echo "    System update: teamcity-agent-update"; fi
fi
