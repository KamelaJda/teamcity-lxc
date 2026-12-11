#!/usr/bin/env bash
# TeamCity build agent (runner) in an LXC container (community-scripts style)
# License: MIT | Source: https://www.jetbrains.com/help/teamcity/install-and-start-teamcity-agents.html
# Usage (Proxmox host, root); the installer asks for the server URL and agent name unless set:
#   TC_SERVER_URL=http://192.0.2.10:8111 bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/install/runner-ct/teamcity-agent.sh)"
# Optional: TC_AGENT_NAME=name, TC_AGENT_DOCKER=yes (for Docker builds prefer install/runner-vm).

export COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main}"
# The engine only detects a local checkout by ct/ + install/ dirs, so point it at the repo root ourselves.
if [[ -z "${COMMUNITY_SCRIPTS_ROOT:-}" && -f "${BASH_SOURCE[0]:-}" ]]; then
  _tc_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  if [[ -f "$_tc_root/install/runner-ct/teamcity-agent-install.sh" ]]; then export COMMUNITY_SCRIPTS_ROOT="$_tc_root"; fi
  unset _tc_root
fi
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# The engine comes from a local core checkout or from the network: not available to ShellCheck.
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")

APP="TeamCity-Agent"
var_tags="${var_tags:-ci;teamcity-agent}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-30}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Read by the engine (build_container): runs install/${var_install}.sh in the container. Set after
# variables(), which would derive it from APP.
# shellcheck disable=SC2034
var_install="runner-ct/teamcity-agent-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -x /opt/teamcity-agent/bin/agent.sh ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi
  if [[ -x /usr/local/sbin/teamcity-agent-update ]]; then
    /usr/local/sbin/teamcity-agent-update
  else
    $STD apt-get update
    $STD apt-get -y upgrade
  fi
  msg_ok "Updated successfully!"
  exit
}

# Exported variables reach the installer in the container (lxc-attach keeps the environment).
for _v in TC_SERVER_URL TC_AGENT_NAME TC_AGENT_DOCKER; do
  if [[ -n "${!_v:-}" ]]; then export "${_v?}"; fi
done
unset _v
# Time to allow the container's DHCP address in the firewall if it cannot reach the server.
export TC_SERVER_WAIT="${TC_SERVER_WAIT:-1800}"

# The installer keeps update/runner-ct/teamcity-agent-update.sh in the container as "update".
if command -v pct >/dev/null; then
  if [[ -n "${COMMUNITY_SCRIPTS_ROOT:-}" && -f "${COMMUNITY_SCRIPTS_ROOT}/update/runner-ct/teamcity-agent-update.sh" ]]; then
    TC_AGENT_UPDATE_SCRIPT="$(cat "${COMMUNITY_SCRIPTS_ROOT}/update/runner-ct/teamcity-agent-update.sh")"
  else
    TC_AGENT_UPDATE_SCRIPT="$(curl -fsSL "${COMMUNITY_SCRIPTS_URL}/update/runner-ct/teamcity-agent-update.sh")" || TC_AGENT_UPDATE_SCRIPT=""
  fi
  if [[ -z "$TC_AGENT_UPDATE_SCRIPT" ]]; then
    msg_error "update/runner-ct/teamcity-agent-update.sh not found (in ${COMMUNITY_SCRIPTS_ROOT:-local checkout} or ${COMMUNITY_SCRIPTS_URL})"
    exit 1
  fi
  export TC_AGENT_UPDATE_SCRIPT
fi

# Replaces the notes written by description(), whose links point to a script page that does not exist.
function teamcity_agent_notes() {
  local conf=/opt/teamcity-agent/conf/buildAgent.properties server name docker notes
  server="$(pct exec "$CTID" -- sed -n 's/^serverUrl=//p' "$conf" 2>/dev/null || true)"
  name="$(pct exec "$CTID" -- sed -n 's/^name=//p' "$conf" 2>/dev/null || true)"
  if pct exec "$CTID" -- sh -c 'command -v docker' >/dev/null 2>&1; then docker="yes"; else docker="no"; fi
  notes="$(
    cat <<'EOF'
# TeamCity Agent

**Name:** @NAME@ · **Server:** @SERVER@ · **Docker:** @DOCKER@ · **Scripts:** https://github.com/KamelaJda/teamcity-lxc

## After installation
In TeamCity: **Agents → Unauthorized → Authorize**, then optionally **Agent Pools**.
The agent connects to the server on its own (the server does not need access to the agent).

## Updating
- the agent updates itself when the server is updated
- system (packages, memory limit) from the Proxmox host:

```
bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/update/runner-ct/teamcity-agent-update.sh)" _ @CTID@
```

  or `update` in the container console

## Changing the server or name
Edit `serverUrl=` / `name=` in `/opt/teamcity-agent/conf/buildAgent.properties`, then `systemctl restart teamcity-agent`.
A new name means a new agent in TeamCity (remove the old one under Agents).

## Another agent
On the Proxmox host, as root:

```
# in a container:
TC_SERVER_URL=@SERVER@ bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/install/runner-ct/teamcity-agent.sh)"
# in a VM (with Docker):
TC_SERVER_URL=@SERVER@ bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/install/runner-vm/teamcity-agent-vm.sh)"
```

The script asks for the agent name (or set `TC_AGENT_NAME=name`). Agent names must be unique.

## Useful
- service: `systemctl status teamcity-agent`, restart: `systemctl restart teamcity-agent`
- logs: `/opt/teamcity-agent/logs/teamcity-agent.log`, `journalctl -u teamcity-agent`
- build work directory: `/opt/teamcity-agent/work` (cleaned by the agent; clean manually only with the agent stopped)
- Java: `java -version` (JDK 21), build user: `teamcity-agent`
- build memory: the agent service has `MemoryMax` = container RAM (in LXC Java sees the host RAM);
  run `update` after changing the container RAM
- Docker: `docker info`, `docker system prune` when running out of space
EOF
  )"
  notes="${notes//@NAME@/${name:-?}}"
  notes="${notes//@SERVER@/${server%/}}"
  notes="${notes//@DOCKER@/${docker}}"
  notes="${notes//@CTID@/${CTID}}"
  pct set "$CTID" -description "$notes" >/dev/null 2>&1 ||
    msg_warn "Could not write the container notes in Proxmox; the container itself is fine"
}

start
build_container
description
teamcity_agent_notes

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}Authorize the agent in TeamCity: Agents → Unauthorized.${CL}"
echo -e "${INFO}${YW}Agent log in the container: /opt/teamcity-agent/logs/teamcity-agent.log${CL}"
