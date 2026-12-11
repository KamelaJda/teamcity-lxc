#!/usr/bin/env bash
# TeamCity Server + PostgreSQL in an LXC container (community-scripts style)
# License: MIT | Source: https://www.jetbrains.com/teamcity/
# Usage (Proxmox host, root):
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/install/teamcity/teamcity.sh)"

export COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main}"
# The engine only detects a local checkout by ct/ + install/ dirs, so point it at the repo root ourselves.
if [[ -z "${COMMUNITY_SCRIPTS_ROOT:-}" && -f "${BASH_SOURCE[0]:-}" ]]; then
  _tc_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  if [[ -f "$_tc_root/install/teamcity/teamcity-install.sh" ]]; then export COMMUNITY_SCRIPTS_ROOT="$_tc_root"; fi
  unset _tc_root
fi
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# The engine comes from a local core checkout or from the network: not available to ShellCheck.
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")

APP="TeamCity"
var_tags="${var_tags:-ci;devops}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-40}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Read by the engine (build_container): runs install/${var_install}.sh in the container. Set after
# variables(), which would derive it from APP.
# shellcheck disable=SC2034
var_install="teamcity/teamcity-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources
  if [[ ! -x /usr/local/sbin/teamcity-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi
  /usr/local/sbin/teamcity-update
  exit
}

for _v in TC_VERSION TC_PORT TC_AGENT TC_MEM; do
  if [[ -n "${!_v:-}" ]]; then export "${_v?}"; fi
done
unset _v

# The installer uses update/teamcity/teamcity-update.sh for the download and keeps it as "update".
if command -v pct >/dev/null; then
  if [[ -n "${COMMUNITY_SCRIPTS_ROOT:-}" && -f "${COMMUNITY_SCRIPTS_ROOT}/update/teamcity/teamcity-update.sh" ]]; then
    TC_UPDATE_SCRIPT="$(cat "${COMMUNITY_SCRIPTS_ROOT}/update/teamcity/teamcity-update.sh")"
  else
    TC_UPDATE_SCRIPT="$(curl -fsSL "${COMMUNITY_SCRIPTS_URL}/update/teamcity/teamcity-update.sh")" || TC_UPDATE_SCRIPT=""
  fi
  if [[ -z "$TC_UPDATE_SCRIPT" ]]; then
    msg_error "update/teamcity/teamcity-update.sh not found (in ${COMMUNITY_SCRIPTS_ROOT:-local checkout} or ${COMMUNITY_SCRIPTS_URL})"
    exit 1
  fi
  export TC_UPDATE_SCRIPT
fi

# Replaces the notes written by description(), whose links point to a script page that does not exist.
function teamcity_notes() {
  local port version notes
  port="$(pct exec "$CTID" -- grep -oP '<Connector port="\K[0-9]+' /opt/teamcity/conf/server.xml 2>/dev/null | head -n 1 || true)"
  port="${port:-${TC_PORT:-8111}}"
  version="$(pct exec "$CTID" -- cat /root/.teamcity_version 2>/dev/null || true)"
  version="${version:-?}"
  notes="$(
    cat <<'EOF'
# TeamCity

**URL:** http://@IP@:@PORT@ · **Installed version:** @VERSION@ (current: `cat /root/.teamcity_version`) · **Scripts:** https://github.com/KamelaJda/teamcity-lxc

## Updating TeamCity
From the Proxmox host (latest script from the repository):

```
bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/update/teamcity/teamcity-update.sh)" _ @CTID@
```

or in the container console: `update`. Downloads, verifies SHA-256, swaps and restarts; the previous version stays in `/opt/teamcity.old`.

- specific version: prefix the command with `TC_VERSION=2026.3` (never downgrades)
- snapshot before a major upgrade: `pct snapshot @CTID@ before-upgrade`
- if the web UI asks for the super user token:
  `grep 'Super user authentication token' /opt/teamcity/logs/teamcity-server.log | tail -n 1`

Agents update themselves after the server is updated.

## Adding a runner (build agent)
On the Proxmox host, as root:

```
# runner in a container (no Docker):
TC_SERVER_URL=http://@IP@:@PORT@ bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/install/runner-ct/teamcity-agent.sh)"
# runner in a VM (with Docker):
TC_SERVER_URL=http://@IP@:@PORT@ bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/install/runner-vm/teamcity-agent-vm.sh)"
```

- the script asks for the agent name (or set `TC_AGENT_NAME=name`)
- then in TeamCity: **Agents → Unauthorized → Authorize** (and assign a pool if needed)
- other machines: run `install/runner-ct/teamcity-agent-install.sh` on them

## Useful
- services: `systemctl status teamcity postgresql`, restart: `systemctl restart teamcity`
- logs: `/opt/teamcity/logs/teamcity-server.log`, `journalctl -u teamcity`
- data: `/var/lib/teamcity`; PostgreSQL database `teamcity`, password in `/root/teamcity.creds`
- server memory: `TEAMCITY_SERVER_MEM_OPTS` in `/etc/default/teamcity`, then restart
- port: `/opt/teamcity/conf/server.xml` (update `serverUrl` on agents after changing it)
- database backup: `runuser -u postgres -- pg_dump teamcity > /root/teamcity.sql`
EOF
  )"
  notes="${notes//@IP@/${IP}}"
  notes="${notes//@PORT@/${port}}"
  notes="${notes//@VERSION@/${version}}"
  notes="${notes//@CTID@/${CTID}}"
  pct set "$CTID" -description "$notes" >/dev/null 2>&1 ||
    msg_warn "Could not write the container notes in Proxmox; the container itself is fine"
}

start
build_container
description
teamcity_notes

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}Access it using the following URL:${CL}"
echo -e "${GATEWAY}${BGN}http://${IP}:${TC_PORT:-8111}${CL}"
echo -e "${INFO}${YW}Open it now: accept the license and create the admin account (whoever opens it first becomes admin).${CL}"
echo -e "${INFO}${YW}DB password: /root/teamcity.creds. Build agents: install/runner-ct or install/runner-vm with TC_SERVER_URL=http://${IP}:${TC_PORT:-8111}${CL}"
