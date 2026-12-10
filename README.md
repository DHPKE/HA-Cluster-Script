# Proxmox VE HA-Cluster Installer

Freshly installed Proxmox VE nodes → names & IPs → network → cluster → Ceph → HA → SDN →
ready-to-clone templates → monitoring. One config file, resumable stages, dry-run everything.

> Status: **v0.4.1.** Core logic in place; spots marked `VERIFY:` must be tested on a lab
> cluster before production. See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Starting point

N machines with a **fresh Proxmox VE 9.x install** and nothing else configured — whatever
hostname/IP the installer gave them is fine. You need each node's current IP and root password.
Admin machine: Linux (bash 4+). macOS only with Homebrew bash + coreutils.

Hardware: 3+ nodes (2 + external QDevice minimum). Per node: one OS disk + one empty internal
disk for Ceph; baseline two NICs — one LAN NIC (management, cluster, guest VLANs) and one fast
NIC (25/40/100G) for Ceph. Single-NIC nodes work too: networks are separated by VLANs. Run the installer from a Linux admin machine
that can reach both the current IPs and the management VLAN/subnet (be in it, or routed to it).
Switch: LAN ports as trunks carrying the management VLAN (and heartbeat/guest VLANs);
fast-NIC ports with jumbo frames (MTU 9000).

Every wizard answer can be preseeded for unattended runs: `WIZ_MGMT_VLAN=10 WIZ_MGMT_CIDR=…`.

## Quick start

```bash
./install.sh --stage deps     # install missing tools on this admin machine (asks first)
./install.sh --stage wizard   # enter node IPs + root passwords once; it reads the hardware
                              # and asks about names, networks, NIC roles, Ceph disks, templates
./install.sh --stage preflight --dry-run   # real, harmless test: does the mgmt VLAN reach every
                                          # node, and can this machine reach the new IPs?
./install.sh --dry-run        # see every command and which IP it goes to
./install.sh                  # bootstrap → network → identity → prepare → cluster → ceph → ha → sdn → templates → ops
```

Resume or repeat: `./install.sh --from ceph`, `./install.sh --stage templates --force`.
No Proxmox on the machines yet? `./install.sh --stage iso` builds unattended install ISOs.

## Layout

```
install.sh              orchestrator (stage runner, flags, state)
config/                 cluster.conf (yours) + cluster.conf.example
lib/common.sh           logging, dry-run, SSH helpers, state
lib/config.sh           config loading, validation, per-node accessors
lib/deps.sh             dependency check/install for the admin machine
lib/remote.sh           helpers run on nodes (inventory, boot-disk detection)
lib/wizard.sh           interactive questionnaire driven by discovered hardware
stages/NN-*.sh          one file per stage, each idempotent (opt-iso.sh = optional)
tools/healthcheck.sh    cluster health check (installed on nodes with a timer)
docs/ARCHITECTURE.md    design decisions, network layout, risks, roadmap
out/  logs/  state/     generated files, logs, completed-stage markers
```

## Stages

| Stage | What it does |
|---|---|
| `wizard` | connects to the nodes, shows NICs/disks, asks names, IPs, VLANs, roles, Ceph disks |
| `bootstrap` | SSH key, checks nodes are fresh and empty, hardware inventory |
| `preflight` | tests the management VLAN/subnet on every node without changing anything |
| `network` | LAN bridge `vmbr0`, fast Ceph NIC, optional VLAN per role, extra bridges; moves node to its target IP, **auto-rollback** |
| `identity` | sets the final hostname per Proxmox's rename procedure, reboots, renews node cert |
| `prepare` | repos, updates, chrony, /etc/hosts, sysctl, watchdog, SSH trust |
| `cluster` | `pvecm create/add` with 2 corosync links, QDevice if needed |
| `ceph` | MON/MGR, one OSD per node (OS/USB disks refused), RBD pool 3/2, CephFS, scrub window, memory tuning |
| `ha` | fencing, shutdown policy, CRS scheduler, migration network |
| `sdn` | VLAN VNets, VXLAN overlay, (WireGuard fabric — PVE 9.2) |
| `templates` | Ubuntu/Debian cloud-init, Windows VM shells, Node-RED LXC (HA) |
| `ops` | backup job, health-check timer with change-only e-mail alerts |
