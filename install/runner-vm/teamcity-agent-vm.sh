#!/usr/bin/env bash
# TeamCity build agent (runner) in a VM (Debian 13 + cloud-init), intended for Docker builds.
# Usage (Proxmox host, root):
#   TC_SERVER_URL=http://192.0.2.10:8111 bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/install/runner-vm/teamcity-agent-vm.sh)"
# Asks for settings (Enter = default); any of them can be preset via env to skip the question:
#   TC_SERVER_URL, TC_AGENT_NAME, TC_AGENT_DOCKER (yes), VM_ID (next free), VM_NAME (teamcity-agent),
#   VM_CORES (4), VM_RAM (8192 MB), VM_DISK (60 GB), VM_STORAGE, VM_BRIDGE (vmbr0), VM_VLAN (none),
#   VM_IP (dhcp or e.g. 198.51.100.30/24), VM_GW, VM_DNS (static IP only; default: gateway), VM_SSH_KEYS (public key file or "none"), VM_YES=1 (no confirmation),
#   TC_AGENT_INSTALLER / TC_AGENT_UPDATER (custom paths to the agent installer / update script).
set -Eeuo pipefail

REPO_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main}"
IMAGE_NAME="debian-13-genericcloud-amd64.qcow2"
IMAGE_BASE="https://cloud.debian.org/images/cloud/trixie/latest"
CACHE_DIR=/var/cache/teamcity-agent-vm

RD='' GN='' YW='' BL='' CL=''
if [[ -t 1 ]]; then RD=$'\e[31m' GN=$'\e[32m' YW=$'\e[33m' BL=$'\e[36m' CL=$'\e[0m'; fi
msg_info() { echo -e "  ${YW}…${CL} $*"; }
msg_ok() { echo -e "  ${GN}✔${CL} $*"; }
msg_error() { echo -e "  ${RD}✖${CL} $*" >&2; }
msg_warn() { echo -e "  ${YW}!${CL} $*" >&2; }
die() { msg_error "$*"; exit 1; }
trap 'msg_error "Aborted at line $LINENO: $BASH_COMMAND"' ERR

INTERACTIVE=0
{ : </dev/tty; } 2>/dev/null && INTERACTIVE=1

# ask VAR "Question" "default" – asks only when VAR is empty and a terminal is available.
ask() {
  local var="$1" question="$2" default="$3" answer=""
  [[ -n "${!var:-}" ]] && return 0
  if ((INTERACTIVE)); then
    read -r -p "  ${question} [${default}]: " answer </dev/tty || answer=""
  fi
  printf -v "$var" '%s' "${answer:-$default}"
}

[[ $EUID -eq 0 ]] || die "Run as root on the Proxmox host."
for cmd in qm pvesm pvesh; do command -v "$cmd" >/dev/null || die "Command ${cmd} not found – this is not a Proxmox host."; done
[[ "$(dpkg --print-architecture)" == amd64 ]] || die "The image is amd64 only."

# The agent installer and the update script are baked into the image (the VM does not download them).
WORK=""
FETCHED=()
# Set from "qm create" until the VM is complete: a VM left half-made by an error is removed.
VM_PARTIAL=""
cleanup() {
  if [[ -n "$VM_PARTIAL" ]]; then
    msg_error "Removing the incomplete VM ${VM_PARTIAL}"
    qm destroy "$VM_PARTIAL" --purge 1 --destroy-unreferenced-disks 1 >/dev/null 2>&1 ||
      msg_error "Could not remove it, do it by hand: qm destroy ${VM_PARTIAL} --purge 1 --destroy-unreferenced-disks 1"
  fi
  rm -rf "${FETCHED[@]}" ${WORK:+"$WORK"}
}
trap cleanup EXIT
SCRIPT_DIR=""
[[ -f "${BASH_SOURCE[0]:-}" ]] && SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# fetch_repo_file PATH_VAR REPO_PATH MARKER OUT – copies the file from PATH_VAR, the local checkout,
# the script directory or the repository; sets OUT_TMP and OUT_SRC. MARKER must occur in the file.
fetch_repo_file() {
  local var="$1" rel="$2" marker="$3" out="$4" tmp src="" c
  local -a candidates=("${!var:-}")
  [[ -n "$SCRIPT_DIR" ]] && candidates+=("$SCRIPT_DIR/../../$rel" "$SCRIPT_DIR/$(basename "$rel")")
  for c in "${candidates[@]}"; do
    if [[ -n "$c" && -f "$c" ]]; then src="$(realpath "$c")"; break; fi
  done
  [[ -z "${!var:-}" || -n "$src" ]] || die "File not found: ${var}=${!var}"
  tmp="$(mktemp)"
  FETCHED+=("$tmp")
  if [[ -n "$src" ]]; then
    cp "$src" "$tmp"
  elif curl -fsSL --retry 3 -o "$tmp" "${REPO_URL}/${rel}" 2>/dev/null; then
    src="${REPO_URL}/${rel}"
  else
    msg_error "${rel} not found."
    [[ -n "$SCRIPT_DIR" ]] && msg_error "Looked in: ${SCRIPT_DIR}/../../${rel}, ${SCRIPT_DIR}/$(basename "$rel")"
    msg_error "and in the repository: ${REPO_URL}/${rel} (missing or unreachable)."
    die "Run the script from a repository checkout or set ${var}=/path/$(basename "$rel")"
  fi
  bash -n "$tmp" && grep -q -- "$marker" "$tmp" || die "${src} is corrupted or not the expected file."
  printf -v "${out}_TMP" '%s' "$tmp"
  printf -v "${out}_SRC" '%s' "$src"
}
fetch_repo_file TC_AGENT_INSTALLER install/runner-ct/teamcity-agent-install.sh TC_SERVER_URL INSTALLER
fetch_repo_file TC_AGENT_UPDATER update/runner-vm/teamcity-agent-update.sh teamcity-agent-update UPDATER

echo -e "\n  ${BL}TeamCity Build Agent – virtual machine${CL}\n"

while :; do
  ask TC_SERVER_URL "TeamCity server URL (e.g. http://192.0.2.10:8111)" ""
  TC_SERVER_URL="${TC_SERVER_URL%/}"
  [[ "$TC_SERVER_URL" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]] && break
  ((INTERACTIVE)) || die "Invalid or empty TC_SERVER_URL: '${TC_SERVER_URL}'"
  msg_error "Invalid URL: '${TC_SERVER_URL}' (expected http(s)://host[:port])"
  TC_SERVER_URL=""
done
# Only a check from this host: the VM may sit in another network (VLAN) than the host's management one.
code="$(curl -s -o /dev/null -r 0-0 -w '%{http_code}' --connect-timeout 10 --max-time 20 "${TC_SERVER_URL}/update/buildAgent.zip" || true)"
case "$code" in
  200 | 206) ;;
  000 | "")
    msg_warn "This host cannot connect to ${TC_SERVER_URL}. That is fine if the VM's network can:"
    msg_warn "on first boot the VM waits up to 30 min for the server (and shows its IP and MAC for the firewall)."
    ;;
  *) die "Server ${TC_SERVER_URL} does not provide the agent (HTTP ${code}). Is it running with the license accepted?" ;;
esac

ask VM_NAME "VM name (hostname)" "teamcity-agent"
[[ "$VM_NAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "Invalid VM name: '${VM_NAME}' (lowercase letters, digits, hyphens)"
ask TC_AGENT_NAME "Agent name in TeamCity" "$VM_NAME"
[[ "$TC_AGENT_NAME" =~ ^[A-Za-z0-9._-]{1,128}$ ]] || die "Invalid agent name: '${TC_AGENT_NAME}'"
ask TC_AGENT_DOCKER "Docker for builds (yes/no)" "yes"
[[ "$TC_AGENT_DOCKER" =~ ^(yes|no)$ ]] || die "TC_AGENT_DOCKER must be yes or no"

ask VM_ID "VM ID" "$(pvesh get /cluster/nextid)"
[[ "$VM_ID" =~ ^[0-9]{3,9}$ ]] || die "Invalid ID: '${VM_ID}'"
# Cluster-wide: qm/pct status only know the guests of this node.
id_in_use() {
  qm status "$1" >/dev/null 2>&1 || pct status "$1" >/dev/null 2>&1 ||
    pvesh get /cluster/resources --type vm --output-format json 2>/dev/null |
    ID="$1" perl -MJSON::PP -0777 -ne 'my $j = eval { decode_json($_) } or exit 1;
      exit((grep { ($_->{vmid} // "") eq $ENV{ID} } @$j) ? 0 : 1)'
}
if id_in_use "$VM_ID"; then die "ID ${VM_ID} is already in use."; fi

ask VM_CORES "CPU cores" "4"
ask VM_RAM "RAM in MB" "8192"
ask VM_DISK "Disk in GB" "60"
[[ "$VM_CORES" =~ ^[0-9]+$ && "$VM_RAM" =~ ^[0-9]+$ && "$VM_DISK" =~ ^[0-9]+$ ]] || die "CPU, RAM and disk must be numbers."
((VM_CORES >= 1 && VM_RAM >= 2048 && VM_DISK >= 20)) || die "Minimum: 1 core, 2048 MB RAM, 20 GB disk."

# Local storages first: build checkouts and Docker images on NFS/CIFS would be slow.
STORAGES=() REMOTE=() LABELS=() REMOTE_LABELS=()
while read -r name type; do
  case "$type" in
    nfs | cifs | glusterfs | cephfs | iscsi | iscsidirect) REMOTE+=("$name") REMOTE_LABELS+=("${name} (${type}, network)") ;;
    *) STORAGES+=("$name") LABELS+=("${name} (${type})") ;;
  esac
done < <(pvesm status -content images 2>/dev/null | awk 'NR > 1 && $3 == "active" {print $1, $2}')
STORAGES+=("${REMOTE[@]}")
LABELS+=("${REMOTE_LABELS[@]}")
((${#STORAGES[@]})) || die "No active storage for VM disks (Datacenter → Storage → Content: Disk image)."
ask VM_STORAGE "Disk storage: ${LABELS[*]}" "${STORAGES[0]}"
printf '%s\n' "${STORAGES[@]}" | grep -qxF -- "$VM_STORAGE" || die "Storage '${VM_STORAGE}' does not accept VM disks."

ask VM_BRIDGE "Network bridge" "vmbr0"
[[ -d "/sys/class/net/${VM_BRIDGE}" ]] || die "Bridge ${VM_BRIDGE} does not exist."
ask VM_VLAN "VLAN tag" "none"
[[ "$VM_VLAN" == none ]] && VM_VLAN=""
[[ -z "$VM_VLAN" || ("$VM_VLAN" =~ ^[0-9]+$ && $VM_VLAN -ge 1 && $VM_VLAN -le 4094) ]] || die "Invalid VLAN: '${VM_VLAN}'"

ask VM_IP "IP address (dhcp or e.g. 198.51.100.30/24)" "dhcp"
if [[ "$VM_IP" == dhcp ]]; then
  IPCONFIG="ip=dhcp"
else
  [[ "$VM_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || die "Invalid address: '${VM_IP}' (e.g. 198.51.100.30/24)"
  ask VM_GW "Gateway" ""
  [[ "$VM_GW" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "Invalid gateway: '${VM_GW}'"
  IPCONFIG="ip=${VM_IP},gw=${VM_GW}"
  # Without it cloud-init uses the host's DNS servers, which may be unreachable from the VM's network.
  ask VM_DNS "DNS servers (space separated)" "$VM_GW"
fi
# Also with DHCP when VM_DNS is set in the environment.
if [[ -n "${VM_DNS:-}" && ! "$VM_DNS" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}( ([0-9]{1,3}\.){3}[0-9]{1,3})*$ ]]; then
  die "Invalid DNS servers: '${VM_DNS}'"
fi

DEFAULT_KEYS="none"
[[ -s /root/.ssh/authorized_keys ]] && DEFAULT_KEYS=/root/.ssh/authorized_keys
ask VM_SSH_KEYS "SSH public key file for user debian (\"none\" = no SSH)" "$DEFAULT_KEYS"
if [[ "$VM_SSH_KEYS" != none ]]; then
  [[ -f "$VM_SSH_KEYS" ]] && grep -qE '^(ssh-|ecdsa-|sk-)' "$VM_SSH_KEYS" || die "${VM_SSH_KEYS} contains no SSH public keys."
fi

NEED_GUESTFS=0
command -v virt-customize >/dev/null || NEED_GUESTFS=1

echo
echo -e "  ${BL}Summary${CL}"
echo "    VM ${VM_ID} \"${VM_NAME}\": ${VM_CORES} CPU, ${VM_RAM} MB RAM, ${VM_DISK} GB on ${VM_STORAGE}"
echo "    network: ${VM_BRIDGE}${VM_VLAN:+, VLAN ${VM_VLAN}}, ${VM_IP}${VM_GW:+, gateway ${VM_GW}}${VM_DNS:+, DNS ${VM_DNS}}"
echo "    agent: ${TC_AGENT_NAME} → ${TC_SERVER_URL}, Docker: ${TC_AGENT_DOCKER}"
echo "    SSH: ${VM_SSH_KEYS} (password login disabled)"
echo "    agent installer: ${INSTALLER_SRC}"
echo "    update script: ${UPDATER_SRC}"
((NEED_GUESTFS)) && echo "    libguestfs-tools (virt-customize) will be installed on the host"
if ((INTERACTIVE)) && [[ "${VM_YES:-0}" != 1 ]]; then
  read -r -p "  Create the VM? [y/N]: " answer </dev/tty || answer=""
  [[ "$answer" =~ ^[yY]$ ]] || die "Cancelled."
fi
echo

if ((NEED_GUESTFS)); then
  msg_info "Installing libguestfs-tools on the host"
  apt-get update -qq >/dev/null
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq libguestfs-tools >/dev/null
  msg_ok "Installed libguestfs-tools"
fi
export LIBGUESTFS_BACKEND=direct

mkdir -p "$CACHE_DIR"
WORK="$(mktemp -d "${CACHE_DIR}/work.XXXXXX")"
msg_info "Checking the Debian 13 image"
curl -fsSL --retry 3 -o "$WORK/SHA512SUMS" "${IMAGE_BASE}/SHA512SUMS"
EXPECTED="$(awk -v f="$IMAGE_NAME" '$2 == f {print $1}' "$WORK/SHA512SUMS")"
[[ "$EXPECTED" =~ ^[0-9a-f]{128}$ ]] || die "No SHA-512 checksum for ${IMAGE_NAME}"
if ! echo "${EXPECTED}  ${CACHE_DIR}/${IMAGE_NAME}" | sha512sum -c --quiet - >/dev/null 2>&1; then
  msg_info "Downloading ${IMAGE_NAME}"
  curl -fsSL --retry 3 -o "$WORK/$IMAGE_NAME" "${IMAGE_BASE}/${IMAGE_NAME}"
  echo "${EXPECTED}  $WORK/$IMAGE_NAME" | sha512sum -c --quiet - || die "Image SHA-512 mismatch."
  mv "$WORK/$IMAGE_NAME" "${CACHE_DIR}/${IMAGE_NAME}"
fi
msg_ok "Image verified (SHA-512)"

cp "$INSTALLER_TMP" "$WORK/teamcity-agent-install.sh"
cp "$UPDATER_TMP" "$WORK/teamcity-agent-update.sh"

# Values are already validated (no spaces or quotes).
cat >"$WORK/firstboot.env" <<EOF
TC_SERVER_URL=${TC_SERVER_URL}
TC_AGENT_NAME=${TC_AGENT_NAME}
TC_AGENT_DOCKER=${TC_AGENT_DOCKER}
TC_SERVER_WAIT=1800
EOF
cat >"$WORK/firstboot.service" <<'EOF'
[Unit]
Description=TeamCity agent - first boot installation
After=network-online.target cloud-init.service cloud-init-network.service
Wants=network-online.target
ConditionPathExists=!/var/lib/teamcity-agent-firstboot.done

[Service]
Type=oneshot
EnvironmentFile=/etc/teamcity-agent-firstboot.env
ExecStart=/bin/bash -c '/usr/local/sbin/teamcity-agent-install.sh </dev/null && touch /var/lib/teamcity-agent-firstboot.done && rm -f /etc/teamcity-agent-firstboot.env /var/lib/teamcity-agent-firstboot.failed || { touch /var/lib/teamcity-agent-firstboot.failed; exit 1; }'
TimeoutStartSec=1h

[Install]
WantedBy=multi-user.target
EOF

cp "${CACHE_DIR}/${IMAGE_NAME}" "$WORK/disk.qcow2"
msg_info "Preparing the image: qemu-guest-agent and agent installer (a few minutes)"
virt-customize -q -a "$WORK/disk.qcow2" \
  --install qemu-guest-agent \
  --upload "$WORK/teamcity-agent-install.sh:/usr/local/sbin/teamcity-agent-install.sh" \
  --chmod 0755:/usr/local/sbin/teamcity-agent-install.sh \
  --upload "$WORK/teamcity-agent-update.sh:/usr/local/sbin/teamcity-agent-update" \
  --chmod 0755:/usr/local/sbin/teamcity-agent-update \
  --upload "$WORK/firstboot.env:/etc/teamcity-agent-firstboot.env" \
  --chmod 0600:/etc/teamcity-agent-firstboot.env \
  --upload "$WORK/firstboot.service:/etc/systemd/system/teamcity-agent-firstboot.service" \
  --chmod 0644:/etc/systemd/system/teamcity-agent-firstboot.service \
  --link "/etc/systemd/system/teamcity-agent-firstboot.service:/etc/systemd/system/multi-user.target.wants/teamcity-agent-firstboot.service" \
  --write '/etc/apt/apt.conf.d/90teamcity-timeouts:DPkg::Lock::Timeout "600"; Acquire::http::Timeout "30"; Acquire::https::Timeout "30"; Acquire::Retries "2";' \
  --truncate /etc/machine-id >/dev/null
msg_ok "Image prepared"

msg_info "Creating VM ${VM_ID}"
NET="virtio,bridge=${VM_BRIDGE}${VM_VLAN:+,tag=${VM_VLAN}}"
qm create "$VM_ID" --name "$VM_NAME" --ostype l26 --machine q35 --cpu host \
  --cores "$VM_CORES" --memory "$VM_RAM" --balloon 0 \
  --net0 "$NET" --scsihw virtio-scsi-single --agent enabled=1 \
  --serial0 socket --vga serial0 --onboot 1 --tags "teamcity;teamcity-agent" >/dev/null
# Only after "qm create" succeeded: if it failed, the ID may belong to someone else's guest.
VM_PARTIAL="$VM_ID"
qm set "$VM_ID" --scsi0 "${VM_STORAGE}:0,import-from=${WORK}/disk.qcow2,discard=on,iothread=1,ssd=1" >/dev/null
qm set "$VM_ID" --boot order=scsi0 --ide2 "${VM_STORAGE}:cloudinit" >/dev/null
qm resize "$VM_ID" scsi0 "${VM_DISK}G" >/dev/null
qm set "$VM_ID" --ciuser debian --ipconfig0 "$IPCONFIG" >/dev/null
if [[ -n "${VM_DNS:-}" ]]; then qm set "$VM_ID" --nameserver "$VM_DNS" >/dev/null; fi
qm set "$VM_ID" --ciupgrade 0 >/dev/null 2>&1 || true # not supported before PVE 8.1
if [[ "$VM_SSH_KEYS" != none ]]; then
  grep -E '^(ssh-|ecdsa-|sk-)' "$VM_SSH_KEYS" >"$WORK/keys.pub"
  qm set "$VM_ID" --sshkeys "$WORK/keys.pub" >/dev/null
fi
rm -f "$WORK/disk.qcow2"
VM_PARTIAL=""
msg_ok "Created VM ${VM_ID}"

NOTES="$(
  cat <<'EOF'
# TeamCity Agent (VM)

**Name:** @NAME@ · **Server:** @SERVER@ · **Docker:** @DOCKER@ · **Scripts:** https://github.com/KamelaJda/teamcity-lxc

## After installation
In TeamCity: **Agents → Unauthorized → Authorize**, then optionally **Agent Pools**.
The agent connects to the server on its own (the server does not need access to the agent).

## Access
- SSH: `ssh debian@<IP>` (key only, no password), then `sudo -i`
- without SSH, from the host: `qm guest exec @VMID@ -- <command>`, e.g. `qm guest exec @VMID@ -- systemctl status teamcity-agent`

## Updating
- the agent updates itself when the server is updated
- system (packages, Docker) from the Proxmox host:

```
bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/update/runner-vm/teamcity-agent-update.sh)" _ @VMID@
```

  or in the VM as root: `teamcity-agent-update`

## Changing the server or name
Edit `serverUrl=` / `name=` in `/opt/teamcity-agent/conf/buildAgent.properties`, then `systemctl restart teamcity-agent`.

## Another VM agent
On the Proxmox host, as root:

```
TC_SERVER_URL=@SERVER@ bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/install/runner-vm/teamcity-agent-vm.sh)"
```

## Useful
- first boot installation: `journalctl -u teamcity-agent-firstboot`, `/var/log/teamcity-agent-install.log`
- service: `systemctl status teamcity-agent`, logs: `/opt/teamcity-agent/logs/teamcity-agent.log`
- build work directory: `/opt/teamcity-agent/work`
- Docker: `docker info`, `docker system prune` when running out of space
EOF
)"
NOTES="${NOTES//@NAME@/${TC_AGENT_NAME}}"
NOTES="${NOTES//@SERVER@/${TC_SERVER_URL}}"
NOTES="${NOTES//@DOCKER@/${TC_AGENT_DOCKER}}"
NOTES="${NOTES//@VMID@/${VM_ID}}"
qm set "$VM_ID" --description "$NOTES" >/dev/null || msg_error "Could not write the VM notes (the VM itself is fine)."

# guest_exec COMMAND… – runs in the VM via qemu-guest-agent, prints stdout, returns the exit code.
guest_exec() {
  qm guest exec "$VM_ID" --timeout 60 -- "$@" 2>/dev/null | perl -MJSON::PP -0777 -ne '
    binmode STDOUT, ":encoding(UTF-8)";
    my $j = eval { decode_json($_) } or exit 255;
    print $j->{"out-data"} // "";
    exit($j->{exitcode} // 255);'
}

msg_info "Starting the VM"
qm start "$VM_ID"
for _ in $(seq 60); do qm guest cmd "$VM_ID" ping >/dev/null 2>&1 && break; sleep 5; done
qm guest cmd "$VM_ID" ping >/dev/null 2>&1 || die "The VM did not answer via qemu-guest-agent within 5 min (console: qm terminal ${VM_ID})."
# First IPv4 of the VM, skipping loopback and Docker's bridges (docker0, br-…, veth…).
get_ip() {
  qm guest cmd "$VM_ID" network-get-interfaces 2>/dev/null | perl -MJSON::PP -0777 -ne '
    my $j = eval { decode_json($_) } or exit;
    for my $if (@$j) { next if $if->{name} =~ /^(lo|docker|br-|veth)/;
      for my $a (@{ $if->{"ip-addresses"} // [] }) {
        if ($a->{"ip-address-type"} eq "ipv4") { print $a->{"ip-address"}; exit } } }' || true
}
# The guest agent answers before DHCP has finished: wait up to a minute for the address.
IP=""
for _ in $(seq 12); do
  IP="$(get_ip)"
  [[ -n "$IP" ]] && break
  sleep 5
done
MAC="$(qm config "$VM_ID" | sed -n 's/^net0: [a-z0-9]*=\([0-9A-Fa-f:]*\).*/\1/p')"
msg_ok "VM is running${IP:+, IP ${IP}}${MAC:+, MAC ${MAC}}"

WHAT="Java, agent"
[[ "$TC_AGENT_DOCKER" == yes ]] && WHAT="Java, Docker, agent"
msg_info "Installing in the VM: ${WHAT} (usually 3–10 min); steps from the VM:"
STATUS="" SHOWN=0
show_progress() {
  local lines
  lines="$(guest_exec cat /var/log/teamcity-agent-progress.log 2>/dev/null || true)"
  [[ -n "$lines" ]] || return 0
  tail -n +$((SHOWN + 1)) <<<"$lines" | sed 's/^/      /'
  SHOWN="$(wc -l <<<"$lines")"
}
for _ in $(seq 360); do
  show_progress
  if guest_exec test -e /var/lib/teamcity-agent-firstboot.done >/dev/null; then STATUS=ok; break; fi
  if guest_exec test -e /var/lib/teamcity-agent-firstboot.failed >/dev/null; then STATUS=failed; break; fi
  sleep 10
done
show_progress
case "$STATUS" in
  ok) msg_ok "Agent ${TC_AGENT_NAME} installed and running" ;;
  failed)
    msg_error "Agent installation in the VM failed. Last log lines:"
    guest_exec tail -n 15 /var/log/teamcity-agent-install.log || true
    die "Retry after fixing: qm guest exec ${VM_ID} -- systemctl start teamcity-agent-firstboot"
    ;;
  *) die "Installation takes over 60 min. Check: qm guest exec ${VM_ID} -- journalctl -u teamcity-agent-firstboot --no-pager" ;;
esac

[[ -n "$IP" ]] || IP="$(get_ip)"
echo
msg_ok "Done. In TeamCity: Agents → Unauthorized → authorize ${TC_AGENT_NAME}"
if [[ "$VM_SSH_KEYS" != none && -n "$IP" ]]; then echo "    SSH: ssh debian@${IP}"; fi
echo "    Instructions: Proxmox → VM ${VM_ID} → Summary → Notes"
