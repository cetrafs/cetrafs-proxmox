# pve-storage-cetrafs

Proxmox VE storage plugin for [cetrafs](../cetrafs), the clustered shared-disk
filesystem. It adds a `cetrafs` storage type: every node mounts the same
shared LUN with `mount -t cetrafs` and PVE uses it as **shared** directory
storage (VM images, container volumes, ISOs, templates, backups).

## Layout

```
src/PVE/Storage/Custom/CetraFSPlugin.pm   the plugin (installed to /usr/share/perl5/PVE/Storage/Custom/)
ui/                                       optional web UI integration (package pve-storage-cetrafs-ui)
t/                                        tests (run with `make test`, needs a PVE host / libpve-storage-perl)
debian/                                   packaging for pve-storage-cetrafs and pve-storage-cetrafs-ui
```

PVE loads every module under `PVE/Storage/Custom/` at startup. The package
fires the `pve-api-updates` trigger so pve-manager restarts pvedaemon,
pveproxy, pvestatd and pvescheduler after install or upgrade.

## Build

```sh
apt install build-essential debhelper devscripts
make test
make deb          # -> dist/pve-storage-cetrafs_<version>_all.deb
                  #    dist/pve-storage-cetrafs-ui_<version>_all.deb
```

## Releasing

Releases are built by GitHub Actions (`.github/workflows/release.yml`) when a
version tag is pushed to the GitHub remote:

```sh
# 1. new debian/changelog entry, e.g. 0.1.4, committed
# 2. test locally, on a Proxmox VE host
make test
# 3. tag it with exactly the changelog version and push the tag
git tag 0.1.4
git push gh master 0.1.4
```

The workflow does not run the tests: it builds the package in a plain Debian
13 container with the `nocheck` build profile, and publishes a GitHub release
named after the tag with the `.deb` and the changelog entry as notes. It fails if the tag does not match
`debian/changelog`. Re-running it (or "Run workflow" with an existing tag)
replaces that tag's release.

## Usage: cetrafs over iSCSI

All nodes see the same iSCSI LUN. PVE's built-in `iscsi` storage logs every
node in to the target; the `cetrafs` storage references one of its LUNs as
`base` (the same pattern as LVM over iSCSI) and mounts it on each node. PVE
activates the iSCSI storage automatically before mounting.

**One iSCSI storage per target, one cetrafs storage per LUN.** The `iscsi`
storage logs in to the whole target, and every LUN the target exports shows
up as one of its volumes. A cetrafs volume lives on exactly one LUN, so each
LUN you want to use gets its own `cetrafs` storage (its own filesystem, mount
point and `mkfs.cetra`). A target with a single LUN is just the simplest
case; see "Several LUNs on one target" below for more.

The examples use portal `192.168.1.10`, target `iqn.2026-10.example:san`,
iSCSI storage `san-iscsi` and cetrafs storage `san1`. Replace them.

### 1. Install on every node

```sh
apt install cetrafs-dkms cetrafs-tools open-iscsi
dpkg -i pve-storage-cetrafs_<version>_all.deb
```

Install on **all** nodes before adding the storage: a node without the plugin
cannot use (or even parse) the `cetrafs` entry in `/etc/pve/storage.cfg`.

Optionally also install the web UI integration (see "Web UI" below):

```sh
dpkg -i pve-storage-cetrafs-ui_<version>_all.deb
```

### 2. Add the iSCSI storage (once, from any node)

Discover the targets the portal offers:

```sh
pvesm scan iscsi 192.168.1.10
# iqn.2026-10.example:san        192.168.1.10:3260
# iqn.2026-10.example:other      192.168.1.10:3260
```

Pick the target that exports the LUN(s) for cetrafs and use its IQN as
`--target` below. (`iscsiadm -m discovery -t sendtargets -p 192.168.1.10`
gives the same list; a portal on a non-default port is `<ip>:<port>`.)

If the target only accepts listed initiators, allow every node's initiator
name (`cat /etc/iscsi/initiatorname.iscsi`) on the storage side first. PVE's
iSCSI storage has no CHAP option: if the target requires CHAP, set
`node.session.auth.*` in `/etc/iscsi/iscsid.conf` on every node.

```sh
pvesm add iscsi san-iscsi \
    --portal 192.168.1.10 \
    --target iqn.2026-10.example:san \
    --content none
```

`--content none` keeps the raw LUN from being offered as a VM disk. This
step can also be done in the web UI (Datacenter → Storage → Add → iSCSI,
untick "Use LUNs directly").

List the LUNs the target exports. There is one line per LUN:

```sh
pvesm list san-iscsi
# Volid                               Format  Type    Size
# san-iscsi:0.0.1.scsi-36001405abc... raw     images  ...
```

The volume id is `<iscsi storage>:<channel>.<id>.<lun>.<device id>`: the
third number is the LUN number and `scsi-3...` is the LUN's WWID. Always
refer to LUNs by volume id or WWID, never by `/dev/sdX`, whose names can
swap between boots.

To see which LUN is which (number, size, local device):

```sh
iscsiadm -m session -P 3 | grep -E 'Lun:|Attached scsi disk'
#   scsi8 Channel 00 Id 0 Lun: 1
#       Attached scsi disk sdd    State: running
lsblk -o NAME,SIZE,WWN /dev/sdd
ls -l /dev/disk/by-id/scsi-36001405abc...    # -> ../../sdd
```

Two devices with **different** WWIDs are two LUNs. The **same** WWID on two
devices (usually through two portals) is one LUN seen over two paths: that
is multipath, see "Without the iSCSI storage" below.

Steps 3 to 5 are per LUN: repeat them for each LUN you want to use.

### 3. Check the LUN supports clustering (once)

cetrafs needs atomic SCSI COMPARE AND WRITE to be shared by several nodes:

```sh
DEV=/dev/disk/by-id/scsi-36001405abc...
modprobe cetrafs caw_probe=$DEV
dmesg | tail          # need: max_caw_blocks=N with N >= 1
```

`max_caw_blocks=0` means the LUN can only ever be mounted by one node.

### 4. Format the LUN (once, from ONE node)

```sh
mkfs.cetra $DEV
```

This destroys whatever is on the LUN. Do it before adding the storage, with
the LUN mounted nowhere (mkfs refuses a volume a live peer has mounted). See
`docs/OPERATIONS.md` in cetrafs for the `mkfs.cetra` options.

### 5. Add the cetrafs storage (once, from any node)

```sh
pvesm add cetrafs san1 \
    --base san-iscsi:0.0.1.scsi-36001405abc... \
    --path /mnt/pve/san1 \
    --content images,rootdir,iso,vztmpl,backup
```

- `--base` — the LUN volume id from step 2.
- `--path` — the mount point, the same on every node. Optional (defaults to
  `/mnt/pve/<storeid>`) and created if missing. It cannot be changed later
  without removing and re-adding the storage.
- `--options` — optional extra mount options for `mount -t cetrafs -o ...`.
  The plugin **always** adds `nofilelock`, which live migration needs (the
  target opens the image while the source still has it open; without it the
  open fails with `Text file busy`). PVE and qemu keep two nodes from running
  the same guest. `nofilelock` also disables the cetrafs online defragmenter;
  see "The `nofilelock` option" in cetrafs `docs/OPERATIONS.md`.
- `--nodes` — optional, restrict the storage to some nodes.

Add the storage **once**, on one node: `/etc/pve/storage.cfg` is cluster-wide,
so every node already has it (running `pvesm add` again elsewhere fails with
`storage ID '...' already defined`). Nothing has to be run on the other nodes.

The storage is always marked shared, so migration does not copy its disks.
Each node mounts it automatically: pvestatd activates every enabled storage
when it polls (about every 10 s), and any guest start does too.

Resulting `/etc/pve/storage.cfg`:

```
iscsi: san-iscsi
	portal 192.168.1.10
	target iqn.2026-10.example:san
	content none

cetrafs: san1
	path /mnt/pve/san1
	base san-iscsi:0.0.1.scsi-36001405abc...
	content images,rootdir,iso,vztmpl,backup
```

### Several LUNs on one target

Example: a target exporting LUN 1 and LUN 2.

```sh
pvesm list san-iscsi
# san-iscsi:0.0.1.scsi-36001405000000000000000000000a001   raw  images  ...
# san-iscsi:0.0.2.scsi-36001405000000000000000000000a002   raw  images  ...
```

Format each LUN you will use (step 4), then add one cetrafs storage per LUN,
each with its own mount point:

```sh
pvesm add cetrafs san1 \
    --base san-iscsi:0.0.1.scsi-36001405000000000000000000000a001 \
    --path /mnt/pve/san1 --content images,rootdir

pvesm add cetrafs san2 \
    --base san-iscsi:0.0.2.scsi-36001405000000000000000000000a002 \
    --path /mnt/pve/san2 --content images,rootdir
```

```
iscsi: san-iscsi
	portal 192.168.1.10
	target iqn.2026-10.example:san
	content none

cetrafs: san1
	path /mnt/pve/san1
	base san-iscsi:0.0.1.scsi-36001405000000000000000000000a001
	content images,rootdir

cetrafs: san2
	path /mnt/pve/san2
	base san-iscsi:0.0.2.scsi-36001405000000000000000000000a002
	content images,rootdir
```

- The two storages are independent filesystems: separate free space,
  separate mounts, and disabling or removing one does not affect the other.
  One cetrafs storage cannot span several LUNs.
- They share the one iSCSI storage and session; activating the second finds
  the target already logged in.
- A LUN you do not add as a cetrafs storage is left alone. With
  `--content none` on the iSCSI storage PVE never offers it as a VM disk.
  Do not use it for anything else that would write to it from several nodes.
- Each storage may use different `--options` (`nofilelock` is always on).

### 6. Verify (on each node)

```sh
pvesm status --storage san1        # active
findmnt /mnt/pve/san1              # FSTYPE cetrafs, SOURCE the iSCSI LUN
iscsiadm -m session                # logged in to the target
```

The storage is mounted again automatically after a reboot: pvestatd
activates it at startup (iSCSI login, `modprobe cetrafs`, mount), before
guest autostart runs. No `/etc/fstab` entry is needed, and there must not be
one.

If it is not active, `journalctl -u pvestatd -u pvedaemon` shows the mount
error.

### Troubleshooting: mounted on only one node

The node where you ran `pvesm add` mounts immediately; every other node
mounts on its own on pvestatd's next poll. If a node does not, look at its
log (pvestatd retries, and logs the error, every ~10 s):

```sh
journalctl -u pvestatd --since -10min | grep -i cetra
```

| Message | Cause | Fix |
|---|---|---|
| `skip section '...': unsupported type 'cetrafs'` | plugin not installed on that node | install `pve-storage-cetrafs` there; it is picked up without re-adding the storage |
| `device '...' not found on node '...'` with `cetrafs-device` | that node does not see the device (e.g. iSCSI logged in by hand on one node only) | attach / log in to the device on every node, or switch to `--base` with a PVE iscsi storage, which logs every node in |
| `device '/dev/mapper/...' not found on node '...'` | multipath not running (or configured differently) on that node | `systemctl enable --now multipathd`; same `multipath.conf` on every node; check `multipath -ll` |
| `device '...' not found on node '...'` with `base` | the target does not export that LUN to this node (initiator ACL / LUN masking) | allow the node's initiator on the storage side |
| `unable to load cetrafs kernel module` | `cetrafs-dkms` missing or not built for the running kernel | `apt install cetrafs-dkms`, check `dkms status` |
| `mount error ...` | cetrafs refused the mount | see `dmesg`; a second mounter is refused if the LUN has no atomic COMPARE AND WRITE (step 3), or if the nodes already mounted run the volume without `nofilelock` (mounted by hand or by plugin 0.1.2 or older): unmount it on every node |
| `storage '...' is still being mounted on this node by another task` | a mount of that storage is already running on the node; after an unclean shutdown cetrafs waits 2 minutes before it takes the node's old registration back | wait; the storage comes up when that mount finishes |
| `storage '...' has stopped on this node (...)` | the mount stopped itself (e.g. the node lost its paths to the LUN for longer than the stale window) and fails every I/O | nothing, usually: once the device is reachable and nothing on the node uses the mount, the plugin unmounts and mounts it again by itself. If the message says the mount is in use, stop the guests that were running on it. For damaged metadata or a manual shutdown it waits for you: see the message and `dmesg` |

The plugin refuses `cetrafs-device` paths like `/dev/sdX` or `/dev/dm-N`:
the same LUN gets a different kernel name on each node (and after each
boot), so they would mount the wrong disk or none.

### The LUNs panel (PVE 9.3 and later)

Datacenter -> SAN -> LUNs lists a cetrafs LUN with an empty "Used By":
PVE fills that column only for its own storage types (a `base` volume, an
LVM volume group, an iSCSI or NVMe over Fabrics target), and a storage
plugin has no way to add to it. A storage added with `base` on a PVE iscsi
storage does show there; one added with `cetrafs-device` does not.

The panel enables **Wipe** for a LUN with an empty "Used By". On a node
where the volume is mounted PVE refuses the wipe (the mount holds the
device exclusively), but on a node that sees the LUN without mounting it
nothing stops it, and the volume is gone for every node. With
cetrafs-tools 0.11.1 or later the LUN's usage reads `cetrafs` there.

### Without the iSCSI storage (any block device)

If the device is already there without PVE logging in to anything (FC,
iSCSI set up by hand, multipath, or any local block device such as a
device-mapper or LVM volume), skip the iSCSI storage and point at the device
directly with `--cetrafs-device` instead of `--base`:

```sh
DEV=/dev/mapper/whatever

# once, from one node (steps 3 and 4 above)
modprobe cetrafs caw_probe=$DEV && dmesg | tail
mkfs.cetra $DEV

# once, from any node
pvesm add cetrafs cetra1 \
    --cetrafs-device $DEV \
    --path /mnt/pve/cetra1 \
    --content images,rootdir
```

Exactly one of `--cetrafs-device` and `--base` must be set. Like `--path`,
the device cannot be changed later without re-adding the storage.

**Use a stable device path.** Never `/dev/sdX` or `/dev/dm-N`: those numbers
are assigned in discovery or activation order and can change between boots.
Use:

- `/dev/mapper/<name>` (the device-mapper name; for multipath the WWID or
  its alias),
- `/dev/disk/by-id/dm-uuid-...` or `/dev/disk/by-id/dm-name-...`,
- `/dev/disk/by-id/wwn-...` / `scsi-...` for a plain SCSI or FC disk.

**Shared device: the same path on every node.** Every node using the
storage must see the device under the same path. For multipath, run
`multipathd` on **every** node (`systemctl enable --now multipathd`) with the
same `multipath.conf`, and use the same alias on all nodes or
`user_friendly_names no` so the name is the WWID. Check with `multipath -ll`
and `ls -l /dev/mapper/<name>` on each node before adding the storage. With
multipath prefer this form over `--base`: `--base` resolves to the LUN's
`/dev/disk/by-id/scsi-*` link, which is not guaranteed to be the multipath
device.

**Device only one node can see: restrict with `--nodes`.** A cetrafs storage
is always marked shared, so PVE assumes every node can reach the device and
migrates guests without copying their disks. For a local device, limit the
storage to its node so PVE refuses such migrations:

```sh
pvesm add cetrafs cetra1 --cetrafs-device $DEV --path /mnt/pve/cetra1 \
    --nodes $(hostname) --content images,rootdir
```

### Web UI (optional)

The `pve-storage-cetrafs-ui` package adds the storage type to the web
interface: **Datacenter → Storage → Add → CetraFS** (step 5 above), and
**Edit** for existing cetrafs storages. Without it everything works the same,
but cetrafs storages are managed with `pvesm` and listed with type "Unknown".

In the Add dialog, **Source** picks between a LUN of a PVE iSCSI storage
(`--base`: choose the iSCSI storage, then the LUN) and a block device path
(`--cetrafs-device`). Mount point and mount options are optional, as with
`pvesm`. Formatting (`mkfs.cetra`) and the COMPARE AND WRITE check (steps 3
and 4) are still done on the command line.

Install it on every node whose web UI you use (it only affects the UI served
by that node). It depends on the plugin package of the same version.

pve-manager has no interface for UI plugins, so the package installs
`/usr/share/pve-manager/js/cetrafs-ui.js` and adds a `<script>` tag for it to
`/usr/share/pve-manager/index.html.tpl`, then reloads pveproxy. Consequences:

- A pve-manager upgrade replaces the template; a dpkg trigger re-adds the
  tag right after. Reload the browser tab (Ctrl+F5) after installing or
  upgrading.
- `dpkg --verify pve-manager` reports `index.html.tpl` as modified.
- If a future pve-manager changes the template or the storage UI in a way
  the integration does not recognise, it disables itself (a warning in the
  install output or the browser console) instead of breaking the UI.

To check or redo the tag by hand:

```sh
sh /usr/share/pve-storage-cetrafs-ui/cetrafs-ui-index status && echo present
sh /usr/share/pve-storage-cetrafs-ui/cetrafs-ui-index apply
systemctl reload pveproxy
```

`apt remove pve-storage-cetrafs-ui` removes the tag again.

### Removing

Stop or move the guests using it first. PVE neither unmounts nor logs out
when a storage is disabled or removed, so do it by hand.

Remove one cetrafs storage (other LUNs on the same target keep working):

```sh
pvesm set san1 --disable 1          # stop PVE re-mounting it
umount /mnt/pve/san1                # on every node
pvesm remove san1
```

Once **no** cetrafs storage uses the target any more, remove the iSCSI
storage and log out:

```sh
pvesm remove san-iscsi
iscsiadm -m node -T iqn.2026-10.example:san --logout     # on every node
```

Removing the storage does not touch the data on the LUN.
