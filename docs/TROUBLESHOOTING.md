# Troubleshooting

繁體中文：[TROUBLESHOOTING_zh-TW.md](TROUBLESHOOTING_zh-TW.md)

Every message from this plugin is prefixed with `[dellpowerstore:<storeid>]`,
so start here:

```bash
journalctl -t pvestatd -t pvedaemon | grep dellpowerstore
```

---

## `Parameter verification failed (400)` or `No such storage`

The package is not installed on that node. Install it on **every** node of the
cluster; `/etc/pve/storage.cfg` is cluster-wide but the plugin code is not.

```bash
# on the node that fails
dpkg -l jt-pve-storage-dellemc
```

After an upgrade, also run `systemctl restart pvestatd` on every node: a
reload does not reliably replace Perl modules that are already loaded.

---

## The storage shows `inactive`

`inactive` means the health poll failed. It does **not** stop running VMs:
their devices stay mapped and their I/O is unaffected.

```bash
journalctl -t pvestatd -n 50 | grep dellpowerstore
```

Common causes, in the order worth checking:

1. **Credentials.** `HTTP 401` in the journal. Verify `dell-username` and
   `dell-password`, and that the account is not locked out in PowerStore
   Manager.
2. **Management network.** A timeout rather than a 401. Check reachability
   from that specific node.
3. **A slow array.** The health path allows `dell-status-timeout` seconds
   (default 5) and makes one attempt. On a heavily loaded array the storage
   may flip to `inactive` for one poll and recover on the next; raise the
   timeout if it is persistent.
4. **No usable path.** With iSCSI, `activate_storage` fails outright when no
   portal is reachable, and the message names which ones it tried.

If **other** storages also went `inactive` at the same time, suspect this one
was slow: PVE polls storages sequentially, so one slow storage delays the
rest. That is what `dell-status-timeout` exists to bound.

---

## New disks stop appearing after a while

The symptom: volumes are created on the array, the mapping exists, and no
device ever shows up on the host. Older volumes still work.

PowerStore keeps **separate automatic LUN id sequences** for its UI and for
REST/PSTCLI. The REST sequence starts at 200 and only ever climbs — ids are
never reused. A PVE cluster attaches and detaches constantly, so that counter
walks upward until it passes what the host's SCSI layer scans, and every new
disk after that point is invisible.

This plugin assigns LUN ids itself for exactly this reason, filling gaps from
`pstore-lun-id-base` (default 1) upward, so it should not happen. To confirm
what a host actually has:

```bash
# in PowerStore Manager: Compute > Host Information > <host> > Mapped Volumes
# and check the LUN column
```

If you find high ids from before this plugin was in use, detach and reattach
those volumes so they get a low id.

Dell's own knowledge base article on this
([KB 000199943](https://www.dell.com/support/kbdoc/en-us/000199943/)) puts
numbers on where the ceiling is: ESXi scans LUN ids 0–1023 by default, and
**Linux with the Emulex FC driver scans only 0–255**. That is why this plugin
stops at 255 rather than at whatever the array would allow — a LUN id the host
will not scan is a volume that does not exist as far as PVE is concerned, and
nothing anywhere reports an error.

The same article gives the workaround for an array whose ids have already
climbed, if you would rather not reattach: create a host object with the OS
type **Windows**, which PowerStore limits to LUN ids 0–254, and it starts
reusing low ids again.

Dell's own knowledge base article on this
([KB 000199943](https://www.dell.com/support/kbdoc/en-us/000199943/)) puts
numbers on where the ceiling is: ESXi scans LUN ids 0–1023 by default, and
**Linux with the Emulex FC driver scans only 0–255**. That is why this plugin
stops at 255 rather than at whatever the array would allow — a LUN id the host
will not scan is a volume that does not exist as far as PVE is concerned, and
nothing anywhere reports an error.

The same article gives the workaround for an array whose ids have already
climbed, if you would rather not reattach: create a host object with the OS
type **Windows**, which PowerStore limits to LUN ids 0–254, and it starts
reusing low ids again.

---

## `Cannot delete volume ... device is still in use`

The plugin refuses to delete a volume whose device is mounted, has holders, or
is open by a process. The message lists what it found.

The most common cause is **not** a running VM. It is the host's LVM having
auto-activated a volume group that lives *inside* a guest disk, which is
common on nodes upgraded from earlier PVE releases:

```bash
lsblk /dev/mapper/<wwid>
vgs -o vg_name,vg_uuid,pv_name
```

Deactivate the guest VG and retry:

```bash
vgchange -an <guest_vg_name>
```

To stop it recurring, add a filter to the `devices` section of
`/etc/lvm/lvm.conf`:

```
global_filter = [ "r|/dev/mapper/36.*|", "r|/dev/dm-.*|", "a|.*|" ]
```

Fresh PVE 9 installs already have a filter; upgraded nodes often do not.

---

## Stale multipath devices with all paths failed

A volume deleted from another node leaves this node with a map pointing at
storage that no longer answers. The plugin's orphan reaper removes those
automatically, but only once the WWID has been tracked past the grace period
(10 minutes) **and** missing from the array for three consecutive passes, and
only when the device is idle. Those guards exist because reaping a device that
is actually in use destroys a running VM's disk.

Devices the plugin does not recognise are reported, never removed:

```
orphan cleanup: /dev/mapper/36... is not on this storage's array and is not
tracked by any Dell storage on this node
```

To remove one by hand, one map at a time:

```bash
multipathd disablequeueing map <wwid>
dmsetup message <wwid> 0 fail_if_no_path
multipath -f /dev/mapper/<wwid>
# only if that fails:
dmsetup remove --force --retry <wwid>
```

**Never `multipath -F`** (capital F). It flushes every unused map on the node,
including maps belonging to storage this plugin does not manage.

---

### Residual sd paths after removing a storage by hand

Flushing the map is not the whole job. A LUN reaches this node once per path,
as one `/dev/sd*` each, and those stay in the kernel after the array stops
serving them — nothing removes an sd device automatically. They are silent
until multipathd is reloaded, at which point it tries to build a map for each
one and the journal fills with:

```
device-mapper: table: multipath: error getting device (-EBUSY)
multipathd: dm_addmap: libdm task=0 error: Device or resource busy
```

The tell is a WWID with no `/dev/mapper` entry and nothing in `dmsetup ls`,
but still present under `/dev/disk/by-id/scsi-*`. The plugin sweeps these for
volumes it deleted itself; a LUN removed on the array by hand, or a whole
storage decommissioned, is outside that. Remove each path, on **every** node:

```bash
# Confirm first that nothing uses it.
grep -rl '<wwid>' /etc/pve/qemu-server/ /etc/pve/lxc/ 2>/dev/null   # expect nothing
mount | grep '<wwid>'                                              # expect nothing

while ls /dev/disk/by-id/scsi-<wwid> >/dev/null 2>&1; do
    dev=$(readlink -f /dev/disk/by-id/scsi-<wwid>)
    echo 1 > /sys/block/$(basename $dev)/device/delete
    sleep 0.5
done
```

Each removal makes the by-id link point at the next path, so the loop runs
until every one is gone.

---

## Processes stuck in D state, node unresponsive

Uninterruptible sleep cannot be cleared by any signal, including SIGKILL. Once
PVE daemons are in it, the node needs a reboot.

The cause is almost always queued I/O to a device with no working path, which
means `no_path_retry queue` or `queue_if_no_path` applied to these devices:

```bash
grep -rE 'no_path_retry|queue_if_no_path|dev_loss_tmo' \
    /etc/multipath.conf /etc/multipath/conf.d/
multipath -ll     # look for maps with every path failed
```

Fix the configuration to `no_path_retry 30`, `fast_io_fail_tmo 5`,
`dev_loss_tmo 60`, then:

```bash
systemctl restart multipathd     # restart, not reload
```

`reload` only re-reads the file; `restart` is what reapplies device-mapper
state.

---

## A volume's device never appears

The failure message already carries the host-side state as it was at the
moment of the failure — multipathd's view, whether a map exists for the WWID,
whether udev created the node, and the iSCSI session states. Read it before
reproducing anything.

The one case worth calling out: `rescan` is only issued on sessions the kernel
reports as `LOGGED_IN`. A session sitting in `FAILED` or `REOPEN` is skipped,
so a volume reachable only through that path can never be discovered no matter
how long you wait. The diagnostics say so explicitly when it applies.

```bash
iscsiadm -m session
cat /sys/class/iscsi_session/session*/state
```

For FC:

```bash
cat /sys/class/fc_host/host*/port_state
cat /sys/class/fc_remote_ports/rport-*/port_state
```

---

## Recovering a VM configuration

A storage snapshot restores the disk. The VM's configuration lives in
`/etc/pve`, which the snapshot does not cover, so every snapshot also writes
the configuration to a 1 MB volume beside the disk.

```bash
# what is available
pve-dell-config-get -l ps1 100

# restore one
pve-dell-config-get ps1 100 before-upgrade > /etc/pve/qemu-server/100.conf
```

When `/etc/pve` itself is gone or pvedaemon will not start, the tool can talk
to the array directly:

```bash
pve-dell-config-get -r --portal 10.0.0.5 --username pveadmin \
    --password secret ps1 100 before-upgrade
```

The volume is attached read-only for the duration and detached again
afterwards, including on failure and on Ctrl-C.

---

## Full Clone is slow

Expected, and not fixable from here. PVE implements a full clone as
`alloc_image` plus a block-by-block `qemu-img` copy, and never calls the
plugin's `clone_image`. Use **Linked Clone** to get the array's instant thin
clone.

---

## Deleting a template fails

A template's marker snapshot is the source of every linked clone made from it.
The array refuses to delete it while those clones exist, and the plugin
surfaces that with the dependent objects named. Delete the clones first.

---

## `the format of the port name ... is incorrect` when adding a PowerStore

Fixed in 0.7.96: the FC WWPN was sent run-together where PowerStore requires
`21:00:f4:c7:aa:a0:a2:50`. The array quotes the HOST name back where the port
name belongs, so the message points at the wrong thing. Upgrade.

## `this node's initiators already belong to another host object`

PowerStore allows an initiator on exactly one host object, and the array
already has one for this node — usually created when the fabric was zoned.
From 0.7.98 the plugin uses that object instead of creating its own, so this
message means one of the two cases it will not decide for you:

- **the host also holds another host's ports.** A volume mapped to it would be
  visible to whatever those belong to. Give this node a host object of its
  own, or set `dell-host-mode shared` if one object for the whole cluster is
  what you meant.
- **this node's ports are split across two host objects.** Consolidate them in
  PowerStore Manager; a node is one host object.

To see which object a node settled on:

```bash
cat /var/lib/pve-storage-dellemc/<storeid>-host
```

No such file means the plugin created and uses its own
`pve-<cluster>-<node>`. Removing the file makes the next activation resolve
again from scratch.

## PowerVault ME: management sessions accumulating on the array

`show sessions` shows the count climbing, and the ME has no command to clear
one — they go when the array times them out, 1800 seconds by default.

Every session this plugin opens is returned: when a long-lived process
replaces one at its TTL, and when a short-lived process finishes its work.
What defeated that before 0.8.14 was a client cached in a process that ends
with `POSIX::_exit`, which runs no cleanup at all. From 0.8.14 only the
process that loaded the plugin caches a client; anything reached through
`fork` builds one per call and gives its session back when the call returns.

If sessions still accumulate, the useful measurement is whether the poll
forks. On the node, while `pvestatd` is polling:

```bash
watch -n1 'ps -eo pid,ppid,etimes,cmd | grep [p]vestatd'
```

A second `pvestatd` line appearing and disappearing every few seconds means
the poll runs in a forked child. Send that along with the version
(`dpkg-query -W jt-pve-storage-dellemc`) and `pveversion`.

The mitigation that works regardless is a dedicated account with a short
session timeout — see `docs/CONFIGURATION.md`.

## PVE 9.3: the SAN views list this plugin's volumes as unused

Proxmox VE 9.3 added two SAN views that can destroy a LUN:

- **Datacenter → SAN**, whose **Add Shared LVM** wizard wipes the LUN it is
  given and builds a volume group on it.
- **Node → Disks → SAN**, which lists every SAN LUN the node sees and can
  **wipe** one or **create a volume group** on it.

Do not do any of these to a volume of this plugin. Each destroys the guest
disk on the array. Both views decide "in use" the same way, below.

The view decides whether a LUN is in use from PVE's own storages: an LVM
volume group, an iSCSI target, an NVMe over Fabrics subsystem, an LVM base
volume. It has no way to ask a third-party plugin, so a volume of this
plugin counts as in use only while a process **on the same node** has it
open for writing. Volumes stay mapped to every node, which is what lets a
guest migrate, so on every node but the one running it, even a running
guest's disk is listed as `unused`. The disk of a stopped guest, a template
and the clone a backup reads through are `unused` everywhere. PVE lets all
of them be wiped, and partitions on the LUN do not stop it: the wipe clears
them first. Measured by running PVE 9.3's own LUN scan against
another vendor's third-party plugin, whose LUNs are attached in the same way
as these.

Before acting on a LUN in either view, look it up on the array. A volume this
plugin created carries the storage's name prefix (`pve-<storeid>-` unless
`dell-name-prefix` says otherwise). A LUN whose vendor is Dell, on a node
with a storage of this plugin, should be assumed to be one of them until the
array says otherwise.

Datacenter → SAN also manages multipath for PVE's own SAN storage. That part
coexists with this plugin: PVE only ever adds WWIDs to
`/etc/multipath/wwids` and never removes one this plugin claimed, and its
drop-ins are its own files under `/etc/multipath/conf.d/`. Read from PVE
9.3.1's source.

One setting there does override this plugin: a multipath entry for a WWID
can set **No Path Retry**, and `queue` is an accepted value. A per-WWID entry
takes precedence over this plugin's `devices` section, so that LUN goes back
to queueing I/O forever when every path is down, and the guest on it hangs
instead of getting an error. Do not add entries for this plugin's LUNs. The
plugin's own teardown is not affected: before it removes a map it turns
queueing off for that map at runtime, whatever the configuration says.

## Collecting information for a bug report

```bash
pveversion -v | head -5
dpkg -l jt-pve-storage-dellemc
journalctl -t pvestatd -t pvedaemon --since '30 min ago' | grep -i dell
multipath -ll
iscsiadm -m session          # or the FC commands above
cat /etc/pve/storage.cfg     # remove the password first
```
