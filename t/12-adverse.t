#!/usr/bin/perl
# Adverse conditions, against a real socket.
#
# The fake user agent in t/07 checks request shape. It cannot tell you what
# happens when the thing on the other end is not a working array: a management
# interface that accepts the connection and then says nothing, one that closes
# mid-body, one that answers 200 with HTML because a proxy intercepted the
# request. Those are the states a storage array is actually found in, and the
# only outcome that matters for each is the same: fail, quickly, with
# something the operator can act on. Never hang.
#
# So this starts a real HTTP server that behaves badly on purpose.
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
use IO::Socket::INET;
use POSIX ();
use Time::HiRes qw(time);

BEGIN {
    eval { require LWP::UserAgent; require JSON; require URI; 1 }
        or plan skip_all => 'libwww-perl, libjson-perl or liburi-perl is missing';
}

use PVE::Storage::Custom::DellEMC::PowerStore::API;
use PVE::Storage::Custom::DellEMC::PowerVault::API;
use PVE::Storage::Custom::DellEMC::Unity::API;

my $PS = 'PVE::Storage::Custom::DellEMC::PowerStore::API';
my $PV = 'PVE::Storage::Custom::DellEMC::PowerVault::API';
my $UN = 'PVE::Storage::Custom::DellEMC::Unity::API';

# ---------------------------------------------------------------------------
# A server that misbehaves in a chosen way
# ---------------------------------------------------------------------------

# Returns ($port, $pid). The child serves one connection per accept and then
# does whatever $mode says.
sub start_server {
    my ($mode) = @_;

    my $listener = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1',
        LocalPort => 0,
        Proto     => 'tcp',
        Listen    => 16,
        ReuseAddr => 1,
    ) or return (undef, undef);

    my $port = $listener->sockport;

    my $pid = fork();
    return (undef, undef) unless defined $pid;

    if ($pid == 0) {
        # Child: never return to the test file.
        $SIG{ALRM} = sub { POSIX::_exit(0) };
        alarm(60);

        while (my $client = $listener->accept()) {
            $client->autoflush(1);

            # Read the request line and headers so the client is not blocked
            # writing while we decide what to do.
            while (my $line = <$client>) {
                last if $line =~ /^\r?\n$/;
            }

            if ($mode eq 'silent') {
                # Accept and say nothing at all, keeping the socket open.
                sleep 60;
            } elsif ($mode eq 'truncated') {
                print $client "HTTP/1.0 200 OK\r\n"
                    . "Content-Type: application/json\r\n"
                    . "Content-Length: 400\r\n\r\n"
                    . '[{"id":"v1","name":"pve-';
                # ...and stop, mid-object.
            } elsif ($mode eq 'html') {
                my $body = "<html><body>Authentication portal</body></html>";
                print $client "HTTP/1.0 200 OK\r\n"
                    . "Content-Type: text/html\r\n"
                    . "Content-Length: " . length($body) . "\r\n\r\n$body";
            } elsif ($mode eq 'empty') {
                # Close immediately without writing a byte.
            } elsif ($mode eq 'server_error') {
                my $body = '{"messages":[{"code":"0xE0","severity":"Error",'
                    . '"message_l10n":"internal error"}]}';
                print $client "HTTP/1.0 500 Internal Server Error\r\n"
                    . "Content-Type: application/json\r\n"
                    . "Content-Length: " . length($body) . "\r\n\r\n$body";
            } elsif ($mode eq 'unauthorized') {
                my $body = '{"messages":[{"message_l10n":"invalid credentials"}]}';
                print $client "HTTP/1.0 401 Unauthorized\r\n"
                    . "Content-Type: application/json\r\n"
                    . "Content-Length: " . length($body) . "\r\n\r\n$body";
            } elsif ($mode eq 'redirect') {
                # What a real Unity answers when X-EMC-REST-CLIENT is
                # missing, and what a captive portal answers to everything:
                # a redirect towards a web UI. A client that follows it gets
                # HTML and reports "not JSON" - the symptom, not the cause.
                print $client "HTTP/1.0 302 Found\r\n"
                    . "Location: http://127.0.0.1:1/web-ui/login\r\n"
                    . "Content-Length: 0\r\n\r\n";
            } elsif ($mode eq 'unity_ok') {
                # The smallest believable Unity: a CSRF token and one pool.
                my $body = '{"entries":[{"content":{"id":"pool_1",'
                    . '"name":"A","sizeTotal":1000,"sizeFree":400}}]}';
                print $client "HTTP/1.0 200 OK\r\n"
                    . "Content-Type: application/json\r\n"
                    . "EMC-CSRF-TOKEN: real-socket-token\r\n"
                    . "Content-Length: " . length($body) . "\r\n\r\n$body";
            } elsif ($mode eq 'giant_header') {
                # A login that answers 200 but without the token header.
                print $client "HTTP/1.0 200 OK\r\n"
                    . "Content-Type: application/json\r\n"
                    . "Content-Length: 2\r\n\r\n[]";
            }

            close($client);
        }

        POSIX::_exit(0);
    }

    close($listener);
    return ($port, $pid);
}

sub stop_server {
    my ($pid) = @_;
    return unless $pid;
    kill('KILL', $pid);
    waitpid($pid, 0);
    return;
}

sub powerstore_on {
    my ($port, %args) = @_;
    return $PS->new(
        portal   => '127.0.0.1',
        port     => $port,
        scheme   => 'http',
        username => 'pveadmin',
        password => 'secret',
        storeid  => 'ps1',
        type     => 'dellpowerstore',
        timeout  => $args{timeout} // 3,
        retries  => $args{retries} // 1,
        %args,
    );
}

# Run $code and return (elapsed_seconds, error_or_undef). Fails the test if it
# takes longer than $limit — a hang is the one outcome that is never
# acceptable, whatever the array is doing.
sub timed_failure {
    my ($code, $limit, $name) = @_;

    my $started = time();
    my $ok = eval { $code->(); 1 };
    my $err = $@;
    my $elapsed = time() - $started;

    ok(!$ok, "$name: fails rather than returning something made up");
    cmp_ok($elapsed, '<', $limit, "$name: gives up within ${limit}s (took "
        . sprintf('%.1f', $elapsed) . "s)");

    return ($elapsed, $err);
}

# ---------------------------------------------------------------------------
# The array accepts the connection and then says nothing
#
# This is what a management gateway looks like when it is overloaded rather
# than down, and it is the case a plain TCP check cannot detect. The health
# path exists to bound exactly this.
# ---------------------------------------------------------------------------

{
    my ($port, $pid) = start_server('silent');

    SKIP: {
        skip 'cannot start a local server', 4 unless $port;

        my $api = powerstore_on($port, timeout => 3, retries => 1);

        my ($elapsed, $err) = timed_failure(
            sub { $api->cluster_get() }, 10, 'a silent array');

        like($err // '', qr/ps1|dellpowerstore/,
            'the error names the storage it belongs to');
        unlike($err // '', qr/at \S+ line \d+/,
            'and does not carry a Perl file and line number');

        stop_server($pid);
    }
}

# ---------------------------------------------------------------------------
# The response stops mid-body
# ---------------------------------------------------------------------------

{
    my ($port, $pid) = start_server('truncated');

    SKIP: {
        skip 'cannot start a local server', 3 unless $port;

        my $api = powerstore_on($port, timeout => 3, retries => 1);
        my ($elapsed, $err) = timed_failure(
            sub { $api->volume_list('pve-ps1-') }, 15, 'a truncated response');

        # Half a JSON array must never be read as "no volumes": the orphan
        # reaper would take that as every volume having been deleted.
        ok(defined $err && length $err, 'the failure is reported, not swallowed');

        stop_server($pid);
    }
}

# ---------------------------------------------------------------------------
# Something answers 200 with HTML
#
# A captive portal, a proxy, or the wrong port. The body parses as neither
# JSON nor an error, and the client must not treat it as an empty collection.
# ---------------------------------------------------------------------------

{
    my ($port, $pid) = start_server('html');

    SKIP: {
        skip 'cannot start a local server', 3 unless $port;

        my $api = powerstore_on($port, timeout => 3, retries => 1);
        my ($elapsed, $err) = timed_failure(
            sub { $api->cluster_get() }, 15, 'an HTML response');

        like($err // '', qr/JSON|token|PowerStore/i,
            'and says what was wrong with it');

        stop_server($pid);
    }
}

# ---------------------------------------------------------------------------
# The connection is closed without a response at all
# ---------------------------------------------------------------------------

{
    my ($port, $pid) = start_server('empty');

    SKIP: {
        skip 'cannot start a local server', 2 unless $port;

        my $api = powerstore_on($port, timeout => 3, retries => 1);
        timed_failure(sub { $api->cluster_get() }, 15, 'a closed connection');

        stop_server($pid);
    }
}

# ---------------------------------------------------------------------------
# Credentials the array keeps refusing
#
# A retry cannot fix a wrong password, and hammering an array with logins is
# how an account gets locked out. One extra attempt at most.
# ---------------------------------------------------------------------------

{
    my ($port, $pid) = start_server('unauthorized');

    SKIP: {
        skip 'cannot start a local server', 3 unless $port;

        my $api = powerstore_on($port, timeout => 3, retries => 3);
        my ($elapsed, $err) = timed_failure(
            sub { $api->cluster_get() }, 20, 'refused credentials');

        like($err // '', qr/401|authentication|credential/i,
            'the message points at the credentials');

        stop_server($pid);
    }
}

# ---------------------------------------------------------------------------
# A login that succeeds but hands back no token
# ---------------------------------------------------------------------------

{
    my ($port, $pid) = start_server('giant_header');

    SKIP: {
        skip 'cannot start a local server', 3 unless $port;

        my $api = powerstore_on($port, timeout => 3, retries => 1);
        my ($elapsed, $err) = timed_failure(
            sub { $api->cluster_get() }, 15, 'a login with no token');

        like($err // '', qr/DELL-EMC-TOKEN|management address/i,
            'and says the endpoint may not be a PowerStore');

        stop_server($pid);
    }
}

# ---------------------------------------------------------------------------
# A POST that fails with 5xx must never be retried
#
# The request may have reached the array and taken effect even though the
# response did not come back. Retrying a create is how one PVE disk becomes
# two volumes on the array, one of which nothing will ever delete.
# ---------------------------------------------------------------------------

{
    my $listener = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp',
        Listen => 16, ReuseAddr => 1,
    );

    SKIP: {
        skip 'cannot start a local server', 4 unless $listener;

        my $port = $listener->sockport;
        pipe(my $count_r, my $count_w) or die "pipe: $!";

        my $pid = fork();
        die 'fork failed' unless defined $pid;

        if ($pid == 0) {
            close($count_r);
            $count_w->autoflush(1);   # or the count dies with the child
            $SIG{ALRM} = sub { POSIX::_exit(0) };
            alarm(60);

            my $posts = 0;
            while (my $client = $listener->accept()) {
                $client->autoflush(1);

                my $request_line = <$client> // '';
                while (my $line = <$client>) { last if $line =~ /^\r?\n$/ }

                if ($request_line =~ /^GET \S*login_session/) {
                    print $client "HTTP/1.0 200 OK\r\n"
                        . "DELL-EMC-TOKEN: tok\r\n"
                        . "Content-Type: application/json\r\n"
                        . "Content-Length: 2\r\n\r\n[]";
                } elsif ($request_line =~ /^POST/) {
                    $posts++;
                    print $count_w "$posts\n";
                    print $client "HTTP/1.0 500 Internal Server Error\r\n"
                        . "Content-Length: 0\r\n\r\n";
                } else {
                    print $client "HTTP/1.0 200 OK\r\n"
                        . "Content-Type: application/json\r\n"
                        . "Content-Length: 2\r\n\r\n[]";
                }

                close($client);
            }

            POSIX::_exit(0);
        }

        close($count_w);
        close($listener);

        my $api = powerstore_on($port, timeout => 3, retries => 3);

        my $ok = eval { $api->volume_create('pve-ps1-100-disk0', 1024 * 1024); 1 };
        my $create_error = $@;
        ok(!$ok, 'a create that fails with 5xx is reported as a failure');

        # Read what the server counted before stopping it. Non-blocking, so a
        # server that wrote nothing cannot wedge the test.
        my $seen = 0;
        eval {
            local $SIG{ALRM} = sub { die "timeout\n" };
            alarm(3);
            my $line = <$count_r>;
            $seen = $line + 0 if defined $line;
            alarm(0);
        };
        alarm(0);

        kill('KILL', $pid);
        waitpid($pid, 0);
        close($count_r);

        is($seen, 1, 'and the POST is sent exactly once, never retried');
        like($create_error, qr/500|internal/i, 'the message carries the array status');

        # A GET is safe to retry, so the same client must still do so.
        my ($gport, $gpid) = start_server('server_error');
        SKIP: {
            skip 'cannot start a second server', 1 unless $gport;
            my $get_api = powerstore_on($gport, timeout => 2, retries => 2);
            eval { $get_api->get('/cluster') };
            ok($@, 'a GET that keeps failing still ends in an error');
            stop_server($gpid);
        }
    }
}

# ---------------------------------------------------------------------------
# PowerVault: HTTP 200 is not success
#
# This family answers 200 with an error in the status object. A client that
# reads the HTTP code would call a failed volume create a success.
# ---------------------------------------------------------------------------

{
    my $api = $PV->new(
        portal => '127.0.0.1', username => 'u', password => 'p',
        storeid => 'me5', type => 'dellpowervault',
    );

    is($api->_status_ok({ 'response-type' => 'Error', 'return-code' => -10058 }), 0,
        'an error status is a failure however the HTTP code looked');
    is($api->_status_ok({ 'response-type' => 'Success', 'return-code' => 0 }), 1,
        'and a success status is a success');
    is($api->_status_ok({ 'return-code' => 1 }), 1,
        'return code 1 is what login answers with');
    is($api->_status_ok({ 'return-code' => 2 }), 0,
        'anything else is a failure even without a response type');
    is($api->_status_ok({}), 1,
        'a reply with no status object at all is not treated as an error');
}

# ---------------------------------------------------------------------------
# A portal that is simply not there
#
# The TCP pre-check exists so that a node cabled to only half the array's
# ports does not spend 30s discovery plus 60s login on each unreachable one.
# ---------------------------------------------------------------------------

{
    require PVE::Storage::Custom::DellEMC::Common::ISCSI;

    my $probe = \&PVE::Storage::Custom::DellEMC::Common::ISCSI::probe_portal;

    # RFC 5737 documentation address: routed nowhere.
    my $started = time();
    my $reachable = $probe->('192.0.2.1', 3260, timeout => 2);
    my $elapsed = time() - $started;

    is($reachable, 0, 'an unreachable portal is reported unreachable');
    cmp_ok($elapsed, '<', 5,
        'within the probe timeout, not the iscsiadm one (took '
        . sprintf('%.1f', $elapsed) . 's)');

    is($probe->('192.0.2.1', 3260, timeout => 0), 1,
        'a timeout of 0 disables the pre-check, as documented');
}

# ---------------------------------------------------------------------------
# Unity, against the same misbehaving sockets
#
# Unity's transport has quirks of its own - a 302 that means "unauthorized",
# a CSRF token, a mandatory client header - and none of it had ever met a
# real socket that misbehaves. Every case must fail quickly, name the
# storage, and never hang.
# ---------------------------------------------------------------------------

sub unity_on {
    my ($portal, %args) = @_;
    return $UN->new(
        portal   => $portal,
        username => 'admin',
        password => 'secret',
        storeid  => 'u480',
        type     => 'dellunity',
        scheme   => 'http',
        timeout  => 3,
        retries  => $args{retries} // 1,
        %args,
    );
}

{
    # Accepts the connection and never says a word.
    my ($port, $pid) = start_server('silent');
    SKIP: {
        skip 'could not start a local server', 3 unless $port;

        my $api = unity_on("127.0.0.1:$port");
        my $start = time();
        my $ok = eval { $api->pool_list(); 1 };
        my $elapsed = time() - $start;

        ok(!$ok, 'Unity: a silent server is a failure, not a hang');
        cmp_ok($elapsed, '<=', 3 * 3 + 3, '... bounded by the timeout');
        like($@, qr/dellunity:u480/, '... and the error names the storage');
    }
    stop_server($pid);
}

{
    # 200 with HTML: a proxy or captive portal answered instead of the array.
    my ($port, $pid) = start_server('html');
    SKIP: {
        skip 'could not start a local server', 3 unless $port;

        my $api = unity_on("127.0.0.1:$port");
        my $ok = eval { $api->pool_list(); 1 };

        ok(!$ok, 'Unity: HTML instead of JSON is a failure');
        my $err = $@;
        like($err, qr/not JSON|Authentication portal/i,
            '... quoting enough of the body to identify the intercept');
        unlike($err, qr/ line \d+\./,
            '... and naming no Perl file and line: that is ours, not the'
          . ' array\'s, and in a task log it reads as a crash');
    }
    stop_server($pid);
}

{
    # A REAL 302 over a REAL socket, to ANOTHER address. The client must not
    # follow it - following would carry the Authorization header to a host
    # nobody chose - and the error must say why it stopped.
    my ($port, $pid) = start_server('redirect');
    SKIP: {
        skip 'could not start a local server', 2 unless $port;

        my $api = unity_on("127.0.0.1:$port");
        my $ok = eval { $api->pool_list(); 1 };

        ok(!$ok, 'Unity: a redirect is refused, not followed');
        like($@, qr/not the management address.*not\s+followed/s,
            '... and the error says it went elsewhere and was not followed');
    }
    stop_server($pid);
}

{
    # Controller failover, end to end over real sockets: the first address
    # is a dead port, the second is a working Unity. The request must arrive.
    my ($good_port, $good_pid) = start_server('unity_ok');
    SKIP: {
        skip 'could not start a local server', 3 unless $good_port;

        # A port that nothing listens on: connection refused, instantly.
        my $probe = IO::Socket::INET->new(LocalAddr => '127.0.0.1',
            LocalPort => 0, Proto => 'tcp', Listen => 1);
        my $dead_port = $probe->sockport;
        close($probe);   # released: connecting now gets ECONNREFUSED

        my $api = unity_on("127.0.0.1:$dead_port,127.0.0.1:$good_port",
            retries => 2);

        my $pools = eval { $api->pool_list() };
        ok($pools, 'the request survives a dead first controller') or diag($@);
        is($pools->[0]{name}, 'A', '... answered by the live one');
        like($api->{portal}, qr/:$good_port\z/,
            '... which is now the sticky current address');
    }
    stop_server($good_pid);
}

# ---------------------------------------------------------------------------
# Unity behind CAS: the login is redirected, and must be followed (issue #13)
#
# A Unity 480XT answered the login with a 302 to /cas/login. Every working
# Unity client follows that with a cookie jar. This server refuses what such
# an array refuses: no REST-client header is a 302 to the sign-in page; the
# sign-in needs the Basic credentials; the API needs the cookie the sign-in
# set, and without it redirects again.
# ---------------------------------------------------------------------------

sub cas_server {
    my (%o) = @_;
    my $listener = IO::Socket::INET->new(LocalAddr => '127.0.0.1',
        LocalPort => 0, Proto => 'tcp', Listen => 16, ReuseAddr => 1) or return;
    my $port = $listener->sockport;
    pipe(my $r, my $w) or return;
    my $pid = fork();
    return unless defined $pid;
    if ($pid == 0) {
        close($r);
        $w->autoflush(1);
        $SIG{ALRM} = sub { POSIX::_exit(0) };
        alarm(60);
        my $good = 'Basic ' . MIME::Base64::encode_base64('admin:secret', '');
        my $live = 0;   # cookies issued; 'expire' forgets them once
        while (my $client = $listener->accept()) {
            $client->autoflush(1);
            my $line = <$client> // '';
            my %h;
            while (my $l = <$client>) {
                last if $l =~ /^\r?\n$/;
                $h{lc $1} = $2 if $l =~ /^([^:]+):\s*(.*?)\r?\n\z/;
            }
            my ($method, $path) = $line =~ m{^(\S+) (\S+)};
            print $w "$path\n";
            my $redirect = sub {
                "HTTP/1.0 302 Found\r\nLocation: $_[0]\r\nContent-Length: 0\r\n\r\n";
            };
            my $cookie_ok = ($h{cookie} // '') =~ /mod_sec_emc=ok/ && $live;
            my $out;
            if ($o{loop}) {
                $out = $redirect->("/cas/login?service=x&n=" . int(rand(1e6)));
            } elsif ($path =~ m{^/cas/login}) {
                if (($h{authorization} // '') eq $good) {
                    $live = 1;
                    my ($svc) = $path =~ /service=([^&]+)/;
                    $out = "HTTP/1.0 302 Found\r\n"
                         . "Set-Cookie: mod_sec_emc=ok; Path=/\r\n"
                         . "Location: $svc?ticket=ST-SECRET-TICKET\r\n"
                         . "Content-Length: 0\r\n\r\n";
                } else {
                    $out = "HTTP/1.0 401 Unauthorized\r\nContent-Length: 0\r\n\r\n";
                }
            } elsif (($h{'x-emc-rest-client'} // '') ne 'true' || !$cookie_ok) {
                $out = $redirect->("/cas/login?service=$path");
            } elsif ($method eq 'POST'
                     && $path eq '/api/types/loginSessionInfo/action/logout') {
                # Like the array: a logout needs the session's cookie AND its
                # CSRF token, or it ends nothing.
                if (($h{'emc-csrf-token'} // '') eq 'cas-token') {
                    $live = 0;
                    print $w "LOGGED-OUT\n";
                    $out = "HTTP/1.0 204 No Content\r\nContent-Length: 0\r\n\r\n";
                } else {
                    $out = "HTTP/1.0 403 Forbidden\r\nContent-Length: 0\r\n\r\n";
                }
            } elsif ($path =~ m{^/api/types/loginSessionInfo}) {
                my $b = '{"entries":[]}';
                $out = "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n"
                     . "EMC-CSRF-TOKEN: cas-token\r\n"
                     . "Content-Length: " . length($b) . "\r\n\r\n$b";
            } else {
                if ($o{expire} && $path =~ m{^/api/types/pool}) {
                    $o{expire} = 0;
                    $live = 0;   # the session ages out once, here
                    $out = $redirect->("/cas/login?service=$path");
                } else {
                    my $b = '{"entries":[{"content":{"id":"pool_1","name":"A",'
                          . '"sizeTotal":1000,"sizeFree":400}}]}';
                    $out = "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n"
                         . "Content-Length: " . length($b) . "\r\n\r\n$b";
                }
            }
            print $client $out;
            close($client);
        }
        POSIX::_exit(0);
    }
    close($w);
    close($listener);
    return { port => $port, pid => $pid, pipe => $r };
}

require MIME::Base64;

{
    my $srv = cas_server();
    SKIP: {
        skip 'could not start a local server', 5 unless $srv;
        my $api = unity_on("127.0.0.1:$srv->{port}");
        my $pools = eval { $api->pool_list() };
        my $err = $@;
        my $seen = requests_seen($srv);
        ok($pools, 'Unity behind CAS: the login follows the sign-in and the'
            . ' request arrives') or diag($err);
        is($pools && $pools->[0]{name}, 'A', '... answered from the pool listing');
        is($seen->[0], '/api/types/loginSessionInfo',
            "... the login is Dell's documented one, loginSessionInfo");
        ok((grep { m{^/cas/login} } @$seen), '... by way of the CAS sign-in');
        is($api->{_session}{csrf}, 'cas-token',
            '... and the CSRF token comes from the end of the sign-in');
    }
}

{
    # The session is given back, with what the array needs to know which.
    my $srv = cas_server();
    SKIP: {
        skip 'could not start a local server', 2 unless $srv;
        my $api = unity_on("127.0.0.1:$srv->{port}");
        my $pools = eval { $api->pool_list() };
        $api->_logout();
        my $seen = requests_seen($srv);
        ok($pools, 'Unity: a working session first');
        ok((grep { $_ eq 'LOGGED-OUT' } @$seen),
            '... and a logout the array accepted ends it, cookie and CSRF token'
          . ' included') or diag(join(' ', @$seen));
    }
}

{
    my $srv = cas_server(loop => 1);
    SKIP: {
        skip 'could not start a local server', 3 unless $srv;
        my $api = unity_on("127.0.0.1:$srv->{port}");
        my $start = time();
        my $ok = eval { $api->pool_list(); 1 };
        my $err = $@;
        my $seen = requests_seen($srv);
        ok(!$ok && $err =~ /still being redirected after \d+ steps/,
            'a sign-in that never ends is refused, not followed forever') or diag($err);
        cmp_ok(scalar(@$seen), '<=', 7, '... after a bounded number of requests');
        unlike($err, qr/ticket|n=\d/,
            "... and the message carries no redirect query (a CAS ticket travels there)");
    }
}

{
    my $srv = cas_server(expire => 1);
    SKIP: {
        skip 'could not start a local server', 2 unless $srv;
        my $api = unity_on("127.0.0.1:$srv->{port}", retries => 2);
        my $pools = eval { $api->pool_list() };
        my $err = $@;
        requests_seen($srv);
        ok($pools, 'a 302 after the login is a lost session: logged in again'
            . ' and the request answered') or diag($err);
        is($pools && $pools->[0]{name}, 'A', '... with the real answer');
    }
}

{
    # The health client has ONE attempt. A refused session must still be
    # dropped, or every later poll presents it again until session_ttl ends.
    my $srv = cas_server(expire => 1);
    SKIP: {
        skip 'could not start a local server', 2 unless $srv;
        my $api = unity_on("127.0.0.1:$srv->{port}", retries => 1);
        my $first = eval { $api->pool_list(); 1 };
        my $second = eval { $api->pool_list() };
        my $err = $@;
        my $seen = requests_seen($srv);
        ok(!$first, 'one attempt: the poll that met the lost session fails');
        ok($second && (grep { $_ eq '/api/types/loginSessionInfo' } @$seen) == 2,
            '... and the next poll logs in again instead of reusing it') or diag($err);
    }
}

{
    # Wrong password: the sign-in answers 401, and the message says credentials.
    my $srv = cas_server();
    SKIP: {
        skip 'could not start a local server', 1 unless $srv;
        my $api = unity_on("127.0.0.1:$srv->{port}", password => 'wrong');
        my $ok = eval { $api->pool_list(); 1 };
        my $err = $@;
        requests_seen($srv);
        ok(!$ok && $err =~ /401.*credentials/s,
            'a refused sign-in is reported as the credentials') or diag($err);
    }
}

# ---------------------------------------------------------------------------
# A change is sent at most once after it has left this host
#
# Every ME command is a GET, 'expand volume size' among them, and the amount
# is ADDED to the volume. A 5xx after the array carried it out, sent again,
# grows the volume twice. A read timeout is the same case and is worse to
# miss: LWP reports it as an internal 500, which the multi-address failover
# read as "the array was never reached" and sent the change to the other
# controller - a POST included. Only a connection that could not be made is
# proof the request never went.
# ---------------------------------------------------------------------------

# Serves every connection with $respond->($request_line) and reports each
# request line through a pipe. $respond returns the raw response, undef to
# hold the connection open without answering, or [$response] to answer and
# then stop listening, so the next connection is refused.
sub counting_server {
    my ($respond) = @_;

    my $listener = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp',
        Listen => 16, ReuseAddr => 1,
    ) or return;
    my $port = $listener->sockport;
    pipe(my $r, my $w) or return;

    my $pid = fork();
    return unless defined $pid;
    if ($pid == 0) {
        close($r);
        $w->autoflush(1);
        $SIG{ALRM} = sub { POSIX::_exit(0) };
        alarm(60);
        while (my $client = $listener->accept()) {
            $client->autoflush(1);
            my $line = <$client> // '';
            while (my $h = <$client>) { last if $h =~ /^\r?\n$/ }
            $line =~ s/\r?\n\z//;
            print $w "$line\n";
            my $answer = $respond->($line);
            my $then_exit = ref($answer) eq 'ARRAY';
            $answer = $answer->[0] if $then_exit;
            if (defined $answer) {
                print $client $answer;
            } else {
                sleep 30;
            }
            close($client);
            # Answer, then stop listening: the next connection is refused.
            POSIX::_exit(0) if $then_exit;
        }
        POSIX::_exit(0);
    }
    close($w);
    close($listener);
    return { port => $port, pid => $pid, pipe => $r };
}

# Stops the server and returns every request line it saw.
sub requests_seen {
    my ($srv) = @_;
    kill('KILL', $srv->{pid});
    waitpid($srv->{pid}, 0);
    my $fh = $srv->{pipe};
    my @lines = <$fh>;
    close($fh);
    chomp @lines;
    return \@lines;
}

sub json_reply {
    my ($code, $body) = @_;
    # DELL-EMC-TOKEN is what a PowerStore login reads; the ME ignores it.
    return "HTTP/1.0 $code X\r\nContent-Type: application/json\r\n"
         . "DELL-EMC-TOKEN: tok\r\n"
         . "Content-Length: " . length($body) . "\r\n\r\n$body";
}

my $ME_LOGIN = json_reply(200, '{"status":[{"response":"abcdef0123456789abcdef0123456789",'
    . '"response-type":"Success","return-code":1}]}');

{
    my $srv = counting_server(sub {
        my ($line) = @_;
        return $ME_LOGIN if $line =~ m{/api/login/};
        return json_reply(500, '{}');
    });

    SKIP: {
        skip 'cannot start a local server', 3 unless $srv;

        my $api = $PV->new(
            portal => "127.0.0.1:$srv->{port}", scheme => 'http',
            username => 'u', password => 'p', storeid => 'me5',
            type => 'dellpowervault', timeout => 3, retries => 3,
            retry_delay => 0,
        );

        my $ok = eval {
            $api->volume_expand('pve-me5-100-d0', 8 * 1024**3,
                current_size => 4 * 1024**3);
            1;
        };
        ok(!$ok, 'an ME expand answered with 5xx is reported as a failure');
        eval { $api->_cmd(['show', 'pools']) };

        my $seen = requests_seen($srv);
        my @expand = grep { m{/expand/} } @$seen;
        my @show   = grep { m{/show/} } @$seen;
        is(scalar(@expand), 1,
            'and the expand is sent exactly once: the amount is added, so a'
          . ' second one grows the volume twice');
        ok(scalar(@show) > 1, 'while a show, which changes nothing, is retried');
    }
}

{
    # Two controllers, both of which take the request and never answer.
    my @srv = map { counting_server(sub {
        my ($line) = @_;
        return json_reply(200, '[]') if $line =~ /^GET /;
        return undef;
    }) } 1 .. 2;

    SKIP: {
        skip 'cannot start local servers', 2 unless $srv[0] && $srv[1];

        my $api = powerstore_on(undef,
            portal => "127.0.0.1:$srv[0]{port},127.0.0.1:$srv[1]{port}",
            port => undef, timeout => 1, retries => 3, retry_delay => 0);

        my $ok = eval { $api->volume_create('pve-ps1-100-disk0', 1024 * 1024); 1 };
        my $err = $@;
        ok(!$ok, 'a create that times out is reported as a failure');

        my @posts = grep { /^POST/ } map { @{ requests_seen($_) } } @srv;
        is(scalar(@posts), 1,
            'and is not sent to the other controller: a read timeout means it'
          . ' went, and may have been carried out')
            or diag("POSTs seen: @posts\n$err");
    }
}

{
    # The first controller answers the login and then goes away, so the
    # create meets a refused connection there. A change that could not be
    # sent at all must still fail over to the second.
    my $first = counting_server(sub { [json_reply(200, '[]')] });
    my $dead_port = $first ? $first->{port} : undef;

    my $srv = counting_server(sub {
        my ($line) = @_;
        return json_reply(201, '{"id":"v1"}') if $line =~ /^POST/;
        return json_reply(200, '[]');
    });

    SKIP: {
        skip 'cannot start local servers', 3 unless $srv && $dead_port;

        my $api = powerstore_on(undef,
            portal => "127.0.0.1:$dead_port,127.0.0.1:$srv->{port}",
            port => undef, timeout => 2, retries => 3, retry_delay => 0);

        my $ok = eval { $api->volume_create('pve-ps1-100-disk0', 1024 * 1024); 1 };
        ok($ok, 'a create whose first address refuses the connection goes to'
          . ' the second') or diag($@);

        my @first = @{ requests_seen($first) };
        is(scalar(grep { /^POST/ } @first), 0,
            'the first controller never received it')
            or diag("first saw: @first");
        my @posts = grep { /^POST/ } @{ requests_seen($srv) };
        is(scalar(@posts), 1, 'and the second received it once');
    }
}

done_testing();
