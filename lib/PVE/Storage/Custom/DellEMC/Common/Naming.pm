# Dell EMC storage plugins for Proxmox VE - naming conventions
# Copyright (c) 2026 Jason Cheng (Jason Tools)
# Licensed under the MIT License

package PVE::Storage::Custom::DellEMC::Common::Naming;

use strict;
use warnings;

# Naming is family-agnostic here; the per-family length and character limits
# are class methods so that a family module can override them:
#
#     package ...::DellEMC::PowerStore::Naming;
#     use base 'PVE::Storage::Custom::DellEMC::Common::Naming';
#     sub max_volume_name_length { 128 }
#
# Everything is a class method rather than an exported function on purpose:
# one PVE process (pvedaemon, pvestatd) loads every Dell plugin at once, so
# limits must never live in package-global mutable state.
#
# Name shapes produced here (see docs/NAMING_CONVENTIONS.md):
#
#     volume            pve-{prefix}-{vmid}-disk{n}
#     cloud-init        pve-{prefix}-{vmid}-cloudinit
#     EFI disk          pve-{prefix}-{vmid}-efidisk{n}
#     TPM state         pve-{prefix}-{vmid}-tpmstate{n}
#     RAM state         pve-{prefix}-{vmid}-state-{snapname}
#     VM config backup  pve-{prefix}-{vmid}-vmconf-{snapname}
#     snapshot          {volume}.pve-snap-{snapname}
#     template marker   {volume}.pve-base
#     host              pve-{cluster}-{node}
#     shared host group pve-{cluster}-shared
#
# {prefix} is the sanitized storeid. It never contains a hyphen (hyphens
# become underscores), which is what keeps the patterns above unambiguous:
# the field after the last hyphen-delimited numeric group is always the
# object kind.

# ---------------------------------------------------------------------------
# Per-family limits. Conservative defaults; families widen them.
# ---------------------------------------------------------------------------

sub max_volume_name_length   { 63 }
sub max_snapshot_name_length { 63 }
sub max_host_name_length     { 63 }
sub max_volume_group_name_length { 63 }
sub max_host_group_name_length   { 63 }

# How much of the storeid may appear inside an object name. Keeping this
# short leaves room for the vmid and the object kind within the volume name
# budget.
sub max_storeid_length       { 24 }

# Characters kept verbatim by sanitize(). Anything else becomes '_'.
# '.' is deliberately excluded: it separates a volume from its snapshot
# suffix, so allowing it inside a volume name would make snapshot names
# ambiguous.
sub name_charclass_re        { qr/[^A-Za-z0-9_-]/ }

# ---------------------------------------------------------------------------
# Patterns. The storage portion cannot contain '-', so these are unambiguous.
# ---------------------------------------------------------------------------

my $PFX = qr/[A-Za-z0-9_]+/;

# These are built per call, not compiled once, because the leading component is
# configurable now (see name_prefix). A constant regex here is what made
# is_pve_managed_volume answer NO for a volume the plugin had just created
# under a configured prefix - the encoders had moved and the decoders had not.
#
# The prefix is quoted: it comes from the storage configuration, and an
# unquoted value would be read as a pattern.
sub _re {
    my ($class, $body) = @_;
    my $p = quotemeta($class->name_prefix);
    return qr/^$p-($PFX)-$body/;
}

sub _RE_DISK      { $_[0]->_re(qr/(\d+)-disk(\d+)\z/) }
sub _RE_CLOUDINIT { $_[0]->_re(qr/(\d+)-cloudinit\z/) }
sub _RE_EFIDISK   { $_[0]->_re(qr/(\d+)-efidisk(\d+)\z/) }
sub _RE_TPMSTATE  { $_[0]->_re(qr/(\d+)-tpmstate(\d+)\z/) }
sub _RE_STATE     { $_[0]->_re(qr/(\d+)-state-(.+)\z/) }
# PVE dictates four volume names of its own construction, and these are the
# two nobody had noticed: 'efi-enroll' for enrolling secure-boot keys, and
# 'fleece-<n>' for a backup's fleecing image. Both reach alloc_image as a name
# the plugin must keep, exactly as cloudinit and state do.
sub _RE_EFIENROLL { $_[0]->_re(qr/(\d+)-efienroll\z/) }
sub _RE_FLEECE    { $_[0]->_re(qr/(\d+)-fleece(\d+)\z/) }
sub _RE_VMCONF    { $_[0]->_re(qr/(\d+)-vmconf-(.+)\z/) }

my $RE_SNAPSHOT  = qr/^(.+)\.pve-snap-(.+)\z/;
my $RE_BASESNAP  = qr/^(.+)\.pve-base\z/;

use constant SNAPSHOT_INFIX => '.pve-snap-';
use constant BASE_SUFFIX    => '.pve-base';

# ---------------------------------------------------------------------------
# Sanitizing
# ---------------------------------------------------------------------------

# Make an arbitrary string safe to embed in an array object name.
#
# Invalid characters are replaced with '_' rather than deleted. Deleting
# them silently merges distinct inputs — a storeid of 'pve.1' and one of
# 'pve1' would produce the same prefix and the two storages would then see
# each other's volumes.
sub sanitize {
    my ($class, $str, $max_len) = @_;

    return '' unless defined $str && length($str);
    $max_len //= $class->max_volume_name_length;

    my $re = $class->name_charclass_re;
    my $out = $str;
    $out =~ s/$re/_/g;
    # Collapse runs of separators introduced by the substitution above.
    $out =~ s/_{2,}/_/g;
    # Array names must start with an alphanumeric.
    $out =~ s/^[^A-Za-z0-9]+//;
    $out = substr($out, 0, $max_len) if $max_len && length($out) > $max_len;
    # Truncation can leave a trailing separator behind.
    $out =~ s/[-_]+$//;

    return length($out) ? $out : 'pve';
}

# The storeid as it appears inside object names.
#
# Hyphens become underscores so that the hyphen stays available as the field
# separator in the name patterns. Every caller that builds a name or a
# server-side filter MUST go through this one function: in the Pure plugin
# the same transformation existed in two places, drifted apart, and storages
# whose id contained a '.' listed zero disks in the UI (upstream issue #6).
#
# The underscore conversion also stops one storage's prefix from containing
# another's, which would let it claim the other's volumes: storeids 'ps' and
# 'ps-1' would otherwise yield the prefixes 'pve-ps-' and 'pve-ps-1-'. They
# become 'pve-ps-' and 'pve-ps_1-' instead.
#
# Residual caveat: two storeids that differ only in a character this maps to
# '_' (for example 'ps-1' and 'ps_1') share a prefix and would see each
# other's volumes. Avoid that pairing when naming storages.
sub storeid_to_prefix {
    my ($class, $storeid) = @_;

    die "storeid is required\n" unless defined $storeid;

    my $prefix = $class->sanitize($storeid, $class->max_storeid_length);
    $prefix =~ s/-/_/g;

    return $prefix;
}

# Name prefix shared by every object this storage owns. Use it for
# server-side filters (`name=ilike.<prefix>%`) and for ownership checks.
# The leading component of every name this plugin creates.
#
# 'pve' by default, which is what it was hardcoded to before this was an
# option, so nothing an existing storage created changes name. An operator who
# attaches TWO Proxmox clusters to one array can give each a prefix of its own,
# because the namespace is otherwise the storage id and two clusters using the
# same id share every volume name.
#
# This is the shape Kubernetes CSI settled on for the identical problem:
# external-provisioner takes --volume-name-prefix, defaulting to 'pvc', and
# Dell's own CSI drivers expose it. It is a configured value rather than
# something derived from the cluster name, and that is the point: a derived
# name would have to be truncated to fit PowerVault's 32 characters, and two
# clusters whose names truncate alike would collide again while appearing not
# to.
#
# Read from a package variable rather than passed in, for the reason the
# storeid is: the callers pass a storeid and nothing else, and threading a
# second argument through all of them was already rejected once in BlockBase.
our $NAME_PREFIX;

sub name_prefix {
    my ($class) = @_;

    my $p = $NAME_PREFIX;
    $p = $PVE::Storage::Custom::DellEMC::Common::BlockBase::CURRENT_NAME_PREFIX
        unless defined $p && length $p;

    return (defined $p && length $p) ? $p : 'pve';
}

sub volume_prefix {
    my ($class, $storeid) = @_;
    return $class->name_prefix . '-' . $class->storeid_to_prefix($storeid) . '-';
}

# ---------------------------------------------------------------------------
# Encoding: PVE identifiers -> array object names
# ---------------------------------------------------------------------------

sub encode_volume_name {
    my ($class, $storeid, $vmid, $diskid) = @_;

    die "storeid is required\n" unless defined $storeid;
    die "vmid is required\n"    unless defined $vmid;
    die "diskid is required\n"  unless defined $diskid;

    return $class->volume_prefix($storeid) . "${vmid}-disk${diskid}";
}

# The cluster's host group, when 'dell-host-mode host-group' is on.
#
# Named after the CLUSTER, not the storage: a host object represents a node and
# a node is in one cluster, so two storages on the same array that serve the
# same cluster want the same group. That is the opposite of the volume group
# rule, where the name is per storage because a volume belongs to a storage.
sub encode_host_group_name {
    my ($class, $cluster) = @_;

    die "cluster name is required\n" unless defined $cluster && length $cluster;

    my $name = 'pve-' . $class->sanitize($cluster, 20) . '-cluster';

    die "The host group name '$name' does not fit this array's limit of "
      . $class->max_host_group_name_length . " characters\n"
        if length($name) > $class->max_host_group_name_length;

    return $name;
}

# The per-VM volume group, when 'pstore-volume-group-per-vm' is on.
#
# Built from volume_prefix, exactly as the volume names are, rather than from
# a scheme of its own. That is not tidiness: the prefix is what on_add_hook
# refuses to let two storages share (lesson 43), so a group named this way
# collides only where the volumes already would, and a second storage cannot
# quietly start managing the first one's groups.
sub encode_volume_group_name {
    my ($class, $storeid, $vmid) = @_;

    die "storeid is required\n" unless defined $storeid;
    die "vmid is required\n"    unless defined $vmid;

    my $name = $class->volume_prefix($storeid) . "${vmid}-vg";

    die "The volume group name '$name' does not fit this array's limit of "
      . $class->max_volume_group_name_length . " characters\n"
        if length($name) > $class->max_volume_group_name_length;

    return $name;
}

sub encode_cloudinit_name {
    my ($class, $storeid, $vmid) = @_;

    die "vmid is required\n" unless defined $vmid;
    return $class->volume_prefix($storeid) . "${vmid}-cloudinit";
}

sub encode_efidisk_name {
    my ($class, $storeid, $vmid, $diskid) = @_;

    die "vmid is required\n"   unless defined $vmid;
    die "diskid is required\n" unless defined $diskid;
    return $class->volume_prefix($storeid) . "${vmid}-efidisk${diskid}";
}

sub encode_tpmstate_name {
    my ($class, $storeid, $vmid, $diskid) = @_;

    die "vmid is required\n"   unless defined $vmid;
    die "diskid is required\n" unless defined $diskid;
    return $class->volume_prefix($storeid) . "${vmid}-tpmstate${diskid}";
}

# Written by PVE when it enrolls secure-boot keys into an EFI disk.
sub encode_efi_enroll_name {
    my ($class, $storeid, $vmid) = @_;

    die "vmid is required\n" unless defined $vmid;
    return $class->volume_prefix($storeid) . "${vmid}-efienroll";
}

# A backup's fleecing image: vzdump writes the guest's overwritten blocks here
# so the backup reads a consistent point in time. Created and removed by the
# backup, and named by PVE.
sub encode_fleece_name {
    my ($class, $storeid, $vmid, $diskid) = @_;

    die "vmid is required\n"   unless defined $vmid;
    die "diskid is required\n" unless defined $diskid;
    return $class->volume_prefix($storeid) . "${vmid}-fleece${diskid}";
}

# RAM state volume written by `qm snapshot --vmstate`.
sub encode_state_name {
    my ($class, $storeid, $vmid, $snapname) = @_;

    die "vmid is required\n"     unless defined $vmid;
    die "snapname is required\n" unless defined $snapname;

    my $prefix = $class->volume_prefix($storeid) . "${vmid}-state-";
    my $snap   = $class->_fit_suffix($prefix, $snapname);

    return "${prefix}${snap}";
}

# Small volume holding the VM config as it was at snapshot time, so that a
# rollback can restore the configuration together with the disk.
sub encode_config_volume_name {
    my ($class, $storeid, $vmid, $snapname) = @_;

    die "vmid is required\n"     unless defined $vmid;
    die "snapname is required\n" unless defined $snapname;

    my $prefix = $class->volume_prefix($storeid) . "${vmid}-vmconf-";
    my $snap   = $class->_fit_suffix($prefix, $snapname);

    return "${prefix}${snap}";
}

# Sanitize a trailing name component and shorten it so that prefix+component
# fits the volume name budget.
sub _fit_suffix {
    my ($class, $prefix, $suffix) = @_;

    my $budget = $class->max_volume_name_length - length($prefix);
    die "name prefix '$prefix' leaves no room for a suffix\n" if $budget < 1;

    my $out = $class->sanitize($suffix, $budget);
    # sanitize() falls back to 'pve' when nothing survives; that fallback can
    # itself exceed a very tight budget.
    $out = substr($out, 0, $budget);
    $out =~ s/[-_]+$//;

    return length($out) ? $out : 'x';
}

# Snapshot names are '{volume}.pve-snap-{snapname}'. The volume part is
# already sanitized, so only the suffix needs work here.
# Refuse a snapshot name the array cannot hold under that name.
#
# The sanitiser exists so a name always reaches the array in a form it will
# accept, and for a storeid that is right — the operator sees the storage id
# they chose, and the array name is an implementation detail. For a SNAPSHOT
# name it is not: PVE keeps the name the user typed, and every later lookup
# encodes it again. As long as encoding is deterministic that still works,
# but the snapshot is listed under a different name than the one in the VM
# configuration, and two names that sanitise alike collide.
#
# PVE validates a snapshot name as 'pve-configid', which permits a trailing
# '-'; the sanitiser strips it. Rather than quietly storing 'trailing' when
# the user asked for 'trailing-', say so and let them choose a name that
# survives.
#
# Truncation is not covered here: a name too long for the array is a
# different problem with a different message, and the caller checks the
# budget before this.
sub _assert_snapname_survives {
    my ($class, $snapname, $encoded, $budget) = @_;

    return 1 unless defined $snapname && length $snapname;
    return 1 if $encoded eq $snapname;

    # Truncation is NOT refused, and the difference matters. PVE allows a
    # 40-character snapshot name; a whole PowerVault volume name is 32 bytes.
    # Refusing everything that does not fit would reject 'before-upgrade' on
    # a realistic storage id, which is not a defect to fix but a limit to
    # live with — and the plugin already makes such names fit deterministically,
    # so lookups, deletes and rollbacks all still find the snapshot.
    #
    # What is refused is the avoidable case: a name the array would ALTER
    # rather than shorten. The operator can simply choose another.
    return 1 if defined $budget && length($snapname) > $budget;

    die "Snapshot name '$snapname' cannot be stored on this array under that"
      . " name: it would become '$encoded'. The snapshot would then be listed"
      . " under a name that does not match the one in the VM configuration,"
      . " and a second snapshot whose name reduces to the same thing would"
      . " collide with it. Use '$encoded', or a name without leading or"
      . " trailing punctuation.\n";
}

sub encode_snapshot_name {
    my ($class, $volume, $snapname) = @_;

    die "volume is required\n"   unless defined $volume;
    die "snapname is required\n" unless defined $snapname;

    my $prefix = $volume . SNAPSHOT_INFIX;
    my $budget = $class->max_snapshot_name_length - length($prefix);
    die "volume name '$volume' leaves no room for a snapshot suffix\n"
        if $budget < 1;

    my $snap = $class->sanitize($snapname, $budget);
    $snap = substr($snap, 0, $budget);
    $snap =~ s/[-_]+$//;
    $snap = 'snap' unless length($snap);

    $class->_assert_snapname_survives($snapname, $snap, $budget);

    return "${prefix}${snap}";
}

# Short-lived clone created so a snapshot can be read through a device.
#
# It has to go through the naming class like everything else: built by hand it
# would ignore the family's length limit, and PowerVault (32 bytes) and
# PowerFlex (31) both reject what PowerStore accepts. The token only has to
# distinguish concurrent attempts, so it is shortened from the front, keeping
# the least significant digits.
sub temp_clone_infix { '-tmpsnap-' }

sub encode_temp_clone_name {
    my ($class, $volume, $token) = @_;

    die "volume is required\n" unless defined $volume;
    $token = 'x' unless defined $token && length $token;

    my $prefix = $volume . $class->temp_clone_infix;
    my $budget = $class->max_volume_name_length - length($prefix);

    die "Volume name '$volume' leaves no room for a temporary snapshot clone"
      . " name, which this family needs in order to read a snapshot. Use a"
      . " shorter storage id.\n" if $budget < 2;

    my $suffix = $class->sanitize($token, length($token));
    $suffix = substr($suffix, -$budget) if length($suffix) > $budget;
    $suffix =~ s/^[-_]+//;
    $suffix = 'x' unless length $suffix;

    return $prefix . $suffix;
}

# Marker snapshot that turns a volume into a template base.
sub encode_base_snapshot_name {
    my ($class, $volume) = @_;

    die "volume is required\n" unless defined $volume;
    return $volume . BASE_SUFFIX;
}

sub encode_host_name {
    my ($class, $cluster, $node) = @_;

    $cluster = 'pve' unless defined $cluster && length($cluster);
    my $max = int(($class->max_host_name_length - 5) / 2);
    my $c   = $class->sanitize($cluster, $max);

    return "pve-${c}-shared" unless defined $node && length($node);

    my $n = $class->sanitize($node, $max);
    return "pve-${c}-${n}";
}

# ---------------------------------------------------------------------------
# Decoding: array object names -> PVE identifiers
# ---------------------------------------------------------------------------

# Returns a hashref describing the object, or undef when the name is not one
# this plugin created. Snapshots decode to undef here; use
# decode_snapshot_name() for those.
# A vmid, or 0 if the digits are not one.
#
# PVE vmids are integers from 1 to 999999999. A longer run of digits is not a
# name this plugin wrote, and passing it on would hand the caller something
# Perl has already turned into a float: '1e+30' would reach PVE inside a
# volid, where nothing expects it. 0 is not a vmid either, which is what lets
# every caller write `my $vmid = _valid_vmid($2) or return undef`.
sub _valid_vmid {
    my ($digits) = @_;

    # No leading zero. The encoders never write one, so '0100' is a name
    # somebody made by hand - and decoded through '+ 0' it became vmid 100, a
    # second object answering to an existing disk's name and passing the
    # ownership gate as one.
    return 0 unless defined $digits && $digits =~ /\A[1-9]\d{0,8}\z/;

    return $digits + 0;
}

# A disk index as the encoders write it: no leading zero, for the same reason.
sub _valid_index {
    my ($digits) = @_;
    return undef unless defined $digits && $digits =~ /\A(?:0|[1-9]\d{0,5})\z/;
    return $digits + 0;
}

sub decode_volume_name {
    my ($class, $name) = @_;

    return undef unless defined $name;
    # A dot only ever appears in a snapshot name.
    return undef if $name =~ /\./;

    if ($name =~ $class->_RE_DISK) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, diskid => (PVE::Storage::Custom::DellEMC::Common::Naming::_valid_index($3) // return undef), type => 'disk' };
    }
    if ($name =~ $class->_RE_CLOUDINIT) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, type => 'cloudinit' };
    }
    if ($name =~ $class->_RE_EFIDISK) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, diskid => (PVE::Storage::Custom::DellEMC::Common::Naming::_valid_index($3) // return undef), type => 'efidisk' };
    }
    if ($name =~ $class->_RE_TPMSTATE) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, diskid => (PVE::Storage::Custom::DellEMC::Common::Naming::_valid_index($3) // return undef), type => 'tpmstate' };
    }
    if ($name =~ $class->_RE_EFIENROLL) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, type => 'efienroll' };
    }
    if ($name =~ $class->_RE_FLEECE) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, diskid => (PVE::Storage::Custom::DellEMC::Common::Naming::_valid_index($3) // return undef), type => 'fleece' };
    }
    if ($name =~ $class->_RE_STATE) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, snapname => $3, type => 'state' };
    }
    if ($name =~ $class->_RE_VMCONF) {
        my $vmid = _valid_vmid($2) or return undef;
        return { storage => $1, vmid => $vmid, snapname => $3, type => 'vmconf' };
    }

    return undef;
}

# '{volume}.pve-snap-{snapname}' -> { volume, snapname }
# '{volume}.pve-base'            -> { volume, is_base }
sub decode_snapshot_name {
    my ($class, $name) = @_;

    return undef unless defined $name;

    if ($name =~ $RE_SNAPSHOT) {
        return { volume => $1, snapname => $2, is_base => 0 };
    }
    if ($name =~ $RE_BASESNAP) {
        return { volume => $1, snapname => undef, is_base => 1 };
    }

    return undef;
}

sub is_snapshot_name {
    my ($class, $name) = @_;
    return defined($class->decode_snapshot_name($name)) ? 1 : 0;
}

sub is_config_volume {
    my ($class, $name) = @_;
    return 0 unless defined $name;
    return $name =~ $class->_RE_VMCONF ? 1 : 0;
}

sub is_state_volume {
    my ($class, $name) = @_;
    return 0 unless defined $name;
    return $name =~ $class->_RE_STATE ? 1 : 0;
}

# The safety boundary for every list, delete and cleanup path: an object is
# only ever touched when this returns true.
#
# Pass $storeid whenever it is known. Without it the check only proves the
# name was produced by some PVE plugin, which is not enough to authorize a
# delete on an array shared with other storages.
sub is_pve_managed_volume {
    my ($class, $name, $storeid) = @_;

    return 0 unless defined $name;

    if (defined $storeid) {
        my $prefix = $class->volume_prefix($storeid);
        return 0 unless index($name, $prefix) == 0;
    }

    # Strip a snapshot suffix before matching the volume shape.
    my $base = $name;
    if (my $snap = $class->decode_snapshot_name($name)) {
        $base = $snap->{volume};
    }

    return 1 if defined $class->decode_volume_name($base);

    # A temporary snapshot-access clone is one of ours too. It is generated by
    # encode_temp_clone_name from a volume name this storage owns, and it is
    # deleted again by the same code — so a gate that refuses it would refuse
    # the cleanup of the very thing it is guarding.
    #
    # Asked only AFTER the name failed to decode as anything else. On a
    # family whose infix is '-t', a TPM disk ('...-100-t0') contains the
    # infix, and splitting it there left '...-100', which decodes as
    # nothing: the gate refused to delete every TPM disk.
    return $class->_temp_clone_owner($base) ? 1 : 0;
}

# Whether $name is a temporary snapshot-access clone of a volume on this
# storage. Used by the paths that delete one unattended, from a record on
# disk, so it has to be impossible for a real disk to pass:
#
#   - a name that decodes as a volume or a snapshot is never a clone. On
#     PowerVault and PowerFlex the infix is '-t', which a TPM disk
#     ('pve-me5-100-t0'), a RAM-state volume of a snapshot called 'test',
#     and every disk of a storage whose id starts with 't' ('pve-tank-...')
#     all contain;
#   - the part in front of the LAST infix has to decode as a volume, and
#     the part after it has to look like the token encode_temp_clone_name
#     writes.
sub is_temp_clone_name {
    my ($class, $storeid, $name) = @_;

    return 0 unless defined $name && length $name;
    return 0 unless defined $storeid
        && index($name, $class->volume_prefix($storeid)) == 0;

    return 0 if defined $class->decode_volume_name($name);
    return 0 if $class->decode_snapshot_name($name);

    return $class->_temp_clone_owner($name) ? 1 : 0;
}

# The volume a temporary clone name was made from, or undef.
sub _temp_clone_owner {
    my ($class, $name) = @_;

    my $infix = $class->temp_clone_infix;
    my $at = rindex($name, $infix);
    return undef if $at <= 0;

    my $owner = substr($name, 0, $at);
    my $token = substr($name, $at + length($infix));
    return undef unless $token =~ /^[A-Za-z0-9]+\z/;

    return defined($class->decode_volume_name($owner)) ? $owner : undef;
}

# ---------------------------------------------------------------------------
# PVE volume names <-> array object names
# ---------------------------------------------------------------------------

# PVE hands the plugin names like 'vm-100-disk-0', 'base-100-disk-0',
# 'vm-100-cloudinit', 'vm-100-state-snap1', or, for a linked clone,
# 'base-100-disk-0/vm-101-disk-0'.
sub pve_volname_to_array {
    my ($class, $storeid, $volname) = @_;

    die "storeid is required\n" unless defined $storeid;
    die "volname is required\n" unless defined $volname;

    $volname =~ s|^images/||;

    # Linked clone: only the clone half has its own array object.
    if ($volname =~ m|^base-\d+-disk-\d+/(.+)\z|) {
        $volname = $1;
    }

    if ($volname =~ /^(?:vm|base)-(\d+)-disk-(\d+)\z/) {
        return $class->encode_volume_name($storeid, $1, $2);
    }
    if ($volname =~ /^(?:vm|base)-(\d+)-cloudinit\z/) {
        return $class->encode_cloudinit_name($storeid, $1);
    }
    if ($volname =~ /^(?:vm|base)-(\d+)-efidisk(\d+)\z/) {
        return $class->encode_efidisk_name($storeid, $1, $2);
    }
    if ($volname =~ /^(?:vm|base)-(\d+)-tpmstate(\d+)\z/) {
        return $class->encode_tpmstate_name($storeid, $1, $2);
    }
    if ($volname =~ /^(?:vm|base)-(\d+)-efi-enroll\z/) {
        return $class->encode_efi_enroll_name($storeid, $1);
    }
    if ($volname =~ /^(?:vm|base)-(\d+)-fleece-(\d+)\z/) {
        return $class->encode_fleece_name($storeid, $1, $2);
    }
    if ($volname =~ /^(?:vm|base)-(\d+)-state-(.+)\z/) {
        return $class->encode_state_name($storeid, $1, $2);
    }

    die "Unrecognized PVE volume name format: $volname\n";
}

# Inverse of pve_volname_to_array for the plain (non-clone) forms.
# Returns undef for names this plugin does not own.
sub array_to_pve_volname {
    my ($class, $name) = @_;

    my $d = $class->decode_volume_name($name);
    return undef unless $d;

    my $vmid = $d->{vmid};
    my $type = $d->{type};

    return "vm-${vmid}-disk-$d->{diskid}"     if $type eq 'disk';
    return "vm-${vmid}-cloudinit"             if $type eq 'cloudinit';
    return "vm-${vmid}-efidisk$d->{diskid}"   if $type eq 'efidisk';
    return "vm-${vmid}-tpmstate$d->{diskid}"  if $type eq 'tpmstate';
    return "vm-${vmid}-state-$d->{snapname}"  if $type eq 'state';
    return "vm-${vmid}-efi-enroll"            if $type eq 'efienroll';
    return "vm-${vmid}-fleece-$d->{diskid}"   if $type eq 'fleece';

    # vmconf volumes are plugin bookkeeping and have no PVE volume name.
    return undef;
}

# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------

sub is_valid_volume_name {
    my ($class, $name) = @_;

    return 0 unless defined $name && length($name);
    return 0 if length($name) > $class->max_volume_name_length;
    return 0 unless $name =~ /^[A-Za-z0-9][A-Za-z0-9_-]*\z/;

    return 1;
}

sub is_valid_snapshot_name {
    my ($class, $name) = @_;

    return 0 unless defined $name && length($name);
    return 0 if length($name) > $class->max_snapshot_name_length;
    return 0 unless $name =~ /^[A-Za-z0-9][A-Za-z0-9_.-]*\z/;

    return 1;
}

1;

__END__

=head1 NAME

PVE::Storage::Custom::DellEMC::Common::Naming - object naming shared by the
Dell EMC storage plugins

=head1 SYNOPSIS

    use PVE::Storage::Custom::DellEMC::Common::Naming;
    my $N = 'PVE::Storage::Custom::DellEMC::Common::Naming';

    $N->encode_volume_name('ps1', 100, 0);   # pve-ps1-100-disk0
    $N->decode_volume_name('pve-ps1-100-disk0');
    # { storage => 'ps1', vmid => 100, diskid => 0, type => 'disk' }

    $N->pve_volname_to_array('ps1', 'vm-100-disk-0');  # pve-ps1-100-disk0
    $N->array_to_pve_volname('pve-ps1-100-disk0');     # vm-100-disk-0

    $N->is_pve_managed_volume('pve-ps1-100-disk0', 'ps1');  # 1
    $N->is_pve_managed_volume('production-lun-7', 'ps1');   # 0

=head1 DESCRIPTION

All methods are class methods so a family module can subclass this one and
override the length limits without introducing shared mutable state — a
single PVE process loads every Dell plugin at once.

=head1 SAFETY

C<is_pve_managed_volume> is the ownership gate for every destructive path.
Call it with the storeid; the two-argument form only proves that the name
looks like some PVE plugin's, which does not authorize deleting it.

=head1 AUTHOR

Jason Cheng (Jason Tools) <jason@jason.tools>

=head1 LICENSE

MIT License

=cut
