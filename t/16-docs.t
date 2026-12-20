#!/usr/bin/perl
# Documentation that has drifted from the code.
#
# Every one of these storages is configured by hand from
# docs/CONFIGURATION.md. An option that exists but is not documented cannot be
# found; an option that is documented but does not exist is worse, because the
# operator writes it into storage.cfg and PVE refuses the whole storage.
#
# The bilingual rule is the other half: both languages exist, and both are
# reachable from each other.
#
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

BEGIN {
    eval { require PVE::Storage::Plugin; 1 }
        or plan skip_all => 'PVE::Storage::Plugin is not available (not a Proxmox VE node)';
}

use PVE::Storage::Custom::DellPowerStorePlugin;
use PVE::Storage::Custom::DellPowerVaultPlugin;
use PVE::Storage::Custom::DellPowerFlexPlugin;
use PVE::Storage::Custom::DellUnityPlugin;
use PVE::Storage::Custom::DellEMC::Common::Schema;

my @PLUGINS = qw(
    PVE::Storage::Custom::DellPowerStorePlugin
    PVE::Storage::Custom::DellPowerVaultPlugin
    PVE::Storage::Custom::DellPowerFlexPlugin
    PVE::Storage::Custom::DellUnityPlugin
);

my $DOCS = -d 'docs' ? 'docs' : '../docs';

sub slurp {
    my ($path) = @_;
    open(my $fh, '<', $path) or return undef;
    local $/;
    my $content = <$fh>;
    close($fh);
    return $content;
}

# ---------------------------------------------------------------------------
# Every option this plugin accepts is documented, in both languages
# ---------------------------------------------------------------------------

my %declared;
for my $plugin (@PLUGINS) {
    my $props = $plugin->properties();
    $declared{$_} = 1 for grep { /^(?:dell|pstore|pvault|pflex|unity)-/ } keys %$props;
}

ok(scalar(keys %declared) > 15, 'the plugins declare a set of options')
    or BAIL_OUT('no options found; the rest of this file is void');

for my $language ('', '_zh-TW') {
    my $file = "$DOCS/CONFIGURATION$language.md";
    my $text = slurp($file);

    ok(defined $text, "$file exists") or next;

    my @missing = grep { $text !~ /\Q`$_`\E/ } sort keys %declared;

    is_deeply(\@missing, [], "$file documents every option")
        or diag("undocumented: @missing");

    # And nothing documented that does not exist. An operator who copies one
    # of these into storage.cfg gets the whole storage refused.
    my %mentioned;
    while ($text =~ /^\|\s*`((?:dell|pstore|pvault|pflex|unity)-[a-z0-9-]+)`/gm) {
        $mentioned{$1} = 1;
    }

    my @phantom = grep { !$declared{$_} } sort keys %mentioned;
    is_deeply(\@phantom, [], "$file documents no option that does not exist")
        or diag("documented but not declared: @phantom");
}

# ---------------------------------------------------------------------------
# Both languages exist and point at each other
# ---------------------------------------------------------------------------

{
    opendir(my $dh, $DOCS) or BAIL_OUT("cannot read $DOCS");
    my @docs = sort grep { /\.md$/ } readdir($dh);
    closedir($dh);

    my @english = grep { !/_zh-TW\.md$/ } @docs;

    ok(scalar(@english) > 5, 'there is a documentation set to check');

    for my $doc (@english) {
        (my $chinese = $doc) =~ s/\.md$/_zh-TW.md/;

        ok(-f "$DOCS/$chinese", "$doc has a Traditional Chinese counterpart");

        my $en = slurp("$DOCS/$doc")     // '';
        my $zh = slurp("$DOCS/$chinese") // '';

        like($en, qr/\Q$chinese\E/, "$doc links to $chinese");
        like($zh, qr/\Q$doc\E/, "$chinese links back to $doc") if length $zh;
    }

    # The top-level pair too.
    for my $pair (['README.md', 'README_zh-TW.md'],
                  ['CHANGELOG.md', 'CHANGELOG_zh-TW.md']) {
        my ($en_file, $zh_file) = @$pair;
        ok(-f $en_file && -f $zh_file, "$en_file and $zh_file both exist");
    }
}

# ---------------------------------------------------------------------------
# The documentation must not promise what the code refuses
# ---------------------------------------------------------------------------

{
    # Every family that does not offer the config backup has to be named as
    # such wherever the feature is described, or an operator will look for a
    # volume that is never created.
    my $vault = 'PVE::Storage::Custom::DellPowerVaultPlugin';
    is($vault->supports_config_backup(), 0,
        'PowerVault does not offer the config backup volume');

    for my $file ("$DOCS/../README.md", "$DOCS/../README_zh-TW.md",
                  "$DOCS/index.html") {
        my $text = slurp($file) // '';
        next unless length $text;

        like($text, qr/PowerVault/, "$file mentions PowerVault at all");
        like($text, qr/dell-config-backup/,
            "$file names the option that controls the config backup");
    }
}

# ---------------------------------------------------------------------------
# Claims about the multipath rules stay in the documentation
# ---------------------------------------------------------------------------

{
    # The README must keep telling operators to never run the system-wide
    # flush. Naming the command here is what the flush guard's never-rule
    # allowance is for.
    for my $file ("$DOCS/../README.md", "$DOCS/../README_zh-TW.md") {
        my $text = slurp($file) // '';
        next unless length $text;

        like($text, qr/multipath\s+-F/,   # never run this; see check-multipath-flush
            "$file still carries the rule about the system-wide flush");
    }

    my $trouble = slurp("$DOCS/TROUBLESHOOTING.md") // '';
    like($trouble, qr/disablequeueing/,
        'troubleshooting still gives the safe flush sequence');
}

# ---------------------------------------------------------------------------
# The recovery tool's own surface
#
# It is operator-facing code that runs during an outage. A broken option table
# only fails at runtime — Getopt::Long validates its specification when it is
# called, not when the file compiles — and that is the worst possible moment
# to find out.
# ---------------------------------------------------------------------------

SKIP: {
    my $tool = -f 'bin/pve-dell-config-get' ? 'bin/pve-dell-config-get'
             : '../bin/pve-dell-config-get';
    skip 'the recovery tool is not in this tree', 4 unless -f $tool;

    my $help = `perl -Ilib $tool --help 2>&1`;
    my $status = $? >> 8;

    is($status, 0, '--help exits cleanly');
    like($help, qr/pve-dell-config-get \S+ - recover VM configurations/,
        '... and names itself and its version');
    like($help, qr/--recover/, '... and documents recover mode');

    # The version has to match the package being built, or an operator
    # reporting a problem reports the wrong one.
    my $makefile = slurp('Makefile') // slurp('../Makefile') // '';
    my ($version) = $makefile =~ /^VERSION\s*=\s*(\S+)/m;

    SKIP: {
        skip 'cannot read the version from the Makefile', 1 unless $version;
        like($help, qr/\Q$version\E/,
            "... and reports the version being built ($version)");
    }
}

# ---------------------------------------------------------------------------
# The field-name table in TESTING.md must not drift
#
# Two of the worst defects found before the first hardware run were field
# names that did not exist. The table exists so an operator can compare it
# against one real response; a field the code reads but the table omits is a
# field nobody will check.
# ---------------------------------------------------------------------------

{
    my $testing = slurp("$DOCS/TESTING.md") // '';

    ok(length $testing, 'docs/TESTING.md is readable') or skip 'no doc', 1;

    my @sources = (
        'lib/PVE/Storage/Custom/DellEMC/PowerVault/API.pm',
        'lib/PVE/Storage/Custom/DellEMC/PowerStore/API.pm',
        'lib/PVE/Storage/Custom/DellEMC/PowerFlex/API.pm',
    );

    # Names this plugin writes rather than reads: request bodies it composes
    # and its own internal state. Only what comes BACK from an array belongs
    # in the table.
    my %not_a_response_field = map { $_ => 1 } qw(
        compressionMethod description expiration_timestamp
        force_internal_snapshots generation session_ttl token
        volumeSizeInKb storagePoolId volumeType removeMode
        snapshotDefs sizeInGB allowMultipleMappings
    );

    my %seen;
    for my $file (@sources) {
        my $text = slurp($file) // slurp("../$file") // '';
        next unless length $text;

        # Direct reads, ->{field} and ->{'field'}.
        my @fields;
        while ($text =~ /->\{'?([a-zA-Z][a-zA-Z0-9_.-]{3,})'?\}/g) {
            push @fields, $1;
        }

        # And indirect ones. A field read through a variable —
        # `for my $key (qw(sdcId hostId)) { $row->{$key} }` — is invisible to
        # the pattern above, which is how mappedHostInfo reached a release
        # without a line in the table. A qw() list of camelCase or
        # hyphenated words in these files is a field list; nothing else in
        # them looks like that.
        while ($text =~ /\bqw\(\s*([^)]*?)\s*\)/gs) {
            my $list = $1;
            next unless $list =~ /^[\sA-Za-z0-9_.-]+$/;
            for my $word (split /\s+/, $list) {
                next unless length($word) > 3;
                next unless $word =~ /[a-z][A-Z]/ || $word =~ /-/;
                push @fields, $word;
            }
        }

        for my $field (@fields) {
            next if $not_a_response_field{$field};
            # Keys this plugin puts into its own hashes.
            next if $field =~ /^(?:portal|iqn|wwid|ctime|used|size|volume|
                                  snapname|storage|diskid|type|first_seen|
                                  miss|created|pid|snapshot|ancestor|row|
                                  parent|basename|basevmid|isBase|vmid|
                                  source_id|nqn|state|ana|address|scheme|
                                  timeout|retries|storeid|logger|port|
                                  username|password|portal_probe|health)$/x;
            $seen{$field}++;
        }
    }

    my @undocumented = grep { $testing !~ /\Q$_\E/ } sort keys %seen;

    is_deeply(\@undocumented, [],
        'every array field the clients read appears in the field-name table')
        or diag("missing from docs/TESTING.md: @undocumented");
}

# ---------------------------------------------------------------------------
# Every family the code registers appears in every family enumeration
#
# The docs site's family table said Unity XT was "not scheduled" while the
# same page's option table, feature matrix and disclaimer had never heard of
# it at all - because each list was written by hand at a different time, and
# nothing failed when a new family arrived. Now something does: every table
# or list on the site that enumerates three of the families must name the
# fourth, and the READMEs must carry a pvesm-add example for each type.
# ---------------------------------------------------------------------------

{
    my @types = map { $_->type() } @PLUGINS;

    my $html = slurp("$DOCS/index.html") // '';
    ok(length $html, 'the docs site is readable');

    my @stale;
    my $n = 0;
    while ($html =~ m{<(table|ul)[^>]*>(.*?)</\1>}gs) {
        my $block = $2;
        $n++;
        next unless $block =~ /PowerStore/ && $block =~ /PowerVault/
                 && $block =~ /PowerFlex/;
        push @stale, "block ending at offset " . pos($html)
            unless $block =~ /Unity/;
    }
    ok($n > 10, 'the block scan actually found the tables')
        or diag('the extraction regex no longer matches; fix the TEST');
    is_deeply(\@stale, [],
        'every family enumeration on the site includes Unity')
        or diag(join("\n  ", '', @stale));

    for my $file ("$DOCS/../README.md", "$DOCS/../README_zh-TW.md") {
        my $text = slurp($file) // '';
        my @missing = grep { $text !~ /pvesm add \Q$_\E/ } @types;
        is_deeply(\@missing, [], "$file carries a pvesm-add example for every type")
            or diag("missing: @missing");
    }
}

# ---------------------------------------------------------------------------
# The documentation site's navigation
#
# A link added without the class the others carry renders as bare inline text
# in the middle of the sidebar — which is what shipped in 0.8.4, and what a
# screenshot caught rather than any check here. Anchors and sections are
# matched both ways: a link to a section that does not exist scrolls nowhere,
# and a section no link reaches is one nobody finds.
# ---------------------------------------------------------------------------

{
    my $file = 'docs/index.html';
  SKIP: {
        skip "$file not found", 4 unless -f $file;

        my $html = do {
            open my $fh, '<:encoding(UTF-8)', $file or die "$file: $!";
            local $/;
            <$fh>;
        };

        my @links = $html =~ /<a href="#([^"]+)"([^>]*)>/g;
        my (@targets, @unstyled);
        while (@links) {
            my ($target, $attrs) = splice(@links, 0, 2);
            next unless $attrs =~ /sidebar__link/ || $html =~ /id="sidebar"/;
            push @targets, $target if $attrs =~ /sidebar__link/;
            push @unstyled, $target
                if $attrs !~ /sidebar__link/ && $html =~ /\Q<a href="#$target"$attrs>\E/
                && index($html, "<a href=\"#$target\"$attrs>") < index($html, 'main-content');
        }

        is_deeply(\@unstyled, [],
            'every sidebar link carries sidebar__link — one without it renders'
          . ' as bare inline text between the styled ones')
            or diag("  @unstyled");

        my %section = map { $_ => 1 }
            ($html =~ /<section class="doc-section" id="([^"]+)"/g),
            ($html =~ /\bid="(hero|disclaimer)"/g);

        my @dangling = grep { !$section{$_} } @targets;
        is_deeply(\@dangling, [],
            'every sidebar link points at a section that exists')
            or diag("  @dangling");

        my %linked = map { $_ => 1 } @targets;
        my @unreachable = grep { !$linked{$_} && !/^(hero|disclaimer)$/ }
                          sort keys %section;
        is_deeply(\@unreachable, [],
            'every section is reachable from the sidebar')
            or diag("  @unreachable");

        cmp_ok(scalar(@targets), '>', 10, 'the sidebar was actually parsed');
    }
}

# ---------------------------------------------------------------------------
# A document may not offer a data path the code has no option for
#
# For a long time every document listed SAS beside iSCSI and FC as a
# PowerVault data path, in the register of things merely awaiting hardware.
# It was never that: dell-protocol's enum has no 'sas' in it, so such a
# storage cannot be configured at all, and supported_protocols on the SAN
# families answers iscsi and fc. A reader with a SAS-attached ME was told a
# path existed that no code and no option ever backed.
#
# That is lesson 62's shape in prose rather than in a method: a capability
# advertised with nothing behind it. "Not verified" and "not implemented" are
# different claims and a reader plans differently around each, so the enum is
# what the documents are checked against.
#
# The check is deliberately narrow. It looks only at the rows where a document
# names a family's data path, because that is where a reader reads an offer.
# Prose that discusses SAS as absent - which docs/TESTING.md now does at
# length - has to remain possible to write.
# ---------------------------------------------------------------------------

{
    # common_properties, not properties: the latter records which family
    # class declared the shared options, and a test must not claim that.
    my $schema =
        PVE::Storage::Custom::DellEMC::Common::Schema->common_properties();
    my $enum = $schema->{'dell-protocol'}{enum} // [];
    my %configurable = map { lc($_) => 1 } @$enum;

    ok(scalar(keys %configurable) > 1, 'dell-protocol declares an enum')
        or diag('nothing was read, so this test is not testing anything');

    # Every protocol word a reader might meet, and whether an operator could
    # actually put it in a storage configuration.
    my @claimable = qw(iscsi fc sas nvme sdc fcoe infiniband);
    my @unbacked = grep { !$configurable{$_} } @claimable;

    my @docs = grep { -f $_ } qw(
        README.md README_zh-TW.md
        docs/ARCHITECTURE.md docs/ARCHITECTURE_zh-TW.md
        docs/index.html
    );

    ok(scalar(@docs) >= 4, 'the documents that carry a data-path table exist');

    for my $file (@docs) {
        my $src = do {
            open my $fh, '<:encoding(UTF-8)', $file or die "$file: $!";
            local $/;
            <$fh>;
        };

        my @bad;
        my $lineno = 0;
        for my $line (split /\n/, $src, -1) {
            $lineno++;

            # A DATA PATH cell, which is where a reader reads an offer:
            # 'iSCSI / FC (dm-multipath)', 'NVMe/TCP or SDC'. Narrow on
            # purpose. A roadmap row that says "SAS not implemented" names
            # the word too, and saying so is the correction, not the defect.
            next unless $line =~ m{dm-multipath|NVMe/TCP}i;

            # And an explicit denial stays writable anywhere.
            next if $line =~ m{not implemented|not supported|尚未實作|不支援}i;

            for my $word (@unbacked) {
                # Word boundaries on both sides, so 'FC' does not match
                # inside 'FCoE' and 'sas' does not match inside 'sas_address'.
                next unless $line =~ /(?<![A-Za-z])\Q$word\E(?![A-Za-z])/i;
                push @bad, "line $lineno names '$word': $line";
            }
        }

        is(scalar(@bad), 0,
            "$file offers no data path dell-protocol cannot be set to")
            or diag("  " . join("\n  ", @bad));
    }
}

# ---------------------------------------------------------------------------
# A document that counts the families counts them correctly
#
# "three storage types are code complete" survived the whole of Unity's
# development, in both languages, and so did "check the three types
# registered" in the first-run guide and "the three plugin modules" in the
# release plan. A number in prose goes stale silently: nothing fails, and the
# reader is simply told there is less here than there is. The docs site's own
# test count had exactly this problem for eleven releases, which is why
# check-doc-test-count exists.
#
# The number is taken from the plugin classes themselves rather than written
# down again here. index.html and the changelogs are excluded on purpose:
# they carry history, and "the three families need three different FC
# identifier formats" was true when it was written.
# ---------------------------------------------------------------------------

{
    my @families = qw(
        PVE::Storage::Custom::DellPowerStorePlugin
        PVE::Storage::Custom::DellPowerVaultPlugin
        PVE::Storage::Custom::DellPowerFlexPlugin
        PVE::Storage::Custom::DellUnityPlugin
    );
    my $expected = scalar @families;

    my %word = (
        two => 2, three => 3, four => 4, five => 5, six => 6,
        "\x{5169}" => 2, "\x{4e09}" => 3, "\x{56db}" => 4,
        "\x{4e94}" => 5, "\x{516d}" => 6,
    );

    my @docs = grep { -f $_ } qw(
        README.md README_zh-TW.md
        docs/ARCHITECTURE.md docs/ARCHITECTURE_zh-TW.md
        docs/FIRST_RUN.md docs/FIRST_RUN_zh-TW.md
        docs/RELEASE_TESTING.md docs/RELEASE_TESTING_zh-TW.md
        docs/QUICKSTART.md docs/QUICKSTART_zh-TW.md
        docs/TESTING.md docs/TESTING_zh-TW.md
    );
    ok(scalar(@docs) >= 8, 'the documents that count families were found');

    for my $file (@docs) {
        my $src = do {
            open my $fh, '<:encoding(UTF-8)', $file or die "$file: $!";
            local $/;
            <$fh>;
        };

        my @bad;
        my $lineno = 0;
        for my $line (split /\n/, $src, -1) {
            $lineno++;

            # Only constructions that state a TOTAL. A number in front of
            # "families" is usually not one: "two families have run against
            # real hardware" is a count of what has been tested, and "if two
            # plugins declare the same name" is a hypothetical. Trying to tell
            # those apart by pattern is guessing at intent, and a guard that
            # guesses produces exceptions until somebody switches it off. So
            # this matches three unambiguous shapes and nothing else.
            while ($line =~ /\b(two|three|four|five|six)\s+storage\s+types?\b/gi) {
                my $n = $word{lc $1};
                push @bad, "line $lineno: '$1 storage types' but there are $expected"
                    if $n && $n != $expected;
            }
            while ($line =~ /\ball\s+(two|three|four|five|six)\s+
                             (types?|plugins?|families)\b/gix) {
                my $n = $word{lc $1};
                push @bad, "line $lineno: 'all $1 $2' but there are $expected"
                    if $n && $n != $expected;
            }
            while ($line =~ /\b(two|three|four|five|six)\s+types?\s+register/gi) {
                my $n = $word{lc $1};
                push @bad, "line $lineno: '$1 types registered' but there are $expected"
                    if $n && $n != $expected;
            }

            # Chinese: the same three shapes. 個 followed by 都 or 皆 is the
            # "all of them" construction; without it the number is usually
            # counting something else.
            while ($line =~ /([\x{5169}\x{4e09}\x{56db}\x{4e94}\x{516d}])\x{500b}\s*storage\s*type/gi) {
                my $n = $word{$1};
                push @bad, "line $lineno: '$1\x{500b} storage type' but there are $expected"
                    if $n && $n != $expected;
            }
            while ($line =~ /([\x{5169}\x{4e09}\x{56db}\x{4e94}\x{516d}])\x{500b}\s*
                             (?:type|plugin|\x{5916}\x{639b}|\x{7cfb}\x{5217})
                             [^\x{3002}]{0,6}?[\x{90fd}\x{7686}]/gix) {
                my $n = $word{$1};
                push @bad, "line $lineno: '$1\x{500b} ... \x{90fd}' but there are $expected"
                    if $n && $n != $expected;
            }
        }

        is(scalar(@bad), 0, "$file counts the families correctly")
            or diag("  " . join("\n  ", @bad));
    }
}

done_testing();
