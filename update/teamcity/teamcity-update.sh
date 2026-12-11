#!/usr/bin/env bash
# Installs or updates TeamCity Server in /opt/teamcity.
# Proxmox host (copies itself into the container as /usr/local/sbin/teamcity-update and runs there):
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/update/teamcity/teamcity-update.sh)" _ <CTID>
# Inside the container: update | teamcity-update   (TC_VERSION=2026.3 for a specific version, never downgrades)
set -Eeuo pipefail
TC_HOME=/opt/teamcity
VERSION_FILE=/root/.teamcity_version
SELF_PATH=/usr/local/sbin/teamcity-update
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
  pct status "$CTID" 2>/dev/null | grep -q running || die "Container ${CTID} does not exist or is not running."
  pct exec "$CTID" -- test -x "$TC_HOME/bin/teamcity-server.sh" || die "Container ${CTID} has no TeamCity in ${TC_HOME}."
  tmp="$(mktemp)"
  trap 'rm -f "$tmp"' EXIT
  self_content >"$tmp" || die "Cannot read the script source (run it from a file or via bash -c)."
  pct push "$CTID" "$tmp" "$SELF_PATH" --perms 0755
  say "Updating TeamCity in container ${CTID}"
  # Not exec: the EXIT trap removes the temporary file.
  rc=0
  pct exec "$CTID" -- env TC_VERSION="${TC_VERSION:-}" "$SELF_PATH" || rc=$?
  exit "$rc"
fi
command -v pveversion >/dev/null && die "This is a Proxmox host: pass the server container ID, e.g. $0 110"

# Keep the latest copy in /usr/local/sbin so that "update" uses it.
if [[ "$(realpath "${SELF_FILE:-/nonexistent}" 2>/dev/null || true)" != "$SELF_PATH" ]]; then
  if content="$(self_content)"; then
    printf '%s\n' "$content" >"$SELF_PATH.new" && chmod 755 "$SELF_PATH.new" && mv "$SELF_PATH.new" "$SELF_PATH"
  fi
fi

command -v jq >/dev/null || die "jq is missing (the TeamCity installer installs it)."
# Connector port, also when other attributes come before it (e.g. address="…").
get_port() { grep -oP '<Connector\b[^>]*?\sport="\K[0-9]+' "$1" 2>/dev/null | head -n 1 || true; }
set_port() { sed -i -E "0,/(<Connector\b[^>]*\sport=\")[0-9]+/s//\1$2/" "$1"; }
rm -rf /opt/.teamcity-dl.*

# Release list: version, build number and download links of every TeamCity release.
RELEASES="$(curl -fsSL --retry 3 'https://data.services.jetbrains.com/products/releases?code=TC&type=release' || true)"
REL=""
if [[ -n "$RELEASES" ]]; then
  if [[ -n "${TC_VERSION:-}" ]]; then
    REL="$(jq -c --arg v "$TC_VERSION" 'first(.TC[] | select(.version == $v)) // empty' <<<"$RELEASES" || true)"
  else
    REL="$(jq -c '.TC[0] // empty' <<<"$RELEASES" || true)"
  fi
fi
if [[ -n "$REL" ]]; then
  TC_VERSION="$(jq -r '.version' <<<"$REL")"
  TC_BUILD="$(jq -r '.build | tostring' <<<"$REL")"
  URL="$(jq -r '.downloads.linux.link' <<<"$REL")"
  SUM_URL="$(jq -r '.downloads.linux.checksumLink' <<<"$REL")"
elif [[ -n "${TC_VERSION:-}" ]]; then
  # Not in the release list (or the list is unavailable): the build number is unknown.
  TC_BUILD=""
  URL="https://download.jetbrains.com/teamcity/TeamCity-${TC_VERSION}.tar.gz"
  SUM_URL="${URL}.sha256"
else
  die "Cannot read the TeamCity release list from data.services.jetbrains.com"
fi
[[ "$TC_VERSION" =~ ^[0-9]{4}\.[0-9]+(\.[0-9]+)?$ && "$TC_BUILD" =~ ^[0-9]*$ && "$URL" == https://download.jetbrains.com/* ]] ||
  die "Could not determine the TeamCity release ($TC_VERSION, $URL)"

# The installed build comes from the distribution's BUILD_<number> file, which is right also after an
# upgrade from the web UI (that one does not update VERSION_FILE). Without it: the version in VERSION_FILE.
CURRENT="$(cat "$VERSION_FILE" 2>/dev/null || echo none)"
CURRENT_BUILD=""
if [[ -x "$TC_HOME/bin/teamcity-server.sh" ]]; then
  build_file="$(find "$TC_HOME" -maxdepth 1 -name 'BUILD_*' -printf '%f\n' 2>/dev/null | head -n 1 || true)"
  if [[ "${build_file#BUILD_}" =~ ^[0-9]+$ ]]; then CURRENT_BUILD="${build_file#BUILD_}"; fi
  if [[ -n "$CURRENT_BUILD" && -n "$RELEASES" ]]; then
    v="$(jq -r --arg b "$CURRENT_BUILD" 'first(.TC[] | select((.build | tostring) == $b) | .version) // empty' <<<"$RELEASES" || true)"
    if [[ -n "$v" && "$v" != "$CURRENT" ]]; then
      CURRENT="$v"
      echo "$v" >"$VERSION_FILE"
    fi
  fi
  if [[ -n "$TC_BUILD" && -n "$CURRENT_BUILD" ]]; then
    if ((TC_BUILD == CURRENT_BUILD)); then
      say "✔ TeamCity ${CURRENT} (build ${CURRENT_BUILD}) is up to date"
      exit 0
    fi
    ((TC_BUILD > CURRENT_BUILD)) ||
      die "TeamCity ${TC_VERSION} (build ${TC_BUILD}) is older than the installed ${CURRENT} (build ${CURRENT_BUILD}); downgrading requires a database backup"
  else
    if [[ "$TC_VERSION" == "$CURRENT" ]]; then
      say "✔ TeamCity ${CURRENT} is up to date"
      exit 0
    fi
    if [[ "$CURRENT" != none && "$(printf '%s\n' "$CURRENT" "$TC_VERSION" | sort -V | tail -n 1)" != "$TC_VERSION" ]]; then
      die "TeamCity ${TC_VERSION} is older than the installed ${CURRENT}; downgrading requires a database backup"
    fi
  fi
fi

say "… Downloading TeamCity ${TC_VERSION} (~1.7 GB)"
TMP="$(mktemp -d /opt/.teamcity-dl.XXXXXX)"
curl -fsSL --retry 3 -o "$TMP/tc.tar.gz" "$URL"
EXPECTED="$(curl -fsSL "$SUM_URL" | awk '{print $1}')"
[[ "$EXPECTED" =~ ^[0-9a-f]{64}$ ]] || { rm -rf "$TMP"; die "No SHA-256 checksum at ${SUM_URL}"; }
echo "${EXPECTED}  $TMP/tc.tar.gz" | sha256sum -c --quiet - || { rm -rf "$TMP"; die "SHA-256 mismatch, nothing changed"; }
tar -xzf "$TMP/tc.tar.gz" --no-same-owner -C "$TMP"
rm -f "$TMP/tc.tar.gz"
say "✔ Downloaded and verified SHA-256"

# Agents run from their own directory and fetch new versions from the server themselves.
if [[ -n "${TC_AGENT_DEST:-}" && ! -d "$TC_AGENT_DEST" ]]; then
  mv "$TMP/TeamCity/buildAgent" "$TC_AGENT_DEST"
else
  rm -rf "$TMP/TeamCity/buildAgent"
fi

RESTART=0
if [[ -d "$TC_HOME" ]]; then
  # Settings carried over before the services stop: a failure here leaves the server running.
  PORT="$(get_port "$TC_HOME/conf/server.xml")"
  [[ -n "$PORT" ]] || { rm -rf "$TMP"; die "No <Connector port=…> in ${TC_HOME}/conf/server.xml; nothing changed"; }
  set_port "$TMP/TeamCity/conf/server.xml" "$PORT"
  [[ "$(get_port "$TMP/TeamCity/conf/server.xml")" == "$PORT" ]] ||
    { rm -rf "$TMP"; die "Could not set port ${PORT} in the new conf/server.xml; nothing changed"; }
  if [[ -f "$TC_HOME/conf/teamcity-startup.properties" ]]; then
    cp -a "$TC_HOME/conf/teamcity-startup.properties" "$TMP/TeamCity/conf/"
  fi
  say "… Stopping services"
  systemctl stop teamcity-agent 2>/dev/null || true
  systemctl stop teamcity 2>/dev/null || true
  rm -rf "${TC_HOME}.old"
  mv "$TC_HOME" "${TC_HOME}.old"
  RESTART=1
fi
mv "$TMP/TeamCity" "$TC_HOME"
rm -rf "$TMP"
# The server writes to its own directory (logs, temp, work, conf, upgrades from the web UI).
chown -R teamcity:teamcity "$TC_HOME"
echo "$TC_VERSION" >"$VERSION_FILE"

if ((RESTART)); then
  systemctl start teamcity
  if systemctl -q is-enabled teamcity-agent 2>/dev/null; then systemctl start teamcity-agent; fi
  say "✔ TeamCity ${CURRENT} → ${TC_VERSION} (previous version in ${TC_HOME}.old)"
  say "  If the web UI asks for the super user token:"
  say "  grep 'Super user authentication token' ${TC_HOME}/logs/teamcity-server.log | tail -n 1"
else
  say "✔ TeamCity ${TC_VERSION} in ${TC_HOME}"
fi
