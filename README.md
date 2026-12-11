# TeamCity + PostgreSQL and build agents on Proxmox (community-scripts style)

Scripts in the style of [community-scripts/ProxmoxVE](https://github.com/community-scripts/ProxmoxVE): a TeamCity
server with PostgreSQL in an LXC container, and runners (build agents) in containers or virtual machines.

```
install/
  teamcity/    teamcity.sh                 Proxmox host → container with TeamCity server and PostgreSQL
               teamcity-install.sh         in the container / VM: Java 21, PostgreSQL, TeamCity Server
  runner-ct/   teamcity-agent.sh           Proxmox host → container with a runner (no Docker)
               teamcity-agent-install.sh   in the container / VM: JDK 21, git, optional Docker, agent from the server
  runner-vm/   teamcity-agent-vm.sh        Proxmox host → VM (Debian 13, cloud-init) with a runner and Docker
update/
  teamcity/    teamcity-update.sh          TeamCity Server update
  runner-ct/   teamcity-agent-update.sh    system update of a runner container (+ memory limit)
  runner-vm/   teamcity-agent-update.sh    system update of a runner VM
```

- `install/teamcity` and `install/runner-ct` create the container with the community-scripts engine (menu, network,
  resources; fetched from `github.com/community-scripts/core`) and run the installer from this repository in it.
- `install/runner-vm` is standalone (questions in the terminal, summary, confirmation).
- The `*-install.sh` installers also work on their own, on Debian 12/13 or Ubuntu 24.04 with systemd.
- The `update/` scripts run **on the host with a container / VM ID** (they copy themselves into it and run there)
  or without an ID inside the machine. They stay there as `/usr/local/sbin/…`, in containers also as `update`.
- Containers and VMs get Proxmox notes (Summary → Notes): address, how to update, how to add a runner,
  where logs and data are. They are written at creation (the version in them is the installed one) and can be edited.

All commands below run **on the Proxmox host as root** (node Shell or SSH). From a clone of the repository they
work the same way: `bash install/teamcity/teamcity.sh` instead of `bash -c "$(curl …)"`.

## TeamCity server

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/install/teamcity/teamcity.sh)"
```

Defaults: Debian 13, unprivileged, 4 CPU, 4 GB RAM, 40 GB disk (TeamCity takes about 3 GB, the rest is for data
and artifacts). Advanced mode lets you change them.

Options (environment variables before `bash -c`):

| Variable | Default | Meaning |
|---|---|---|
| `TC_VERSION` | latest (data.services.jetbrains.com) | TeamCity version |
| `TC_PORT` | `8111` | server port (`conf/server.xml`) |
| `TC_AGENT` | `no` | local build agent on the same host (for testing; runners usually run separately) |
| `TC_MEM` | half of RAM, 1 to 4 GB | server `-Xmx` |

Without Proxmox (VM, existing container), in that machine as root:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/install/teamcity/teamcity-install.sh)"
```

The installer can be run again: it neither downloads nor updates an installed TeamCity (that is what
`teamcity-update` is for), keeps the database password, the server port and memory (unless `TC_PORT` / `TC_MEM`
is given), and restarts the server only when its configuration changed. The local agent (`TC_AGENT=yes`) can only
be added at the first installation; later use `install/runner-ct/teamcity-agent-install.sh` with
`TC_SERVER_URL=http://127.0.0.1:8111`.

### First start

1. Open `http://<IP>:8111` **right after the installation**: whoever opens it first accepts the license and creates the admin.
2. Accept the JetBrains license and create the administrator account.
3. Add runners (below).

Super user token (the page asks for it e.g. during an upgrade that changes the database):

```bash
grep 'Super user authentication token' /opt/teamcity/logs/teamcity-server.log | tail -n 1
```

### Where things are

| | |
|---|---|
| `/opt/teamcity` | TeamCity Server (owned by `teamcity`, needed for upgrades from the web UI) |
| `/var/lib/teamcity` | data directory (`TEAMCITY_DATA_PATH`), `config/database.properties` (600) |
| `/var/lib/teamcity/lib/jdbc/postgresql.jar` | link to the driver from the `libpostgresql-jdbc-java` package (updated by apt) |
| `/etc/default/teamcity` | `JAVA_HOME`, `TEAMCITY_DATA_PATH`, `TEAMCITY_SERVER_MEM_OPTS` |
| `/root/teamcity.creds` | password of the `teamcity` database user (600) |
| `/usr/local/sbin/teamcity-update` | server update (`update/teamcity/teamcity-update.sh`) |
| services | `teamcity`, `postgresql` (and `teamcity-agent` with `TC_AGENT=yes`) |

- Database: PostgreSQL from Debian (13: version 17), database `teamcity`, UTF8, collation `C.UTF-8`, listening on
  localhost only. TeamCity creates the schema on first start (it skips the database setup screen because
  `database.properties` is already there).
- Java: OpenJDK 21 from the distribution repository; on Debian 12 Eclipse Temurin 21 from the Adoptium repository.
- The TeamCity archive is verified with the SHA-256 checksum published by JetBrains.

### Updating the server

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/update/teamcity/teamcity-update.sh)" _ <CTID>
```

or in the container: `update`. A specific version: `TC_VERSION=2026.3` before the command (it never installs an
older version than the current one). The script recognizes the installed version by its build number (the
`/opt/teamcity/BUILD_*` file), so it works correctly after an upgrade from the web UI too; without that file it uses
`/root/.teamcity_version`. It downloads the new version, verifies SHA-256, carries over the port from `server.xml`
and `conf/teamcity-startup.properties` (if that fails, it stops before touching anything), only then stops the
services, moves the old version to `/opt/teamcity.old` and starts the services.
Runners fetch the new agent version from the server on their own.

Before a major upgrade take a snapshot (`pct snapshot <CTID> before-upgrade`) or a backup
(`/var/lib/teamcity` + `pg_dump teamcity`). The built-in upgrade from the web UI (Administration → Updates) works too.

`update` in the container is replaced with a local script, because the standard community-scripts one would fetch
a script from their repository, where it does not exist.

## Runners (build agents)

The server must be running and have the **license accepted** (the runner downloads the agent from the server:
`/update/buildAgentFull.zip`). The runner connects to the server on its own (polling); the server does not need
access to the runner. After installation, in TeamCity: **Agents → Unauthorized → Authorize**, and optionally assign
the runner to a pool.

Which one to choose:
- **container (`runner-ct`)** – lightweight, for builds without Docker;
- **VM (`runner-vm`)** – for builds with Docker: its own kernel (the `docker` group is root on the runner machine,
  and LXC shares the kernel with Proxmox), Docker without LXC limitations (`--privileged`, multi-arch builds),
  and Java sees the right amount of RAM.

### Runner in a different network than the server (e.g. a separate VLAN with DHCP addresses)

The runner needs a connection to the server (`TC_SERVER_URL`, e.g. `192.0.2.10:8111`). Without one, the installer
**waits up to 30 minutes** and prints the machine's IP and MAC address, e.g.:

```
… Waiting up to 30 min for http://192.0.2.10:8111 – allow this machine (IP 198.51.100.57, MAC bc:24:11:…) in the firewall
```

Meanwhile, on the router / firewall: give this client a fixed DHCP address (fixed IP / reservation – the machine
itself stays on DHCP) and add it to the address group allowed by a rule to the TeamCity server (TCP 8111; the rule
before the one blocking traffic between networks). The installation continues on its own once the connection works.
Nothing needs to be opened in the other direction: the runner connects to the server, not the other way round.

### Runner in a container

```bash
TC_SERVER_URL=http://192.0.2.10:8111 \
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/install/runner-ct/teamcity-agent.sh)"
```

| Variable | Default | Meaning |
|---|---|---|
| `TC_SERVER_URL` | (asks) | server address, `http(s)://host[:port]` |
| `TC_AGENT_NAME` | (asks; Enter = hostname) | agent name in TeamCity (must be unique) |
| `TC_AGENT_DOCKER` | `no` | `yes` = Docker (`docker.io`) and the agent in the `docker` group (a VM is better) |

- Default container: Debian 13, unprivileged, 4 CPU, 4 GB RAM, 30 GB disk (checkouts, caches).
- The agent runs as `teamcity-agent` from `/opt/teamcity-agent`, with JDK 21 (OpenJDK or Temurin) and `git`.
- **Memory in LXC:** Java sees the RAM of the whole host (in TeamCity `teamcity.agent.hardware.memorySizeMb`), so
  a build without `-Xmx` would get 1/4 of the host RAM and die from OOM. The installer sets `MemoryMax` on the agent
  service to the container RAM − 256 MB (`/usr/local/sbin/teamcity-agent-memlimit`); Java in builds then sizes its
  memory from this limit. After changing the container RAM, run the update (below) – it refreshes the limit.

Another machine (without Proxmox), in it as root:

```bash
TC_SERVER_URL=http://192.0.2.10:8111 \
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/install/runner-ct/teamcity-agent-install.sh)"
```

Update (system packages and the memory limit; the agent updates itself from the server). Runners installed with an
older version of these scripts have a `Type=forking` service, under which systemd stops the agent during its
self-upgrade. The update (here and in the VM) switches it to the unit recommended by JetBrains
(`Type=oneshot`, `RemainAfterExit=yes`) and then asks for `systemctl restart teamcity-agent` when no build is
running:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/update/runner-ct/teamcity-agent-update.sh)" _ <CTID>
```

or `update` in the container.

### Runner in a virtual machine (with Docker)

```bash
TC_SERVER_URL=http://192.0.2.10:8111 \
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/install/runner-vm/teamcity-agent-vm.sh)"
```

The script asks for the settings (Enter = default), shows a summary and asks for confirmation. Then it:

1. downloads the Debian 13 genericcloud image (verifies SHA-512, keeps it in `/var/cache/teamcity-agent-vm`),
2. adds `qemu-guest-agent`, the agent installer and the update script to the image (`virt-customize`; on first use
   it installs `libguestfs-tools` on the host),
3. creates a VM with cloud-init: user `debian`, **SSH key login only** (there is no password),
4. starts the VM; on first boot the `teamcity-agent-firstboot` service installs the agent (with Docker),
5. waits for the installation to finish (via qemu-guest-agent) and prints the IP.

If the Proxmox host itself cannot connect to the server (e.g. the VM is in a different VLAN than the management
network), the script only warns, because what matters is connectivity from the VM's network. If an error interrupts
creating the VM (step 3), the script removes the incomplete machine.

| Variable | Default | Meaning |
|---|---|---|
| `TC_SERVER_URL` | (asks) | server address |
| `VM_NAME` | `teamcity-agent` | VM name and hostname |
| `TC_AGENT_NAME` | VM name | agent name in TeamCity |
| `TC_AGENT_DOCKER` | `yes` | Docker for builds |
| `VM_ID` | next free | VM ID |
| `VM_CORES` / `VM_RAM` / `VM_DISK` | `4` / `8192` MB / `60` GB | resources |
| `VM_STORAGE` | first local storage for VM disks | where the disk goes (network ones, e.g. NFS, at the end of the list) |
| `VM_BRIDGE` / `VM_VLAN` | `vmbr0` / `none` | network (e.g. a VLAN for CI) |
| `VM_IP` / `VM_GW` / `VM_DNS` | `dhcp` | or a static address, e.g. `198.51.100.201/24`, gateway and DNS (default: the gateway) |
| `VM_SSH_KEYS` | the host's `/root/.ssh/authorized_keys` | keys for `debian`; `none` = no SSH |
| `VM_YES` | – | `1` = no confirmation question |
| `TC_AGENT_INSTALLER` / `TC_AGENT_UPDATER` | from the repository | custom paths to the installer / update script |

The image gets `install/runner-ct/teamcity-agent-install.sh` (the same installer as in the container) and
`update/runner-vm/teamcity-agent-update.sh` – from a clone of the repository, the script's directory or the
repository. The VM does not download them itself.

What the VM needs in its network on first boot and later:
- the TeamCity server (`TC_SERVER_URL`, e.g. `192.0.2.10:8111`) – downloading the agent and a permanent connection,
- DNS and Debian mirrors (`deb.debian.org`, `security.debian.org`) – Java, git, Docker,
- whatever the builds need (git server, package and image registries).

The script on the host shows the installation steps from the VM (including the message about waiting for access to
the server, with IP and MAC). If the installation fails, it shows the end of the log; after fixing the problem:
`qm guest exec <VMID> -- systemctl start teamcity-agent-firstboot` (or restart the VM – the installation runs again
at boot until it succeeds).

Without SSH you can reach the VM from the host: `qm guest exec <VMID> -- <command>`.
Installation log in the VM: `journalctl -u teamcity-agent-firstboot`, `/var/log/teamcity-agent-install.log`.

Update (system packages including Docker; the agent updates itself from the server; output when finished):

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/KamelaJda/teamcity-lxc/main/update/runner-vm/teamcity-agent-update.sh)" _ <VMID>
```

or in the VM as root: `teamcity-agent-update`.

## License

[MIT](LICENSE)
