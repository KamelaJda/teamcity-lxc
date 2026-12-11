#!/usr/bin/env bash
# TeamCity Server + PostgreSQL (+ optional local build agent).
# Runs from install/teamcity/teamcity.sh (community-scripts engine) or standalone as root
# on Debian 12/13 or Ubuntu 24.04 with systemd.
# Env: TC_VERSION (default: latest), TC_PORT (8111), TC_AGENT (no), TC_MEM (-Xmx, default: half of RAM, 1–4g)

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
  LOG=/var/log/teamcity-install.log
  : >"$LOG"
  silent() { "$@" >>"$LOG" 2>&1 || { echo "Error: $* (details: $LOG)" >&2; tail -n 20 "$LOG" >&2; return 1; }; }
  STD="silent"
  msg_info() { echo -e "  … $*"; }
  msg_ok() { echo -e "  ✔ $*"; }
  msg_error() { echo -e "  ✖ $*" >&2; }
  trap 'msg_error "Failed at line ${LINENO}: ${BASH_COMMAND}"' ERR
  [[ $EUID -eq 0 ]] || { msg_error "Run as root."; exit 1; }
  command -v apt-get >/dev/null || { msg_error "Only Debian and Ubuntu are supported."; exit 1; }
  export DEBIAN_FRONTEND=noninteractive
  msg_info "Updating package lists"
  $STD apt-get update
  msg_ok "Package lists updated"
fi

TC_HOME=/opt/teamcity
TC_DATA=/var/lib/teamcity
AGENT_HOME=/opt/teamcity-agent
DB_NAME=teamcity
DB_USER=teamcity
CREDS=/root/teamcity.creds
TC_DEFAULTS=/etc/default/teamcity
# Connector port, also when other attributes come before it (e.g. address="…").
get_port() { grep -oP '<Connector\b[^>]*?\sport="\K[0-9]+' "$1" 2>/dev/null | head -n 1 || true; }

# A re-run keeps the installed TeamCity (updates: teamcity-update) and its port unless TC_PORT is given.
TC_INSTALLED=0
[[ -x "$TC_HOME/bin/teamcity-server.sh" ]] && TC_INSTALLED=1
TC_PORT="${TC_PORT:-$(get_port "$TC_HOME/conf/server.xml")}"
TC_PORT="${TC_PORT:-8111}"
TC_AGENT="${TC_AGENT:-no}"

[[ "$TC_PORT" =~ ^[0-9]+$ ]] && ((TC_PORT >= 1 && TC_PORT <= 65535)) || { msg_error "Invalid TC_PORT: $TC_PORT"; exit 1; }
[[ "$TC_AGENT" =~ ^(yes|no)$ ]] || { msg_error "TC_AGENT must be yes or no"; exit 1; }
if [[ -n "${TC_MEM:-}" && ! "$TC_MEM" =~ ^[0-9]+[mMgG]$ ]]; then msg_error "Invalid TC_MEM: $TC_MEM (e.g. 2g)"; exit 1; fi
# The local agent comes from the TeamCity archive, which a re-run does not download.
if ((TC_INSTALLED)) && [[ "$TC_AGENT" == yes && ! -x "$AGENT_HOME/bin/agent.sh" ]]; then
  msg_error "TeamCity is already installed; add a local agent with install/runner-ct/teamcity-agent-install.sh"
  msg_error "and TC_SERVER_URL=http://127.0.0.1:${TC_PORT}"
  exit 1
fi

msg_info "Installing dependencies"
$STD apt-get install -y curl ca-certificates jq gnupg git unzip fontconfig fonts-dejavu-core \
  postgresql libpostgresql-jdbc-java
msg_ok "Installed dependencies"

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

msg_info "Configuring PostgreSQL"
systemctl enable -q --now postgresql
for _ in $(seq 30); do runuser -u postgres -- pg_isready -q && break; sleep 1; done
if [[ -f "$CREDS" ]] && grep -q '^DB_PASSWORD=' "$CREDS"; then
  DB_PASSWORD="$(sed -n 's/^DB_PASSWORD=//p' "$CREDS")"
else
  DB_PASSWORD="$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-32)"
fi
# The password goes in via stdin (\set), not via process arguments.
runuser -u postgres -- psql -q -v ON_ERROR_STOP=1 -d postgres >/dev/null <<SQL
\set pw '${DB_PASSWORD}'
SELECT format('CREATE ROLE %I LOGIN', '${DB_USER}') WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '${DB_USER}')\gexec
ALTER ROLE ${DB_USER} WITH LOGIN PASSWORD :'pw';
SELECT format('CREATE DATABASE %I OWNER %I ENCODING ''UTF8'' LC_COLLATE ''C.UTF-8'' LC_CTYPE ''C.UTF-8'' TEMPLATE template0', '${DB_NAME}', '${DB_USER}')
  WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = '${DB_NAME}')\gexec
SQL
umask 077
cat >"$CREDS" <<EOF
# TeamCity credentials (generated $(date '+%F %T'))
DB_NAME=${DB_NAME}
DB_USER=${DB_USER}
DB_PASSWORD=${DB_PASSWORD}
EOF
umask 022
msg_ok "Database ${DB_NAME} (UTF8) and user ${DB_USER} ready, password in ${CREDS}"

# Separate accounts: builds run arbitrary code and must not read the DB password or server data.
id teamcity >/dev/null 2>&1 || useradd --system --home-dir "$TC_DATA" --shell /usr/sbin/nologin --user-group teamcity
if [[ "$TC_AGENT" == yes ]]; then
  id teamcity-agent >/dev/null 2>&1 ||
    useradd --system --create-home --home-dir /var/lib/teamcity-agent --shell /bin/bash --user-group teamcity-agent
fi

# update/teamcity/teamcity-update.sh does the download and later updates: passed in TC_UPDATE_SCRIPT,
# taken from a local checkout or fetched from the repository.
REPO_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main}"
UPDATER=/usr/local/sbin/teamcity-update
UPDATER_LOCAL=""
[[ -f "${BASH_SOURCE[0]:-}" ]] && UPDATER_LOCAL="$(dirname "${BASH_SOURCE[0]}")/../../update/teamcity/teamcity-update.sh"
if [[ -n "${TC_UPDATE_SCRIPT:-}" ]]; then
  printf '%s\n' "$TC_UPDATE_SCRIPT" >"$UPDATER"
elif [[ -n "$UPDATER_LOCAL" && -f "$UPDATER_LOCAL" ]]; then
  cp "$UPDATER_LOCAL" "$UPDATER"
elif ! curl -fsSL --retry 3 -o "$UPDATER" "${REPO_URL}/update/teamcity/teamcity-update.sh"; then
  msg_error "update/teamcity/teamcity-update.sh not found (next to the installer or in ${REPO_URL})"
  exit 1
fi
chmod 755 "$UPDATER"
bash -n "$UPDATER" && grep -q 'teamcity-server.sh' "$UPDATER" || { msg_error "${UPDATER} is corrupted"; exit 1; }

# Configuration read by the server: it is restarted on a re-run only when this changes.
# "|| true": on a first installation the files do not exist yet (pipefail would end the script).
cfg_sum() { { cat "$TC_HOME/conf/server.xml" "$TC_DEFAULTS" /etc/systemd/system/teamcity.service 2>/dev/null || true; } | sha256sum; }
CFG_BEFORE="$(cfg_sum)"

if ((TC_INSTALLED)); then
  msg_ok "TeamCity $(cat /root/.teamcity_version 2>/dev/null || echo '?') already in ${TC_HOME} (update it with teamcity-update)"
else
  msg_info "Downloading TeamCity (~1.7 GB, SHA-256 verified)"
  TC_AGENT_DEST="$([[ "$TC_AGENT" == yes ]] && echo "$AGENT_HOME" || true)" TC_VERSION="${TC_VERSION:-}" \
    $STD /usr/local/sbin/teamcity-update
  msg_ok "Installed TeamCity $(cat /root/.teamcity_version) in ${TC_HOME}"
fi
sed -i -E "0,/(<Connector\b[^>]*\sport=\")[0-9]+/s//\1${TC_PORT}/" "$TC_HOME/conf/server.xml"
[[ "$(get_port "$TC_HOME/conf/server.xml")" == "$TC_PORT" ]] ||
  { msg_error "Could not set the port in server.xml"; exit 1; }

msg_info "Configuring data directory and database connection"
install -d -o teamcity -g teamcity -m 750 "$TC_DATA" "$TC_DATA/config" "$TC_DATA/lib" "$TC_DATA/lib/jdbc"
# JDBC driver from the Debian package (signed, updated by apt); TeamCity does not ship it.
ln -sfn /usr/share/java/postgresql.jar "$TC_DATA/lib/jdbc/postgresql.jar"
if [[ ! -f "$TC_DATA/config/database.properties" ]]; then
  install -o teamcity -g teamcity -m 600 /dev/null "$TC_DATA/config/database.properties"
  cat >"$TC_DATA/config/database.properties" <<EOF
connectionUrl=jdbc:postgresql://127.0.0.1:5432/${DB_NAME}
connectionProperties.user=${DB_USER}
connectionProperties.password=${DB_PASSWORD}
maxConnections=50
EOF
fi
# set_default KEY VALUE – sets one line of the environment file; the other lines stay as edited.
set_default() {
  if grep -q "^$1=" "$TC_DEFAULTS"; then sed -i "s|^$1=.*|$1=$2|" "$TC_DEFAULTS"; else echo "$1=$2" >>"$TC_DEFAULTS"; fi
}
[[ -f "$TC_DEFAULTS" ]] ||
  echo "# TeamCity server environment (systemd EnvironmentFile). After changes: systemctl restart teamcity" >"$TC_DEFAULTS"
set_default JAVA_HOME "$JAVA_HOME"
set_default TEAMCITY_DATA_PATH "$TC_DATA"
# Memory: TC_MEM, otherwise the value already set (a re-run keeps it), otherwise half of RAM (1–4 GB).
if [[ -n "${TC_MEM:-}" ]]; then
  set_default TEAMCITY_SERVER_MEM_OPTS "-Xmx${TC_MEM}"
elif ! grep -q '^TEAMCITY_SERVER_MEM_OPTS=' "$TC_DEFAULTS"; then
  MEM_MB=$(($(awk '/^MemTotal:/ {print $2}' /proc/meminfo) / 1024))
  XMX_MB=$((MEM_MB / 2))
  ((XMX_MB < 1024)) && XMX_MB=1024
  ((XMX_MB > 4096)) && XMX_MB=4096
  set_default TEAMCITY_SERVER_MEM_OPTS "-Xmx${XMX_MB}m"
fi
msg_ok "Data in ${TC_DATA}, server memory $(sed -n 's/^TEAMCITY_SERVER_MEM_OPTS=//p' "$TC_DEFAULTS")"

msg_info "Creating teamcity service"
cat >/etc/systemd/system/teamcity.service <<EOF
[Unit]
Description=TeamCity Server
After=network-online.target postgresql.service
Wants=network-online.target
Requires=postgresql.service

[Service]
# "run" keeps the TeamCity restarter in the foreground (UI restart and upgrade keep working).
# "start" + PIDFile does not fit: the PID file only appears about a minute after start.
Type=simple
User=teamcity
Group=teamcity
EnvironmentFile=/etc/default/teamcity
# The script's signal trap calls "sh teamcity-server.sh stop" with a relative path.
WorkingDirectory=${TC_HOME}/bin
ExecStart=${TC_HOME}/bin/teamcity-server.sh run
# stop removes the restarter lock and waits up to 120 s. Before the PID file exists it stops nothing,
# but then SIGTERM reaches all processes (control-group) and Java shuts down gracefully.
ExecStop=-${TC_HOME}/bin/teamcity-server.sh stop 120 -force
KillMode=control-group
SuccessExitStatus=143
TimeoutStopSec=180
Restart=on-failure
RestartSec=10
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=full
ProtectHome=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q teamcity
if ! systemctl -q is-active teamcity; then
  systemctl start teamcity
  msg_ok "Started TeamCity server"
elif [[ "$(cfg_sum)" != "$CFG_BEFORE" ]]; then
  systemctl restart teamcity
  msg_ok "Restarted TeamCity server (configuration changed)"
else
  msg_ok "TeamCity server is running (configuration unchanged)"
fi

if [[ "$TC_AGENT" == yes ]]; then
  msg_info "Configuring local build agent"
  # The archive ships a buildAgent.properties with name=Default Agent and localhost:8111.
  AGENT_CONF="$AGENT_HOME/conf/buildAgent.properties"
  AGENT_UNIT=/etc/systemd/system/teamcity-agent.service
  # Restarted on a re-run only when its unit or configuration changes (a restart interrupts builds).
  AGENT_BEFORE="$({ cat "$AGENT_UNIT" "$AGENT_CONF" 2>/dev/null || true; } | sha256sum)"
  [[ -f "$AGENT_CONF" ]] || cp "$AGENT_HOME/conf/buildAgent.dist.properties" "$AGENT_CONF"
  sed -i -E \
    -e "s|^serverUrl=.*|serverUrl=http://127.0.0.1:${TC_PORT}/|" \
    -e "s|^name=(Default Agent)?$|name=$(hostname)-local|" \
    "$AGENT_CONF"
  grep -q "^serverUrl=http://127.0.0.1:${TC_PORT}/$" "$AGENT_CONF" || { msg_error "Could not set the agent serverUrl"; exit 1; }
  chown -R teamcity-agent:teamcity-agent "$AGENT_HOME"
  chmod 750 "$AGENT_HOME"
  # Unit as recommended by JetBrains: during a self-upgrade the agent process exits and a new one starts,
  # so systemd must not treat the exit as the end of the service (Type=forking would stop it).
  cat >"$AGENT_UNIT" <<EOF
[Unit]
Description=TeamCity Build Agent
After=network-online.target teamcity.service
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
  systemctl daemon-reload
  systemctl enable -q teamcity-agent
  if ! systemctl -q is-active teamcity-agent; then
    systemctl start teamcity-agent
  elif [[ "$(cat "$AGENT_UNIT" "$AGENT_CONF" | sha256sum)" != "$AGENT_BEFORE" ]]; then
    systemctl restart teamcity-agent
  fi
  msg_ok "Started agent $(sed -n 's/^name=//p' "$AGENT_CONF") (authorize it in the web UI)"
fi

if [[ "$CS_MODE" == 1 ]]; then
  motd_ssh
  customize
  cleanup_lxc
  # customize writes an /usr/bin/update that would fetch a script from the community-scripts repository.
  printf '#!/usr/bin/env bash\nexec /usr/local/sbin/teamcity-update "$@"\n' >/usr/bin/update
  chmod 755 /usr/bin/update
else
  IP="$(hostname -I | awk '{print $1}')"
  echo
  msg_ok "Done: http://${IP}:${TC_PORT}"
  echo "    First visit: accept the license and create the admin account."
  echo "    Whoever opens the page first creates the admin – do it right away."
  echo "    Super user token (if the page asks for it, e.g. after an upgrade):"
  echo "    grep 'Super user authentication token' ${TC_HOME}/logs/teamcity-server.log | tail -n 1"
  echo "    Update: teamcity-update"
fi
