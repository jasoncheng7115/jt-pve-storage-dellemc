#!/usr/bin/perl
# Naming round-trip and ownership tests.
# Copyright (c) 2026 Jason Cheng (Jason Tools) - MIT License

use strict;
use warnings;

# Never the node's own state directories. The plugin keeps its WWID tracking
# in /var/lib/pve-storage-dellemc, named after the storage, and the orphan
# reaper reads those files to decide which devices belong to this node. The
# Makefile points every target at a throwaway directory, but a bare
# 'prove -Ilib t/' does not go through the Makefile - and on this node it had
# already left a fake WWID record for a storage called 't1' behind (0.8.36).
# So every test file does it for itself, before any project module loads.
BEGIN {
    for my $var (qw(PVE_DELLEMC_STATE_DIR PVE_DELLEMC_RUN_DIR PVE_DELLEMC_PRIV_DIR)) {
        next if defined $ENV{$var} && length $ENV{$var};
        require File::Temp;
        $ENV{$var} = File::Temp::tempdir('pve-dellemc-test-XXXXXX',
            TMPDIR => 1, CLEANUP => 1);
    }
}

use Test::More;

use PVE::Storage::Custom::DellEMC::Common::Naming;
use PVE::Storage::Custom::DellEMC::PowerStore::Naming;
use PVE::Storage::Custom::DellEMC::PowerVault::Naming;
use PVE::Storage::Custom::DellEMC::PowerFlex::Naming;
use PVE::Storage::Custom::DellEMC::Unity::Naming;
my $N = 'PVE::Storage::Custom::DellEMC::Common::Naming';

# A family subclass with wider limits, used to check that the limits really
# are overridable per family (PowerStore allows longer names than the
# conservative default).
{
    package Test::WideNaming;
    use base 'PVE::Storage::Custom::DellEMC::Common::Naming';
    sub max_volume_name_length   { 128 }
    sub max_snapshot_name_length { 128 }
}

# ---------------------------------------------------------------------------
# Encoding
# ---------------------------------------------------------------------------

is($N->encode_volume_name('ps1', 100, 0), 'pve-ps1-100-disk0', 'volume name');
is($N->encode_cloudinit_name('ps1', 100), 'pve-ps1-100-cloudinit', 'cloudinit name');
is($N->encode_efidisk_name('ps1', 100, 0), 'pve-ps1-100-efidisk0', 'efidisk name');
is($N->encode_tpmstate_name('ps1', 100, 0), 'pve-ps1-100-tpmstate0', 'tpmstate name');
is($N->encode_state_name('ps1', 100, 'snap1'), 'pve-ps1-100-state-snap1', 'state name');
is($N->encode_config_volume_name('ps1', 100, 'snap1'), 'pve-ps1-100-vmconf-snap1', 'vmconf name');
is($N->encode_snapshot_name('pve-ps1-100-disk0', 'snap1'),
    'pve-ps1-100-disk0.pve-snap-snap1', 'snapshot name');
is($N->encode_base_snapshot_name('pve-ps1-100-disk0'),
    'pve-ps1-100-disk0.pve-base', 'base snapshot name');
is($N->encode_host_name('mycluster', 'node1'), 'pve-mycluster-node1', 'host name');
is($N->encode_host_name('mycluster'), 'pve-mycluster-shared', 'shared host name');
# The host group must not be named the same as the SHARED-mode host object,
# which is what the previous definition of this did: both came out as
# 'pve-<cluster>-shared', one naming a host and one a host group. That
# definition was also dead - only this test called it - and it dated from the
# belief, corrected in 0.8.22, that shared mode creates a host group.
is($N->encode_host_group_name('mycluster'), 'pve-mycluster-cluster',
    'host group name');
isnt($N->encode_host_group_name('mycluster'), $N->encode_host_name('mycluster', undef),
    'and it differs from the shared-mode HOST name, which is a different object');
is($N->encode_host_name(undef, 'node1'), 'pve-pve-node1', 'host name defaults cluster to pve');

# ---------------------------------------------------------------------------
# Decoding
# ---------------------------------------------------------------------------

is_deeply($N->decode_volume_name('pve-ps1-100-disk0'),
    { storage => 'ps1', vmid => 100, diskid => 0, type => 'disk' }, 'decode disk');
is_deeply($N->decode_volume_name('pve-ps1-100-cloudinit'),
    { storage => 'ps1', vmid => 100, type => 'cloudinit' }, 'decode cloudinit');
is_deeply($N->decode_volume_name('pve-ps1-100-efidisk0'),
    { storage => 'ps1', vmid => 100, diskid => 0, type => 'efidisk' }, 'decode efidisk');
is_deeply($N->decode_volume_name('pve-ps1-100-tpmstate0'),
    { storage => 'ps1', vmid => 100, diskid => 0, type => 'tpmstate' }, 'decode tpmstate');
is_deeply($N->decode_volume_name('pve-ps1-100-state-snap1'),
    { storage => 'ps1', vmid => 100, snapname => 'snap1', type => 'state' }, 'decode state');
is_deeply($N->decode_volume_name('pve-ps1-100-vmconf-snap1'),
    { storage => 'ps1', vmid => 100, snapname => 'snap1', type => 'vmconf' }, 'decode vmconf');

is($N->decode_volume_name(undef), undef, 'decode undef');
is($N->decode_volume_name('production-lun-7'), undef, 'decode foreign name');
is($N->decode_volume_name('pve-ps1-100-disk0.pve-snap-x'), undef,
    'decode ignores snapshot names');

is_deeply($N->decode_snapshot_name('pve-ps1-100-disk0.pve-snap-snap1'),
    { volume => 'pve-ps1-100-disk0', snapname => 'snap1', is_base => 0 },
    'decode snapshot');
is_deeply($N->decode_snapshot_name('pve-ps1-100-disk0.pve-base'),
    { volume => 'pve-ps1-100-disk0', snapname => undef, is_base => 1 },
    'decode base snapshot');
is($N->decode_snapshot_name('pve-ps1-100-disk0'), undef, 'plain volume is not a snapshot');

ok($N->is_snapshot_name('pve-ps1-100-disk0.pve-snap-x'), 'is_snapshot_name true');
ok(!$N->is_snapshot_name('pve-ps1-100-disk0'), 'is_snapshot_name false');
ok($N->is_config_volume('pve-ps1-100-vmconf-snap1'), 'is_config_volume true');
ok(!$N->is_config_volume('pve-ps1-100-disk0'), 'is_config_volume false');
ok($N->is_state_volume('pve-ps1-100-state-snap1'), 'is_state_volume true');
ok(!$N->is_state_volume('pve-ps1-100-disk0'), 'is_state_volume false');

# ---------------------------------------------------------------------------
# Round trips: array name -> decoded -> array name
# ---------------------------------------------------------------------------

for my $case (
    [ 'ps1',            100,   0 ],
    [ 'ps1',              1,   0 ],
    [ 'dell-store-01', 99999, 137 ],
    [ 'a',                 7,   3 ],
) {
    my ($storeid, $vmid, $diskid) = @$case;
    my $name = $N->encode_volume_name($storeid, $vmid, $diskid);
    my $d = $N->decode_volume_name($name);
    ok($d, "round trip decodes: $name");
    is($d->{vmid}, $vmid, "round trip vmid: $name");
    is($d->{diskid}, $diskid, "round trip diskid: $name");
    is($N->encode_volume_name($storeid, $d->{vmid}, $d->{diskid}), $name,
        "round trip re-encodes: $name");
}

# ---------------------------------------------------------------------------
# Round trips: PVE volname <-> array name
# ---------------------------------------------------------------------------

for my $volname (
    'vm-100-disk-0',
    'vm-100-disk-15',
    'base-100-disk-0',
    'vm-100-cloudinit',
    'vm-100-efidisk0',
    'vm-100-tpmstate0',
    'vm-100-state-snap1',
) {
    my $array = $N->pve_volname_to_array('ps1', $volname);
    ok($N->is_pve_managed_volume($array, 'ps1'), "owned: $volname -> $array");

    my $back = $N->array_to_pve_volname($array);
    # A base disk maps onto the same array object as the running disk; the
    # base/vm distinction lives in PVE, not on the array.
    (my $expect = $volname) =~ s/^base-/vm-/;
    is($back, $expect, "PVE round trip: $volname");
}

is($N->pve_volname_to_array('ps1', 'images/vm-100-disk-0'), 'pve-ps1-100-disk0',
    'images/ prefix is stripped');

# Linked clone: PVE passes 'base-<vmid>-disk-<n>/vm-<vmid>-disk-<n>' and only
# the clone half has an object of its own.
is($N->pve_volname_to_array('ps1', 'base-100-disk-0/vm-101-disk-0'),
    'pve-ps1-101-disk0', 'linked clone maps to the clone volume');

eval { $N->pve_volname_to_array('ps1', 'nonsense-name') };
like($@, qr/Unrecognized PVE volume name/, 'unknown PVE volname dies');

is($N->array_to_pve_volname('pve-ps1-100-vmconf-snap1'), undef,
    'config volumes have no PVE volume name');
is($N->array_to_pve_volname('production-lun-7'), undef, 'foreign name has no PVE name');

# ---------------------------------------------------------------------------
# storeid sanitizing
# ---------------------------------------------------------------------------

is($N->storeid_to_prefix('ps1'), 'ps1', 'plain storeid');
is($N->storeid_to_prefix('dell-store-01'), 'dell_store_01', 'hyphens become underscores');
is($N->storeid_to_prefix('store.5.111'), 'store_5_111', 'dots become underscores');
unlike($N->storeid_to_prefix('any-thing.here'), qr/[.-]/,
    'prefix contains neither dot nor hyphen');

# A storeid must not be able to collide with a different storeid by having
# characters silently deleted (Pure upstream issue #6).
isnt($N->storeid_to_prefix('pve.1'), $N->storeid_to_prefix('pve1'),
    'dot is replaced, not deleted');

# One storage's prefix must never be a prefix of another's, or it would claim
# the other's volumes.
my $p_short = $N->volume_prefix('ps');
my $p_long  = $N->volume_prefix('ps-1');
isnt(index($p_long, $p_short), 0, "prefix '$p_short' does not contain '$p_long'");
ok(!$N->is_pve_managed_volume($N->encode_volume_name('ps-1', 100, 0), 'ps'),
    'storage ps does not claim a volume of storage ps-1');

is($N->volume_prefix('ps1'), 'pve-ps1-', 'volume prefix for server-side filters');

# Long storeids are truncated to the storeid budget, not the volume budget.
my $long = 'a' x 60;
is(length($N->storeid_to_prefix($long)), $N->max_storeid_length,
    'long storeid truncated to max_storeid_length');

eval { $N->storeid_to_prefix(undef) };
like($@, qr/storeid is required/, 'undef storeid dies');

# ---------------------------------------------------------------------------
# Ownership gate
# ---------------------------------------------------------------------------

ok($N->is_pve_managed_volume('pve-ps1-100-disk0', 'ps1'), 'own volume');
ok($N->is_pve_managed_volume('pve-ps1-100-disk0.pve-snap-x', 'ps1'), 'own snapshot');
ok($N->is_pve_managed_volume('pve-ps1-100-disk0.pve-base', 'ps1'), 'own base snapshot');
ok($N->is_pve_managed_volume('pve-ps1-100-disk0'), 'own volume without storeid');

ok(!$N->is_pve_managed_volume('production-lun-7', 'ps1'), 'foreign volume');
ok(!$N->is_pve_managed_volume('pve-ps2-100-disk0', 'ps1'), 'volume of another storage');
ok(!$N->is_pve_managed_volume('pve-ps1-oracle-data', 'ps1'),
    'right prefix but not a name we produce');
ok(!$N->is_pve_managed_volume(undef, 'ps1'), 'undef name');
ok(!$N->is_pve_managed_volume('', 'ps1'), 'empty name');

# ---------------------------------------------------------------------------
# Length limits and truncation
# ---------------------------------------------------------------------------

my $long_snap = 'x' x 200;

my $state = $N->encode_state_name('ps1', 100, $long_snap);
ok(length($state) <= $N->max_volume_name_length, 'state name fits the volume budget');
like($state, qr/^pve-ps1-100-state-x+$/, 'state name shape after truncation');

my $conf = $N->encode_config_volume_name('ps1', 100, $long_snap);
ok(length($conf) <= $N->max_volume_name_length, 'vmconf name fits the volume budget');

my $snap = $N->encode_snapshot_name('pve-ps1-100-disk0', $long_snap);
ok(length($snap) <= $N->max_snapshot_name_length, 'snapshot name fits the snapshot budget');
is_deeply($N->decode_snapshot_name($snap)->{volume}, 'pve-ps1-100-disk0',
    'truncated snapshot still decodes to its volume');

# The wider family limits must actually take effect.
my $wide = Test::WideNaming->encode_snapshot_name('pve-ps1-100-disk0', $long_snap);
ok(length($wide) > length($snap), 'family subclass gets the wider budget');
ok(length($wide) <= Test::WideNaming->max_snapshot_name_length, 'wide budget respected');

# Names that leave no room must fail loudly rather than produce a truncated
# name that collides with another volume's.
eval { $N->encode_state_name('a' x 24, 999999999, 'snap') };
my $tight = $@;
ok(!$tight || $tight =~ /no room/, 'tight budget either fits or dies with a clear message');

# ---------------------------------------------------------------------------
# Sanitizing and validation
# ---------------------------------------------------------------------------

is($N->sanitize('hello world'), 'hello_world', 'spaces become underscores');
is($N->sanitize('a//b'), 'a_b', 'runs of invalid characters collapse');
is($N->sanitize('---abc'), 'abc', 'leading separators removed');
is($N->sanitize('abc---'), 'abc', 'trailing separators removed');
is($N->sanitize('...'), 'pve', 'nothing left falls back to pve');
is($N->sanitize(undef), '', 'undef sanitizes to empty');
is($N->sanitize(''), '', 'empty sanitizes to empty');
unlike($N->sanitize('a.b.c'), qr/\./, 'dots never survive sanitizing');

ok($N->is_valid_volume_name('pve-ps1-100-disk0'), 'valid volume name');
ok(!$N->is_valid_volume_name('-leading-hyphen'), 'must start alphanumeric');
ok(!$N->is_valid_volume_name('has.dot'), 'dot invalid in volume name');
ok(!$N->is_valid_volume_name('x' x 200), 'too long');
ok(!$N->is_valid_volume_name(''), 'empty invalid');
ok(!$N->is_valid_volume_name(undef), 'undef invalid');

ok($N->is_valid_snapshot_name('pve-ps1-100-disk0.pve-snap-x'), 'valid snapshot name');
ok(!$N->is_valid_snapshot_name('.leading-dot'), 'snapshot must start alphanumeric');

# ---------------------------------------------------------------------------
# Anchors and vmids
#
# Perl's $ also matches immediately before a trailing newline, so a name with
# one attached would pass a pattern meant to be exact. And a run of digits
# longer than a vmid becomes a float the moment it is used as a number: '1e+30'
# would then travel inside a volid.
# ---------------------------------------------------------------------------

{
    is($N->decode_volume_name("pve-ps1-100-disk0\n"), undef,
        'a name with a trailing newline is not one of ours');
    is($N->decode_snapshot_name("pve-ps1-100-disk0.pve-snap-x\n"), undef,
        'and neither is a snapshot name with one');
    is($N->is_pve_managed_volume("pve-ps1-100-disk0\n", 'ps1'), 0,
        'so the ownership gate refuses it');

    is(eval { $N->pve_volname_to_array('ps1', "vm-100-disk-0\n") }, undef,
        'a PVE volume name with a trailing newline does not translate');

    is($N->decode_volume_name('pve-ps1-' . ('9' x 30) . '-disk0'), undef,
        'a vmid too long to be one is refused');
    is($N->decode_volume_name('pve-ps1-0-disk0'), undef,
        'and so is a vmid of zero');

    my $max = $N->decode_volume_name('pve-ps1-999999999-disk0');
    ok($max, 'the largest real vmid still decodes');
    is($max->{vmid}, 999999999, '... as an integer');
    ok($max->{vmid} !~ /e/i, '... not in scientific notation');
}

# ---------------------------------------------------------------------------
# A snapshot name must survive the round trip, whatever PVE allows in it
#
# PVE validates a snapshot name as 'pve-configid', which permits '-'. So
# 'before-s-after' is a name a user can type — and on the families whose
# snapshot separator is '-s-' it used to decode as a snapshot of a volume that
# does not exist: invisible to volume_snapshot_list, and missed by the purge
# that has to run before the volume can be deleted.
#
# Neither a greedy nor a lazy match is correct. Greedy takes the last '-s-';
# lazy takes the first, which breaks a storage whose id sanitises to 's',
# because then the volume name itself contains '-s-'.
# ---------------------------------------------------------------------------

{
    my @families = (
        'PVE::Storage::Custom::DellEMC::Common::Naming',
        'PVE::Storage::Custom::DellEMC::PowerStore::Naming',
        'PVE::Storage::Custom::DellEMC::PowerVault::Naming',
        'PVE::Storage::Custom::DellEMC::PowerFlex::Naming',
    );

    # Every one of these passes PVE's own pve-configid check.
    # Each of these passes PVE's own pve-configid check — verified with
    # PVE::JSONSchema::check_format, not assumed.
    my @snapnames = qw(
        s snap1 before-s-after a-s-b s-s-s base x-base-y
        pve-snap-x d0 SNAP snap-1 a1
    );

    # Including the storage ids that make the volume name itself ambiguous.
    my @storeids = qw(st s ps1 base d);

    for my $N (@families) {
        (my $short = $N) =~ s/.*:://;
        my $bad = 0;

        for my $storeid (@storeids) {
            my $vol = eval { $N->encode_volume_name($storeid, 100, 0) } or next;

            for my $snap (@snapnames) {
                # A name the array would ALTER is refused (asserted below).
                # A name that merely does not FIT is shortened, deterministically
                # — PVE allows 40 characters and a whole PowerVault volume name
                # is 32, so refusing that would reject ordinary names. What this
                # loop checks is that everything short enough to be stored
                # unchanged comes back exactly as it went in.
                my $enc = eval { $N->encode_snapshot_name($vol, $snap) };
                next unless defined $enc;

                my $dec = $N->decode_snapshot_name($enc);

                # The volume half must always be exact — that is the half
                # that decides which volume a snapshot belongs to, and
                # getting it wrong hides the snapshot from its own volume.
                #
                # The snapshot half may be SHORTER, and only shorter: a name
                # too long for the array is shortened deterministically, so
                # every later lookup still finds it. Anything that is not a
                # prefix of what was asked for is an alteration, and those
                # are refused by encode rather than reaching here.
                my $got = $dec ? ($dec->{snapname} // '') : '';

                unless ($dec
                        && ($dec->{volume} // '') eq $vol
                        && length($got)
                        && index($snap, $got) == 0) {
                    $bad++;
                    diag("$short: storeid='$storeid' snap='$snap' -> '$enc'"
                       . " decoded as volume='"
                       . ($dec->{volume} // 'undef') . "' snapname='"
                       . ($dec->{snapname} // 'undef') . "'");
                }
            }
        }

        is($bad, 0, "$short: every snapshot name PVE allows survives the round trip");
    }
}

{
    # The template marker must not be confused with a snapshot called 'base',
    # nor a snapshot whose name merely ends in it.
    for my $N ('PVE::Storage::Custom::DellEMC::PowerVault::Naming',
               'PVE::Storage::Custom::DellEMC::PowerFlex::Naming',
               'PVE::Storage::Custom::DellEMC::PowerStore::Naming') {
        (my $short = $N) =~ s/.*:://;

        my $vol    = $N->encode_volume_name('st', 100, 0);
        my $marker = $N->encode_base_snapshot_name($vol);
        my $snap   = $N->encode_snapshot_name($vol, 'base');

        isnt($marker, $snap, "$short: the marker and a snapshot named 'base' differ");

        my $dm = $N->decode_snapshot_name($marker);
        ok($dm && $dm->{is_base}, "$short: the marker decodes as the marker");
        is($dm->{volume}, $vol, "$short: ... of the right volume");

        my $ds = $N->decode_snapshot_name($snap);
        ok($ds && !$ds->{is_base},
            "$short: a snapshot named 'base' is not the marker");
        is($ds->{snapname}, 'base', "$short: ... and keeps its name");
    }
}

{
    # A name PVE accepts but the array cannot hold unchanged is refused, not
    # silently renamed. Storing 'trailing' when the user asked for
    # 'trailing-' leaves the snapshot listed under a name that does not match
    # the VM configuration, and lets a later 'trailing' collide with it.
    for my $N ('PVE::Storage::Custom::DellEMC::Common::Naming',
               'PVE::Storage::Custom::DellEMC::PowerVault::Naming',
               'PVE::Storage::Custom::DellEMC::PowerFlex::Naming',
               'PVE::Storage::Custom::DellEMC::PowerStore::Naming') {
        (my $short = $N) =~ s/.*:://;
        my $vol = $N->encode_volume_name('st', 100, 0);

        ok(!eval { $N->encode_snapshot_name($vol, 'trailing-'); 1 },
            "$short: a name the array would alter is refused");
        like($@ // '', qr/cannot be stored on this array under that name/,
            "$short: ... saying what would have happened");
        like($@ // '', qr/trailing/, "$short: ... and suggesting a name");

        ok(eval { $N->encode_snapshot_name($vol, 'trailing'); 1 },
            "$short: the suggested name is accepted");
    }
}

# ---------------------------------------------------------------------------
# Every volume name Proxmox VE constructs itself
#
# Most volume names come back from find_free_diskname, so the plugin chooses
# them. Four do not: PVE builds them and hands them to alloc_image, and a
# plugin that does not recognise one either refuses it or quietly allocates a
# different name. Read out of PVE's own source rather than remembered:
#
#     vm-<vmid>-cloudinit        vm-<vmid>-efi-enroll
#     vm-<vmid>-state-<snap>     vm-<vmid>-fleece-<n>
#
# efi-enroll and fleece-<n> were both refused until 0.8.6. Fleecing is the one
# that bites: `vzdump --fleecing` allocates one per disk on the fleecing
# storage, so pointing that at a Dell storage would have gone wrong on a
# backup rather than on a create.
#
# And it runs against EVERY family. It used to run against PowerStore only,
# and PowerVault - whose decoder is its own, and which PowerFlex inherits -
# never learned the two names 0.8.6 added: the volume was created, never
# listed, and refused by the ownership gate when PVE deleted it (0.8.36).
# ---------------------------------------------------------------------------

my @FAMILIES = map { "PVE::Storage::Custom::DellEMC::${_}::Naming" }
    qw(PowerStore PowerVault PowerFlex Unity);

for my $N (@FAMILIES) {
    my ($family) = $N =~ /DellEMC::(\w+)::Naming/;

    for my $case (
        ['vm-100-cloudinit',      'cloudinit'],
        ['vm-100-state-before',   'state'],
        ['vm-100-efi-enroll',     'efienroll'],
        ['vm-100-fleece-0',       'fleece'],
        ['vm-100-fleece-3',       'fleece'],
        ['vm-100-tpmstate0',      'tpmstate'],
        ['vm-100-efidisk0',       'efidisk'],
        ['vm-100-disk-0',         'disk'],
    ) {
        my ($volname, $type) = @$case;

        my $array = eval { $N->pve_volname_to_array('ps1', $volname) };
        ok($array, "$family: '$volname' has an array name") or next;

        my $decoded = $N->decode_volume_name($array);
        is($decoded && $decoded->{type}, $type, "... decoded as '$type'");

        is($N->array_to_pve_volname($array), $volname,
            "... and back to the name PVE gave, so list_images reports it");

        ok($N->is_pve_managed_volume($array, 'ps1'),
            "... and the ownership gate recognises it");
    }
}

# ---------------------------------------------------------------------------
# A real volume is never a temporary clone
#
# The temp-clone reaper deletes, unattended, whatever a record on disk names,
# and its gate was "has our prefix and contains the infix". On PowerVault and
# PowerFlex the infix is '-t', which a TPM disk contains ('pve-me5-100-t0'),
# and so does every disk of a storage whose id starts with 't'
# ('pve-tank-100-d0'). A corrupt record naming one of them released a real
# disk. The same '-t' split the TPM disk in the OWNERSHIP gate, which then
# refused to delete it at all.
# ---------------------------------------------------------------------------

for my $N (@FAMILIES) {
    my ($family) = $N =~ /DellEMC::(\w+)::Naming/;

    for my $store (qw(ps1 tank t1)) {
        for my $volname (qw(vm-100-disk-0 vm-100-tpmstate0 vm-100-efidisk0
                            vm-100-cloudinit vm-100-efi-enroll vm-100-fleece-0
                            vm-100-state-test vm-100-state-t1)) {
            my $array = $N->pve_volname_to_array($store, $volname);
            ok(!$N->is_temp_clone_name($store, $array),
                "$family/$store: '$array' is not a temporary clone");
        }

        for my $volname (qw(vm-100-disk-0 vm-100-tpmstate0 vm-100-efidisk0)) {
            my $array = $N->pve_volname_to_array($store, $volname);
            my $clone = $N->encode_temp_clone_name($array, 'k3x9a');
            ok($N->is_temp_clone_name($store, $clone),
                "$family/$store: a clone of '$array' is one");
            ok($N->is_pve_managed_volume($clone, $store),
                "... and passes the ownership gate, so it can be cleaned up");
            ok(!$N->is_temp_clone_name('other', $clone),
                "... and is not another storage's");
        }
    }
}

# ---------------------------------------------------------------------------
# The name prefix is configurable, and defaults to what it always was
#
# Two Proxmox clusters attached to one array share a volume namespace if they
# use the same storage id, because the storage id is the namespace. Kubernetes
# CSI solved the identical problem with --volume-name-prefix, defaulting to
# 'pvc'; this is the same shape.
#
# THE COMPATIBILITY PROPERTY IS THE FIRST TEST. A storage that does not set the
# option must produce byte-for-byte the names it produced before the option
# existed, or an upgrade orphans every volume on the array.
# ---------------------------------------------------------------------------

{
    my $N = 'PVE::Storage::Custom::DellEMC::PowerStore::Naming';

    # No prefix configured anywhere: exactly the old literal.
    {
        local $PVE::Storage::Custom::DellEMC::Common::Naming::NAME_PREFIX;
        local $PVE::Storage::Custom::DellEMC::Common::BlockBase::CURRENT_NAME_PREFIX;

        is($N->volume_prefix('ps1'), 'pve-ps1-',
            'with nothing configured the prefix is the literal it was hardcoded to');
        is($N->encode_volume_name('ps1', 100, 0), 'pve-ps1-100-disk0',
            '... and a volume name is unchanged, which is the upgrade guarantee');
        is($N->encode_config_volume_name('ps1', 100, 'snap'),
            'pve-ps1-100-vmconf-snap', '... and so is every other object');
    }

    # Configured: every object moves together. A prefix that applied to some
    # names and not others would be worse than none.
    {
        local $PVE::Storage::Custom::DellEMC::Common::Naming::NAME_PREFIX = 'clusterA';

        is($N->volume_prefix('ps1'), 'clusterA-ps1-', 'the configured prefix is used');
        is($N->encode_volume_name('ps1', 100, 0), 'clusterA-ps1-100-disk0',
            'a disk carries it');
        is($N->encode_cloudinit_name('ps1', 100), 'clusterA-ps1-100-cloudinit',
            'cloud-init carries it');
        is($N->encode_config_volume_name('ps1', 100, 'snap'),
            'clusterA-ps1-100-vmconf-snap', 'the config volume carries it');
        is($N->encode_volume_group_name('ps1', 100), 'clusterA-ps1-100-vg',
            'the volume group carries it');

        # And the ownership gate follows, or the plugin would refuse to manage
        # what it just created.
        ok($N->is_pve_managed_volume('clusterA-ps1-100-disk0', 'ps1'),
            'a volume created under the configured prefix is recognised as ours');
        ok(!$N->is_pve_managed_volume('pve-ps1-100-disk0', 'ps1'),
            '... and one under a different prefix is not, which is the point:'
          . ' that is the other cluster\x27s volume');
    }

    # Two clusters, same storage id: different namespaces. This is the whole
    # feature.
    {
        my $a = do {
            local $PVE::Storage::Custom::DellEMC::Common::Naming::NAME_PREFIX = 'clusterA';
            $N->encode_volume_name('ps1', 100, 0);
        };
        my $b = do {
            local $PVE::Storage::Custom::DellEMC::Common::Naming::NAME_PREFIX = 'clusterB';
            $N->encode_volume_name('ps1', 100, 0);
        };
        isnt($a, $b,
            'two clusters using the same storage id no longer collide');
    }
}

# ---------------------------------------------------------------------------
# A zero-padded number is not the same name
#
# The encoders never write a leading zero. Decoded through '+ 0', a volume
# somebody named 'pve-ps1-0100-disk0' became vm-100-disk-0: a second object
# answering to a real disk's name, and passing the ownership gate as one.
# ---------------------------------------------------------------------------

for my $N (@FAMILIES) {
    my ($family) = $N =~ /DellEMC::(\w+)::Naming/;
    my $canon = $N->pve_volname_to_array('ps1', 'vm-100-disk-3');
    (my $padded_vm   = $canon) =~ s/-100-/-0100-/;
    (my $padded_disk = $canon) =~ s/3\z/03/;

    ok($N->is_pve_managed_volume($canon, 'ps1'), "$family: '$canon' is ours");
    ok(!$N->is_pve_managed_volume($padded_vm, 'ps1'),
        "$family: '$padded_vm' is not - no encoder writes a padded vmid");
    ok(!$N->is_pve_managed_volume($padded_disk, 'ps1'),
        "$family: '$padded_disk' is not - nor a padded disk number");
}

done_testing();
