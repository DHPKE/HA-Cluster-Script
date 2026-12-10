# Proxmox HA-Cluster Installer — Architecture & Decisions

Status: **Foundation (v0.4)** · Last updated: 2026-12-09

## 1. Goal (from the project brief)

One installer that:

1. Asks for the cluster shape (number of nodes) and the network design (VLANs, tunnels, dedicated NICs, bonds).
2. Takes N freshly installed Proxmox VE machines and configures them completely (names, IPs, networks).
3. Builds a Ceph storage cluster (hyper-converged).
4. Forms the Proxmox cluster and configures High Availability.
5. Prepares the usual guests: Ubuntu, Debian, Windows, Node-RED, …
6. Tunes for speed and reliability and keeps the cluster healthy afterwards.
7. Is clean, readable, idempotent and re-runnable.

## 2. Target platform (checked December 2026)

| Component | Version | Notes |
|---|---|---|
| Proxmox VE | **9.2** (May 2026) | Debian 13.5 "Trixie", kernel 7.0, QEMU 11.0 |
| Ceph | **Tentacle 20.2** (default), Squid 19.2 optional | selectable via `CEPH_VERSION` |
| Auto-install | `proxmox-auto-install-assistant` + `answer.toml` | official, ships since PVE 8.2 |
| SDN | VLAN, VXLAN, EVPN, Fabrics (OpenFabric/OSPF, **WireGuard** new in 9.2) | used for "tunnelled connections" |
| HA | ha-manager + HA rules, CRS scheduler, Dynamic Load Balancer (9.2), arm/disarm (9.2) | |

## 3. Key design decisions

### D1 — Starting point: fresh Proxmox nodes, configured remotely
**Given:** N bare-metal machines with a fresh, unconfigured Proxmox VE install. Each has
whatever hostname and IP the installer gave it (often all called `pve`). Everything else —
hostnames, IPs, networks, cluster, Ceph, HA — is done by this script.

The installer runs on an **admin machine** (laptop / jump host) and drives every node over SSH:

1. **bootstrap** — you type each node's current (install-time) IP; the script installs your SSH
   key (asks each root password once), checks the node is empty and unclustered, and reads its
   hardware: NICs (MAC, link, speed) and disks (which hold the OS, which are empty).
2. **wizard** suggests NIC roles and Ceph disks from that inventory; you confirm or change.
3. **network** moves each node from its install IP to its target management IP (rollback-protected).
4. **identity** renames each node (official "Renaming a PVE node" procedure for empty nodes) + reboot.
5. Then prepare → cluster → Ceph → HA → SDN → templates → operations.

An address resolver sends commands to the install IP until a node has moved, and to the target
IP afterwards (tracked in `state/`, so runs can resume).

The unattended bare-metal ISO path (`--stage iso`) stays available as an option for machines
that don't have Proxmox yet, but it is not part of the default run.

### D2 — Single source of truth: `cluster.conf`
The wizard asks questions and writes `cluster.conf`. Every stage only reads that file. You can
skip the wizard and edit the file directly, keep it in git, and re-run any stage. Plain
bash-sourceable format → no extra dependencies on a fresh node.

### D3 — Idempotent, resumable stages with dry-run
Each stage is a separate module (`stages/NN-name.sh`), checks state before changing anything, and
records completion in `state/`. `--dry-run` prints every command instead of running it.
`--stage ceph` runs just one stage; `--from ha` resumes.

### D4 — Safe network changes: preflight test, then rollback-protected move
1. **Preflight** (`--stage preflight`, also run automatically before any move; runs for real even
   with `--dry-run`): on every node, without touching its config, a temporary VLAN interface gets
   the future management IP with a source route via the new gateway. The test passes only if
   the gateway is seen on that VLAN (ARP) **and** the admin machine reaches the new IP and finds
   the same machine-id. It also checks nothing else already uses the IP. Separate messages for
   "VLAN not delivered to the port" and "VLAN works but the admin machine can't reach the subnet".
   All test changes are removed (plus a 5-minute self-destruct timer).
2. **Move**: config generated, diffed, syntax-checked on the node, applied with `ifreload -a`,
   protected by an **automatic rollback timer** (120 s).
3. **Path check**: corosync and Ceph between all node pairs, jumbo frames verified (`ping -M do`).

### D5 — Network layout: two NICs per node (baseline), one NIC with VLANs, extras optional
The wizard reads each node's NICs (current and maximum supported speed, link state) and picks
roles **per node**:

| NIC | Carries | Default |
|---|---|---|
| **LAN NIC** (the one holding the install IP) → bridge `vmbr0` | management, corosync link0 (own subnet), guest LANs / VLANs | MTU 1500 |
| **Fast NIC** (25/40/100G, fastest remaining) | Ceph (one network), live migration, corosync link1 | MTU 9000 |
| Extra NICs (optional) | dedicated guest bridges `vmbr1`, `vmbr2` … — or bonded with the LAN NIC | |
| **Single-NIC node** | everything on `vmbr0`, separated by VLAN tags | uplink MTU 9000, management VLAN 1500 |

* **Management lives in its own subnet on a management VLAN** (`MGMT_VLAN`, `vmbr0.<id>`, MTU 1500).
  The wizard always asks for it and detects today's delivery: if the install IP is already inside
  the management subnet on an untagged port, the VLAN arrives untagged (access/native) and the
  tag stays empty. Admin machine must sit in, or be routed to, the management VLAN.
* **VLAN option for the other roles:** `COROSYNC_VLAN`, `CEPH_VLAN` (+ `CEPH_CLUSTER_VLAN`).
  Empty = untagged. Heartbeat: tagged by default when management is tagged (it shares the LAN
  trunk). Ceph: untagged by default on the dedicated fast NIC; tagged by default only on
  single-NIC nodes.
* Preflight proves the management VLAN only; heartbeat/Ceph VLANs and jumbo frames are verified
  right after the move by the path check (nodes stay reachable; the run stops on failure).
* **Jumbo frames (MTU 9000)** on every Ceph path — confirmed available. Management stays 1500;
  VMs keep 1500 unless their NIC inherits the bridge MTU.
* **Corosync** gets two links on two different cables: link0 on the LAN NIC, link1 on the fast
  NIC. Single-NIC nodes get two subnets/VLANs on one cable (warned: no physical redundancy).
* **One Ceph network** by default (public = cluster). A separate replication subnet is optional.
* Guest VLANs are SDN VNets on the VLAN-aware `vmbr0`.
* Full-mesh cabling is not supported (it needs two Ceph ports per node).

### D6 — Ceph defaults
* **One OSD per node: the empty internal, non-OS disk.** The wizard picks it automatically when
  exactly one exists (USB/removable disks and OS disks are excluded); asks if there are several.
* Replicated pool, `size=3`, `min_size=2`, PG autoscaler on.
* MON + MGR on the first three nodes (five from 7 nodes up). MDS + CephFS optional (for ISOs/snippets).
* Capacity rule of thumb: with 3 nodes × 1 disk and 3 copies, **usable space ≈ one disk**
  (keep it under ~70 % full). If a node fails, data stays degraded (2 copies) until it returns —
  there is no 4th node to re-create the third copy on.

### D7 — HA defaults
* Minimum **3 nodes**. 2 nodes are only allowed with an external **QDevice** (asked by the wizard).
* Watchdog fencing (softdog unless IPMI watchdog is configured).
* `shutdown_policy=migrate`, CRS scheduler `static` + rebalance-on-start; Dynamic Load Balancer optional.
* All template-derived guests on Ceph get added to HA with sensible defaults.

### D8 — Guest templates
| Template | Source | Method |
|---|---|---|
| Ubuntu 24.04 LTS (26.04 optional) | official cloud image | cloud-init template |
| Debian 13 | official genericcloud image | cloud-init template |
| Windows 11 / Server 2025 | **ISO you provide** + VirtIO ISO | prepared VM shell (q35, OVMF, TPM 2.0, VirtIO), unattended answer optional |
| Windows 10 | **ISO you provide** | available as an opt-in profile only — see risk R1 |
| Node-RED | Debian 13 LXC | Node.js LTS + Node-RED as systemd service, HA-managed |

Templates use CPU type `x86-64-v2-AES` (or `v3` if all nodes support it) so live migration works
across mixed hardware.

### D9 — Operations ("keeps the cluster perfectly running")
* Scheduled `vzdump` backups (Proxmox Backup Server target recommended).
* Notification target (email / webhook) for backups, HA events, Ceph warnings.
* `pve-healthcheck` timer: quorum, Ceph health, HA state, clock skew, SMART, disk fill.
* Chrony on all nodes with the same NTP sources (Ceph is sensitive to clock skew).
* Ceph scrub windows outside business hours.

## 4. Stage overview

| Stage | Runs where | Does |
|---|---|---|
| `wizard` | admin box → nodes at install IP | SSH key, hardware inventory, questions → `cluster.conf` |
| `bootstrap` | nodes at install IP | key login, empty/unclustered check, inventory, OSD-disk sanity |
| `preflight` | nodes at install IP | non-destructive test of mgmt VLAN, gateway and reachability of every new IP |
| `network` | install IP → target IP | LAN bridge, fast Ceph NIC, VLANs, extra bridges; syntax check on node; moves mgmt IP; auto-rollback |
| `identity` | every node | hostname/FQDN, /etc/hosts, mail name, RRD data, reboot, new node cert |
| `prepare` | every node | repos, updates, packages, chrony, sysctl, watchdog, SSH trust |
| `cluster` | node1 → others | `pvecm create` with two corosync links, join others, QDevice |
| `ceph` | all | install, init, MON/MGR, OSDs (boot disks refused), pools, RBD + CephFS |
| `ha` | cluster | fencing, datacenter options, CRS, migration network |
| `sdn` | cluster | VLAN/VXLAN zones, WireGuard fabric for tunnels |
| `templates` | node1 | cloud images, Windows shells, Node-RED LXC |
| `ops` | cluster | backups, healthcheck timer |
| `iso` *(optional)* | admin box | unattended install ISOs for machines without Proxmox |

## 5. Risks & constraints

* **R1 — Windows 10 is end of support.** Mainstream support ended 14 Oct 2025; the consumer ESU
  year ran out in Oct 2026. Kept as opt-in only; Windows 11 / Server 2025 are the defaults.
* **R2 — Windows ISOs can't be downloaded automatically** (licensing). The user supplies them.
* **R3 — Subscription repos.** Default is the `no-subscription` repo; enterprise repo used
  automatically if a key is provided.
* **R4 — Ceph NIC speed.** 25G+ is the target; the wizard warns below 25G or when the link is down.
* **R5 — NIC names can change** after kernel/firmware updates. Recommended: pin names on each
  node right after install (`pve-network-interface-pinning generate`, PVE 9) and use the pinned
  names in `cluster.conf`. Planned as an automatic step after the lab test.
* **R6 — Exact CLI flags** for PVE 9.2 features (HA rules, Dynamic Load Balancer, WireGuard fabric)
  must be verified on a lab cluster before production use; those spots are marked `VERIFY:` in code.
* **R7 — Moving the management IP** needs the switch to deliver the management VLAN and the admin
  machine to reach that subnet. Preflight proves both per node before anything changes; the
  rollback timer remains as second safety net.
* **R8 — Disk safety.** OSD creation refuses any disk that is part of ZFS `rpool`, LVM VG `pve`,
  mounted or swap. Disks with old partitions are only wiped with `OSD_FORCE_ZAP=yes`.

## 6. Open questions for the owner

1. ~~Starting point~~ — answered: N fresh, unconfigured PVE installs; the script does everything else.
2. ~~Storage network~~ — answered: one fast NIC per node (25/40/100G) for Ceph, one NIC for LAN; one NIC = VLANs.
3. ~~Jumbo frames~~ — answered: MTU 9000 available.
4. ~~Management network~~ — answered: own subnet on a management VLAN.
5. Existing VLAN IDs / subnets, gateway, DNS, NTP, domain name?
6. "Tunnelled connections": site-to-site between locations, or overlay between nodes? (→ WireGuard fabric vs. VXLAN/EVPN)
7. Backup target: Proxmox Backup Server available?
8. Subscription keys available?
9. Windows: which editions, and do you need Windows 10 at all?

## 7. Roadmap

1. **v0.1** — foundation: structure, config schema, wizard, all stage skeletons with core logic, dry-run.
   **v0.2** — starts from fresh PVE nodes: bootstrap + hardware discovery, IP move, rename, disk safety.
   **v0.3** — role-based networking (LAN + fast Ceph NIC / single NIC + VLANs / extra bridges), one OSD per node.
   **v0.4 (now)** — management VLAN + subnet, non-destructive preflight test, jumbo frames everywhere.
2. **next** — lab test on 3 nested-virtualisation nodes; resolve all `VERIFY:` markers.
3. **v0.5** — Windows unattended install (autounattend + VirtIO drivers + sysprep), PBS integration.
4. **v0.6** — day-2: rolling updates (`--stage update` with HA disarm/maintenance mode), add/remove node.
5. **v1.0** — tested on real hardware, documented runbook.
