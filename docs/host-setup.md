# Host Setup

Everything needed to go from a bare Proxmox VM to a running rootless Podman host, in install order.

- [Proxmox Setup](#proxmox-setup)
- [Debian Setup](#debian-setup)
- [Basic packages](#basic-packages)
- [Firewall](#firewall)
- [Static IP address](#static-ip-address)
- [Podman](#podman)
- [Git Deployment](#git-deployment)
- [Bitwarden CLI](#bitwarden-cli)
- [NAS media mounts (CIFS automount)](#nas-media-mounts-cifs-automount)
- [Cache disk (/srv/cache)](#cache-disk-srvcache)

For running services, see [services.md](services.md); for day-2 tasks, see [operations.md](operations.md).

## Proxmox Setup

### VM settings

Dump of the virtual machine config by using `qm config 102`:

```
agent: 1
bios: ovmf
boot: order=scsi0;ide2;net0
cores: 4
cpu: host
efidisk0: local-lvm:vm-<ID>-disk-0,efitype=4m,ms-cert=2023,pre-enrolled-keys=1,size=4M
hostpci0: <PCI-ID>,pcie=1
ide2: none,media=cdrom
machine: q35
memory: 8192
meta: creation-qemu=10.1.2,ctime=<TIMESTAMP>
name: Homebase
net0: virtio=<MAC-ADDRESS>,bridge=vmbr0,firewall=1
numa: 0
ostype: l26
rng0: source=/dev/urandom
scsi0: local-lvm:vm-<ID>-disk-1,iothread=1,size=128G,ssd=1
scsihw: virtio-scsi-single
smbios1: uuid=<UUID>
sockets: 1
tpmstate0: local-lvm:vm-<ID>-disk-2,size=4M,version=v2.0
vmgenid: <VMGENID>
```

### Intel AMT (host management)

The hypervisor (fafnir, `192.168.178.200`) has Intel AMT enabled on the
shared wired NIC: full web UI on `http://192.168.178.200:16992`
(`/logon.htm`, digest auth; AMT ≤ 11.0 — the 11.x reduced UI on :16994 does
not answer). Reachable from LAN workstations; **not** from the homebase VM
(probed 2026-12-01, see services.md "Hypervisor (Proxmox VE + AMT)").
Credentials: Bitwarden `amt-admin`. Homepage shows a link-only card; power
control/KVM live in the AMT web UI. MEbx (Ctrl-P at POST) manages AMT
settings; an ME firmware update can reset them.

### iGPU passthrough

**Requirements**
- IOMMU needs to be supported and enabled in BIOS/UEFI
  e.g. look for VT-d in BIOS settings for Intel CPUs

1. **Check if IOMMU is enabled** by running `dmesg | grep -e DMAR -e IOMMU` and there should be an output like `DMAR: IOMMU enabled`. If this is not the case add `intel_iommu=on iommu=pt` to the kernel parameters by editing `GRUB_CMDLINE_LINUX_DEFAULT` in `/etc/default/grub` so it looks like this `GRUB_CMDLINE_LINUX_DEFAULT="quiet intel_iommu=on iommu=pt"`. Then run `update-grub` to apply changes and reboot.

2. **Check IOMMU interrupt remapping is enabled** by running `dmesg | grep 'remapping'`, you should see `DMAR-IR: Enabled IRQ remapping in x2apic mode`

3. **Verify IOMMU isolation** by executing `pvesh get /nodes/fafnir/hardware/pci --pci-class-blacklist ""`

4. **Find graphics card driver** by `lspci -nnk` and look for the loaded kernel module of the graphics card. Currently we have `Kernel driver in use: i915`

5. **Blacklist the driver** by executing `echo "blacklist i915" >> /etc/modprobe.d/blacklist.conf` and update the initramfs `update-initramfs -u -k all` and reboot

**Guest firmware**
Inside the VM the passed-through GPU is driven by `i915`, which loads the non-free DMC/GUC firmware from the guest filesystem. Debian does not ship this on the installer images — install the package in the guest:

```bash
sudo apt install firmware-intel-graphics
```

Without it the load fails, e.g. `dmesg | grep i915` shows `Direct firmware load for i915/skl_dmc_ver1_27.bin failed with error -2`.

Reboot and verify:

```bash
dmesg | grep -i dmc
# expected: i915 0000:01:00.0: [drm] Finished loading DMC firmware i915/skl_dmc_ver1_27.bin (v1.27)
```

**noVNC**
Once the real graphics card has been forwarded, noVNC will not work due to the fact that the real graphics card is used. SSH and other remote desktop solutions will work without trouble.

**Resources**
- [Proxmox wiki: PCI Passthrough](https://pve.proxmox.com/wiki/PCI_Passthrough)
- [Proxmox wiki: PCI(e) Passthrough](<https://pve.proxmox.com/wiki/PCI(e)_Passthrough>)
- [Video walkthrough (YouTube)](https://www.youtube.com/watch?v=Pjjyuk4YU78)

## Debian Setup

### Install sudo

```bash
apt update
apt install sudo
usermod -aG sudo chef
```
logout and login to apply changes

### Qemu guest agent

```bash
apt update
apt install qemu-guest-agent
```
Enable the service

```bash
systemctl enable qemu-guest-agent
systemctl start qemu-guest-agent
```

## Basic packages

```bash
sudo apt update && sudo apt upgrade -y
sudo apt install -y \
  curl wget git tmux nvtop btop \
  ca-certificates gnupg lsb-release \
  jq unzip fastfetch \
  firmware-intel-graphics
```

### Base CLI & Developer Utilities

- **curl**  
    Command-line tool for transferring data over URLs; commonly used for API calls, web requests, and scripted downloads.
- **wget**  
    Non-interactive file downloader optimized for reliable and recursive downloads over HTTP/HTTPS/FTP.
- **git**  
    Distributed version control system for tracking source code changes and collaborating on software projects.
- **tmux**  
    Terminal multiplexer enabling multiple persistent terminal sessions, panes, and tabs within a single terminal.
- **fastfetch**  
    Actively maintained, high-performance successor to Neofetch that displays system information with an ASCII distribution logo.

### System & Resource Monitoring

- **btop**  
    Modern, high-performance system monitor with a rich TUI for CPU, memory, disk, network, and process inspection.
- **nvtop**  
    Interactive GPU monitoring tool (top-like) for NVIDIA/AMD/Intel GPUs, showing utilization, memory, and processes.

### Security, Trust & OS Metadata

- **ca-certificates**  
    System-wide collection of trusted Certificate Authority certificates required for TLS/HTTPS verification.
- **gnupg**  
    Cryptographic toolset implementing OpenPGP, used for signing, verification, and secure key management.
- **lsb-release**  
    Provides Linux distribution identification (name, version, codename) for scripts and installers.

### Data Processing & Archive Handling

- **jq**  
    Lightweight and powerful command-line processor for filtering, transforming, and querying JSON data.
- **unzip**  
    Utility for extracting ZIP archives, commonly for downloaded tools and build artifacts.

### Firmware

- **firmware-intel-graphics**  
    Non-free firmware for Intel graphics (DMC/GUC/HuC binaries for the `i915` driver), required by the passed-through iGPU — see [iGPU passthrough](#igpu-passthrough).

### fastfetch MOTD

Create a motd file for fastfetch, usually there is a `10-uname` file already in `update-motd.d` which can be deleted

```bash
echo -e '#!/bin/sh\n/usr/bin/fastfetch' | sudo tee /etc/update-motd.d/50-fastfetch >/dev/null && sudo chmod +x /etc/update-motd.d/50-fastfetch
```

Verify

```bash
run-parts /etc/update-motd.d/
```

### Enable linger

Allows a user's systemd user services to run without an active login session.
This is required when background tasks (e.g., rootless Podman containers, timers, daemons) must start at boot and keep running after logout.
This is also a prerequisite for the [podman-compose systemd units](services.md#autostart-podman-compose-systemd-units-shared-pattern).

**Enable:**
```bash
sudo loginctl enable-linger USERNAME
```

**Verify:**
```bash
loginctl show-user USERNAME | grep Linger
```

## Unattended security updates

Policy (user decision 2026-12-05): **security-only auto-apply, no auto-reboot.**
Debian security updates are ABI-stable and safe for the podman stack; feature/point
updates stay the manual monthly layer (see
[operations.md](operations.md) "OS (Debian) updates"). Kernel updates surface as
`apt_reboot_required` -> Telegram (the reboot is a human decision).

Source of truth: `host/apt/` (drop-ins) + `host/install-os-updates.sh` (installer).
Run on the server as `chef` (uses sudo):

```bash
cd ~/src/homebase/host && ./install-os-updates.sh
```

What it installs:

- `unattended-upgrades` with `50unattended-upgrades` **replaced** by the repo file
  (Debian-Security origins only, `Automatic-Reboot "false"`, kernel removal +
  autoclean so `/boot` cannot fill). Origins go in
  `Unattended-Upgrade::Origins-Pattern`, **not** `Allowed-Origins`: on trixie the
  security suite is `stable-security` while `${distro_codename}` expands to
  `trixie`, so the legacy `${distro_id}:${distro_codename}-security` entry
  fnmatches NOTHING — zero security updates applied, silently (verified
  2026-12-05 against the live matcher; the `origin=...` syntax inside
  `Allowed-Origins` crashes its `:`-splitting parser).
- `20auto-upgrades` — drives the root `apt-daily.timer` (daily cache refresh) and
  `apt-daily-upgrade.timer` (nightly security apply).
- `needrestart` in report-only mode (`$nrconf{restart} = 'l'`) — lists services
  needing a restart after apt, restarts nothing.

Verify (must list ONLY security-origin packages, and no reboot):

```bash
sudo unattended-upgrade --dry-run --debug | grep -iE 'allowed|whitelist'
systemctl list-timers apt-daily*.timer
```

Observability: `monitoring/export-apt-stats.sh` (textfile, every 6h) exposes
`apt_updates_available` / `apt_reboot_required` / cache freshness; alerts in
`monitoring/vmalert/rules/updates.yml`. Enable the timer after node-exporter runs:

```bash
cd ~/src/homebase/systemd && ./install-user-units.sh
systemctl --user enable --now apt-stats-export.timer
```

## Firewall

**ufw**
Don't use `ufw` as your firewall, as it interferes directly with podman networking and is a pain to work with since it doesn't support zones.

**Summary**
- **`firewalld` is first-class supported by Podman** and integrates directly with Podman's networking stack (`netavark`).
- **`ufw` works, but is not Podman-aware** and frequently blocks container traffic unless you add forwarding and bridge rules manually.
- If you want **predictable behavior, less firewall debugging, and future-proofing**, prefer **firewalld**.

Install `firewalld` via apt

```bash
sudo apt update && sudo apt install firewalld -y
sudo systemctl enable --now firewalld
```

Verify

```bash
sudo firewall-cmd --version
```

Ensure that `ssh` remains accessible

```bash
sudo firewall-cmd --add-service=ssh --permanent
sudo firewall-cmd --reload
```

Service-specific rules (Caddy ports, DNS) are listed in [services.md](services.md).

## Static IP address

Static IP address is set by **Fritzbox**.

## Podman

```bash
sudo apt install -y podman podman-compose
```

Setup the container registries in `/etc/containers/registries.conf`, otherwise you cannot pull from any public registry without stating the full URL.

```bash
unqualified-search-registries = [
  "docker.io",
  "quay.io"
]

[[registry]]
prefix = "docker.io"
location = "docker.io"

[[registry]]
prefix = "quay.io"
location = "quay.io"
```

Enable the rootless podman socket

```bash
systemctl --user enable --now podman.socket
systemctl --user status podman.socket
```

Only the **rootless** socket is needed — Homepage's container-stats integration and
Podman Desktop remote connections use it
(`${XDG_RUNTIME_DIR}/podman/podman.sock`, see `homepage/compose.yaml`). Do **not** enable the
rootful socket: it is unused by this stack and only widens the attack surface.

Allow low unprivileged ports for e.g. `caddy`, `adguard-home`. `ip_unprivileged_port_start`
is a **single global floor**: the `net.ipv4.` key governs IPv4 **and** IPv6 sockets, and there is
**no** `net.ipv6.ip_unprivileged_port_start` key on this kernel (verified 2026-12-04:
`/proc/sys/net/ipv6/ip_unprivileged_port_start` does not exist, and `sysctl` on it errors with
"cannot stat"). AdGuard binds `0.0.0.0:53` **and** `[::]:53` — the IPv4 setting covers both, so
the file holds only the IPv4 line.

```bash
printf 'net.ipv4.ip_unprivileged_port_start = 53\n' | \
  sudo tee /etc/sysctl.d/90-unprivileged-ports.conf
```
Reboot and verify:

```bash
sysctl net.ipv4.ip_unprivileged_port_start
# expected: 53
```

For everyday commands see the [Podman cheatsheet](podman.md).

## Git Deployment

Create a ssh key for read-only deployment access:

```bash
ssh-keygen -t ed25519
```

Print out the public key

```bash
cat /home/chef/.ssh/id_ed25519.pub
```

And add it to the github projects in `homebase` -> `Settings` -> `Deploy keys`. Make sure it is a read-only key, commits always happen from the developer workstation.

See also [GitHub Docs: Deploy keys](https://docs.github.com/en/authentication/connecting-to-github-with-ssh/managing-deploy-keys#deploy-keys)

## Bitwarden CLI

There is no native `bitwarden-cli` package in the default debian repos. Hence we use [WakeMeOps](https://docs.wakemeops.com/) as a source.

1. Add WakeMeOps repository

```bash
curl -sSL https://raw.githubusercontent.com/upciti/wakemeops/main/assets/install_repository | sudo bash
```

2. Install bitwarden-cli

```bash
sudo apt install bitwarden-cli
```

## NAS media mounts (CIFS automount)

Jellyfin's media lives on the TrueNAS box as two subfolders of the SMB share `share`
(`//truenas.local/share/Filme`, `//truenas.local/share/Serien`). They are mounted
**on demand** on the host via systemd automounts: mount on first access, host-side
copies unmount after 60 s idle. Container-triggered mounts persist for the
container's lifetime on kernel 6.12 (NAS power-management consequences + the
disk-spin-down strategy): [services.md](services.md)
"Jellyfin → Media volume (CIFS automount)".

### Packages

```bash
sudo apt install -y cifs-utils smbclient avahi-daemon libnss-mdns avahi-utils
```

### Name resolution: `truenas.local` via mDNS

The NAS announces itself via mDNS. `libnss-mdns` resolves `*.local` names through
`avahi-daemon`, which also caches announcements.

1. `/etc/nsswitch.conf` — change the `hosts:` line to:

```
hosts:          files mdns_minimal [NOTFOUND=return] dns
```

2. Enable avahi:

```bash
sudo systemctl enable --now avahi-daemon
```

3. **firewalld must allow mDNS** — the `public` zone does not by default: it drops the
   NAS's multicast announcements (UDP 5353), so passive discovery and cache refresh
   silently fail (no answer, no error):

```bash
sudo firewall-cmd --add-service=mdns --permanent
sudo firewall-cmd --reload
sudo firewall-cmd --list-services   # must include mdns
```

4. Verify (NAS online):

```bash
getent hosts truenas.local
avahi-resolve -n truenas.local
```

Fallback if TrueNAS ever stops announcing mDNS: swap the fstab sources to
`truenas.fritz.box` (resolves today, IPv6-only).

### Credentials

Bitwarden item **`TrueNAS SMB`** (Login type: login field = username, password field =
password). `jellyfin/provision-nas-credentials.sh` writes `/etc/samba/credentials.nas`
(root:root 0600). The script uses `sudo` → needs a tty, run it in an interactive
session (`ssh -t chef@192.168.178.249`):

```bash
cd ~/src/homebase/jellyfin && ./provision-nas-credentials.sh
```

### fstab + automount units

Append to `/etc/fstab` — **one line per share** (each source/mountpoint/options/freq/pass
tuple is a single fstab line):

```
//truenas.local/share/Filme  /srv/media/filme  cifs  credentials=/etc/samba/credentials.nas,ro,uid=1000,gid=1000,file_mode=0640,dir_mode=0750,noatime,iocharset=utf8,_netdev,noauto,nofail,x-systemd.automount,x-systemd.mount-timeout=30,x-systemd.idle-timeout=60  0  0
//truenas.local/share/Serien /srv/media/serien cifs  credentials=/etc/samba/credentials.nas,ro,uid=1000,gid=1000,file_mode=0640,dir_mode=0750,noatime,iocharset=utf8,_netdev,noauto,nofail,x-systemd.automount,x-systemd.mount-timeout=30,x-systemd.idle-timeout=60  0  0
```

- `uid=1000,gid=1000` — CIFS synthesizes ownership as `chef`; the rootless container's
  root maps to `chef` and reads.
- `ro` — defense-in-depth (Jellyfin never writes to the NAS).
- `noauto` + `x-systemd.automount` — mount on first access (autofs kernel upcall →
  systemd mounts; access from inside the container triggers it too).
- `nofail` + automount — boot and the jellyfin unit are never blocked by NAS availability.
- `x-systemd.mount-timeout=30` — bounded hang when the NAS is offline.
- `x-systemd.idle-timeout=60` — unmount 60 s after last access (host-side copy;
  open files, e.g. playback, keep the mount busy; the container's copy persists,
  see the services.md link above).
- `vers` omitted — kernel negotiates (Debian 13 default SMB2.1; TrueNAS min SMB2.0.2).
  Documented fallback: `vers=3.1.1`.

```bash
sudo mkdir -p /srv/media/filme /srv/media/serien
sudo systemctl daemon-reload
sudo systemctl start srv-media-filme.automount srv-media-serien.automount
```

Do **not** `systemctl enable` the automount units: they are generated from fstab by
`systemd-fstab-generator` and activated automatically at boot — the fstab entry *is* the
enablement. `enable` fails with `Unit /run/systemd/generator/srv-media-filme.automount is
transient or generated` (verified 2026-11-09). `start`/`stop`/`restart` on them work fine.

### Verify

```bash
ls /srv/media/filme | head           # triggers the mount
mount | grep cifs
stat -c '%u %g %a' /srv/media/filme  # 1000 1000 750 (same for serien)
sleep 65 && mount | grep cifs        # idle unmount
ls /srv/media/filme                  # remounts
# container-side trigger (production path): the kernel mounts in the
# container's namespace; with the rshared binds the mount is visible in
# the host mount table too. The container's copy persists (host expire
# only unmounts the host copy) — see services.md "Verified mount
# lifecycle":
podman exec jellyfin_jellyfin_1 ls /media/filme
podman exec jellyfin_jellyfin_1 grep -c cifs /proc/mounts   # 2
mount | grep -c cifs                                        # 2 (visible via rshared)
```

Troubleshooting (NAS offline, credential rotation, mDNS/firewalld):
[operations.md](operations.md) "NAS media mounts".

## Cache disk (/srv/cache)

A dedicated 118 GB SSD (`/dev/sdb` in the VM, added 2026-12-05) hosts
**rebuildable caches** for services, off the 128 G root volume: the navidrome
rclone VFS cache (20 G cap) and the jellyfin transcode temp. Doctrine:
**cache-class only** — irreplaceable data (BookOrbit postgres/app, HA config,
jellyfin config, stirling uploads) stays in the service checkouts on the root
disk, where the backup contract archives it.

### Provisioning (one-time, sudo)

```bash
sudo parted /dev/sdb -- mklabel gpt mkpart cache ext4 1MiB 100%
sudo mkfs.ext4 -L homebase-cache /dev/sdb1
# stable path — /dev/sdX names shuffle; use the by-id symlink (the ls -l
# target ends in the disk name, so grep finds it):
ls -l /dev/disk/by-id/ | grep -i sdb
sudo mkdir -p /srv/cache
```

Append to `/etc/fstab` — **one line**, the `<by-id>` path from the `ls` above:

```
/dev/disk/by-id/<by-id>  /srv/cache  ext4  defaults,nofail  0  2
```

- `nofail` — a cache-disk failure must never block boot.
- `0 2` — ext4 fsck pass, like the root fs.

```bash
sudo systemctl daemon-reload
sudo mount /srv/cache
sudo mkdir /srv/cache/navidrome /srv/cache/jellyfin
sudo chown chef:chef /srv/cache/navidrome /srv/cache/jellyfin
```

Per-service subdirs `/srv/cache/<service>`, owned by the writing container
user: rootless containers running as **root** map to host `chef` → plain
`chown chef` (navidrome's rclone, jellyfin); a future **uid-1000** service
needs `podman unshare chown 1000:1000 /srv/cache/<svc>` (the wanderer
ritual).

### Unit gating (required)

Podman **auto-creates missing bind sources**: with the cache disk offline
(`nofail`), a bare bind of `/srv/cache/<svc>` makes podman create the dir on
the **root FS** — the cache silently lands on the root disk. Gate every unit
that binds `/srv/cache`:

- navidrome: repo-tracked `systemd/user/podman-compose@navidrome.service.d/mounts.conf`
  (`RequiresMountsFor=/srv/cache`), symlinked by `systemd/install-user-units.sh`.
- jellyfin: extend the existing `~/.config/systemd/user/podman-compose@jellyfin.service.d/media-mounts.conf`
  to `RequiresMountsFor=/srv/media /srv/cache`, then `systemctl --user daemon-reload`.

Effect: cache disk offline → the units **do not start** (clean, visible
failure in `systemctl --user status`), no root-FS pollution.

### Enforcement + monitoring

Soft caps: each service self-limits (navidrome `--vfs-cache-max-size` 20 G
LRU; jellyfin transcodes are transient). ext4 **project quotas**
(`pquota` mount option + per-dir project ids) are the documented upgrade
path if a noisy neighbor appears. node-exporter exposes every filesystem, so
the generic disk-filling rule (`monitoring/vmalert/rules/resources.yml`,
`fstype=~"ext4|xfs|btrfs"`) covers `/srv/cache` automatically.

Disk-full runbook + failure modes: [operations.md](operations.md) "Cache disk".

## Proxmox host (fafnir) OS updates

fafnir (the Proxmox VE hypervisor, .200) is Debian too and gets the same
security-only, no-auto-reboot policy — plus the repo swap an unlicensed PVE
needs. Source of truth: `host/pve/` + the shared `host/apt/` drop-ins.

From the homebase VM (chef), copy the `host/` tree and run as root on fafnir.
`rm -rf` FIRST: scp into an existing directory NESTS the copy
(`/root/homebase-host/host/...`), and the re-run would then silently install
the stale first copy's drop-ins:

```bash
ssh root@fafnir 'rm -rf /root/homebase-host'
scp -r ~/src/homebase/host root@fafnir:/root/homebase-host
ssh root@fafnir 'bash /root/homebase-host/pve/install-fafnir-os-updates.sh'
```

What it installs:

- `pve-enterprise` repo disabled, `pve-no-subscription` enabled (unlicensed PVE).
- `unattended-upgrades`: Debian-Security origins ONLY — PVE repo packages
  (`pve-manager`, `pve-proxy`, Ceph) stay manual; a PVE update is a human call.
- `needrestart` report-only; root `apt-daily*` timers enabled.
- `fafnir-apt-stats.sh` + a systemd **system** timer (every 6h): fafnir has no
  scrape, so metrics ride the existing Influx push to the Caddy `:8428`
  write-only gate (firewalld source-restricted to .200) —
  `apt_updates_available{host="fafnir",component="security"|"main"|"pve"}`,
  `apt_reboot_required{host="fafnir"}`, cache freshness.

Verify:

```bash
ssh root@fafnir 'systemctl list-timers fafnir-apt-stats.timer apt-daily*.timer'
# metric lands in VM (from the server, via the bridge — hairpin to .249:8428 is
# firewalld-rejected):
podman run --rm --network caddy-proxy curl \
  'http://victoriametrics:8428/api/v1/export?match[]=apt_updates_available'
```

Kernel reboots of fafnir take **all VMs down** — the `AptRebootRequired` alert is
a scheduling prompt, never an action (docs/operations.md "OS (Debian) updates").
