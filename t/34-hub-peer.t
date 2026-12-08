# Copyright (c) 2026 Todd T. Fries <todd@fries.net>
#
# Permission to use, copy, modify, and distribute this software for any
# purpose with or without fee is hereby granted, provided that the above
# copyright notice and this permission notice appear in all copies.
#
# THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
# WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
# MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
# ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
# WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
# ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
# OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.

use strict;
use warnings;
use Errno qw(ECONNRESET);
use File::Temp qw(tempfile);
use IO::Select;
use POSIX qw(dup _exit);
use Socket qw(AF_UNIX SOCK_STREAM PF_UNSPEC);
use Test::More;

my $built = system('make', '-C', 'ext/imsg');
is($built, 0, 'the imsg wrapper builds') or BAIL_OUT('imsg build failed');

use lib 'lib', 'blib/arch', 'blib';
require './imapidle';
require IMAPIDLE::Split;

set_foreground_for_test(1);
$SIG{PIPE} = 'IGNORE';

my $now = 1_000_000;
my $short = job(backoff => 2, since => $now - 5);
my $short_log = capture(sub {
    IMAPIDLE::Split::_dry_gone($short, undef, undef, $now);
});
is($short->{restart_at}, $now + 2, 'a short session still waits its current 2s');
is($short->{backoff}, 4, 'a short session doubles the next wait');
like($short_log, qr/idle INBOX dropped, retry in 2s/,
    'the short drop is logged once');
ok(!defined $short->{since}, 'the session clock is cleared');

my $again = job(backoff => 4, since => $now - 1);
capture(sub { IMAPIDLE::Split::_dry_gone($again, undef, undef, $now); });
is($again->{restart_at}, $now + 4, 'the next short session uses the grown wait');
is($again->{backoff}, 8, 'that wait doubles again');

my $boundary = job(backoff => 16, since => $now - 29);
capture(sub { IMAPIDLE::Split::_dry_gone($boundary, undef, undef, $now); });
is($boundary->{restart_at}, $now + 16, '29 seconds up keeps the grown wait');

my $held = job(backoff => 16, since => $now - 30);
my $held_log = capture(sub {
    IMAPIDLE::Split::_dry_gone($held, undef, undef, $now);
});
is($held->{restart_at}, $now + 2, '30 seconds up retries in 2s');
is($held->{backoff}, 4, 'that retry arms a 4s wait for a later failure');
like($held_log, qr/retry in 2s/, 'the long session logs the short retry');

my $limit = job(backoff => 2, since => $now - 1, restart_at => $now + 65000);
my $limit_log = capture(sub {
    IMAPIDLE::Split::_dry_gone($limit, undef, undef, $now);
});
is($limit->{restart_at}, $now + 65000,
    'a connection-limit probe is not pulled forward');
like($limit_log, qr/retry in 65000s/, 'the limit wait is what is logged');

my $capped = job(backoff => 30, since => $now - 1);
capture(sub { IMAPIDLE::Split::_dry_gone($capped, undef, undef, $now); });
is($capped->{backoff}, 30, 'the wait stops at 30s');
is($capped->{restart_at}, $now + 30, 'the capped wait is the retry');

my $fresh = job(backoff => 16);
my $came = time();
IMAPIDLE::Split::_dry_worker(
    $fresh,
    { type => IMAPIDLE::IMSG_READY(), data => '{}' },
    {}, undef, undef,
);
ok($fresh->{armed}, 'READY arms the idle worker');
is($fresh->{backoff}, 16, 'READY leaves a grown wait in place');
ok(defined $fresh->{since} && $fresh->{since} >= $came,
    'READY records when the session came up');

my $speaker = job(
    kind    => 'account',
    folder  => '',
    boxes   => ['INBOX', 'Other'],
    backoff => 8,
    ib      => HubDie->new,
);
my $speaker_log = capture(sub {
    my $lived = eval {
        IMAPIDLE::Split::_dry_worker(
            $speaker,
            { type => IMAPIDLE::IMSG_READY(), data => '{}' },
            { a => $speaker }, undef, undef,
        );
        1;
    };
    ok($lived, 'a READY probe into a dead worker does not kill the hub')
        or diag($@);
});
ok(!defined $speaker->{ib}, 'the dead worker socket is dropped');
is(HubDie->last_n, 1, 'one probe was attempted');
ok(!$speaker->{armed}, 'the dead worker is no longer armed');
is($speaker->{backoff}, 16, 'a session that died at once doubles the wait');
like($speaker_log, qr/pulse speaker dropped, retry in 8s/,
    'the dead speaker is logged as a drop');

my $listed = job(channel => 'listch', ib => HubOk->new, list_flight => 0);
capture(sub {
    IMAPIDLE::Split::_ask_lists({ a => $listed }, undef, undef);
});
is($listed->{ib}{n}, 1, 'a due list is sent on the worker');
is($listed->{list_flight}, 1, 'the list stays in flight after the send');
IMAPIDLE::Split::_ask_lists({ a => $listed }, undef, undef);
is($listed->{ib}{n}, 1, 'a list already in flight is not sent again');

my $badlist = job(channel => 'badlist', ib => HubDie->new, list_flight => 0);
my $list_lived = eval {
    capture(sub {
        IMAPIDLE::Split::_ask_lists({ a => $badlist }, undef, undef);
    });
    1;
};
ok($list_lived, 'a LIST into a dead worker does not kill the hub') or diag($@);
ok(!$badlist->{list_flight}, 'a failed list is not left in flight');
ok(!$badlist->{armed}, 'that worker is dropped');

socketpair(my $hub_end, my $worker_end, AF_UNIX, SOCK_STREAM, PF_UNSPEC)
    or die "socketpair: $!";
my $dup = dup(fileno($hub_end));
die "dup: $!" if !defined $dup || $dup < 0;
my $ib = IMAPIDLE::Imsg->open($dup);
close $worker_end;
my $sel = IO::Select->new($hub_end);
my $fd = fileno($hub_end);
my %fd_job = ($fd => 'pipe');
my $pipe = job(ib => $ib, fh => $hub_end, backoff => 2, since => $now);
my $pipe_log = capture(sub {
    my $rc;
    my $lived = eval {
        $rc = IMAPIDLE::Split::_send_worker(
            $pipe, IMAPIDLE::IMSG_PROBE(), '{}', $sel, \%fd_job);
        1;
    };
    ok($lived, 'a real broken pipe does not kill the hub') or diag($@);
    is($rc, 0, 'the broken pipe is a failed send');
});
ok(!defined $pipe->{ib}, 'the broken pipe drops the imsg');
ok(!defined $pipe->{fh}, 'the broken pipe drops the worker fd');
my @left = $sel->handles;
is(@left, 0, 'the select set loses that fd');
ok(!exists $fd_job{$fd}, 'the fd map loses that worker');
like($pipe_log, qr/idle INBOX dropped, retry in 2s/,
    'the broken pipe is the same drop log');

socketpair(my $read_h, my $read_w, AF_UNIX, SOCK_STREAM, PF_UNSPEC)
    or die "socketpair: $!";
my $rfd = fileno($read_h);
my $rsel = IO::Select->new($read_h);
my $reader = job(ib => HubRead->new, fh => $read_h, backoff => 4);
my %rjob = ($rfd => 'read');
my %rjobs = (read => $reader);
my $quit;
eval {
    capture(sub {
        $quit = IMAPIDLE::Split::_dry_read($read_h, $read_h, HubRead->new,
            \%rjobs, \%rjob, $rsel);
    });
    1;
};
is($quit, 0, 'a worker read error does not quit the hub');
ok(!$reader->{armed}, 'the unreadable worker is dropped');
ok(!$@, 'a worker read error is not a hub exception');

my $parent_died = eval {
    IMAPIDLE::Split::_dry_read($read_w, $read_w, HubRead->new, {}, {}, $rsel);
    0;
};
$parent_died = 1 if $@ && $@ =~ /imsgbuf_read/;
ok($parent_died, 'a parent read error still stops the hub');

# The worker process has exited before the hub writes or reads.
# Closing the peer in this process is not that case.
pipe(my $from_hub, my $to_parent) or die "pipe: $!";
my $hubpid = fork();
die "fork hub: $!" unless defined $hubpid;
if ($hubpid == 0) {
    close $from_hub;
    $SIG{PIPE} = 'IGNORE';
    my $ok = eval { writes_after_exit(); 1 };
    if (!$ok) {
        warn $@;
        _exit(1);
    }
    my $n = syswrite($to_parent, "ok\n");
    _exit(1) if !defined $n || $n != 3;
    _exit(0);
}
close $to_parent;
local $SIG{ALRM} = sub {
    kill 'TERM', $hubpid;
    waitpid($hubpid, 0);
    die "hub child hung\n";
};
alarm(15);
my $tok = '';
{
    local $/;
    $tok = <$from_hub> // '';
}
close $from_hub;
waitpid($hubpid, 0);
alarm(0);
my $hub_status = $?;
if ($hub_status || $tok ne "ok\n") {
    diag(sprintf('hub status=%d signal=%d exit=%d token=%s',
        $hub_status, $hub_status & 127, $hub_status >> 8, $tok));
}
is($hub_status & 127, 0, 'an exited worker does not signal the hub');
is($hub_status >> 8, 0, 'the hub process exits 0 after those dead workers');
is($tok, "ok\n", 'the hub finished LIST, PROBE, login, and the read');

set_foreground_for_test(0);
done_testing;

sub job {
    my (%o) = @_;
    return {
        kind       => $o{kind} // 'idle',
        id         => 'id',
        account    => 'acct',
        folder     => exists $o{folder} ? $o{folder} : 'INBOX',
        channel    => $o{channel} // 'ch',
        backoff    => $o{backoff} // 2,
        since      => $o{since},
        restart_at => $o{restart_at} // 0,
        armed      => 1,
        up         => 1,
        boxes      => $o{boxes},
        ib         => $o{ib},
        fh         => $o{fh},
        list_flight => $o{list_flight} // 0,
    };
}

sub capture {
    my ($code) = @_;
    my ($tfh, $path) = tempfile('imapidle-cap-XXXX', UNLINK => 1, TMPDIR => 1);
    close $tfh;
    open my $old, '>&', \*STDERR or die "dup stderr: $!";
    open STDERR, '>', $path or die "redirect stderr: $!";
    my $err;
    eval { $code->(); 1 } or $err = $@;
    open STDERR, '>&', $old or die "restore stderr: $!";
    close $old;
    open my $in, '<', $path or die "read stderr: $!";
    local $/;
    my $buf = <$in> // '';
    close $in;
    unlink $path;
    die $err if $err;
    return $buf;
}

# Fork a worker and wait until that process is gone. The hub end stays
# open so the caller can write and read it.
sub dead_peer {
    my (%o) = @_;
    die "dead_peer needs a channel\n" unless $o{channel};
    socketpair(my $hub, my $wrk, AF_UNIX, SOCK_STREAM, PF_UNSPEC)
        or die "socketpair: $!";
    my $pid = fork();
    die "fork worker: $!" unless defined $pid;
    if ($pid == 0) {
        close $hub;
        _exit(0);
    }
    close $wrk;
    my $reaped = waitpid($pid, 0);
    die "wait worker: $!\n" if $reaped < 0;
    die "worker status $?\n" if $?;
    my $dupfd = dup(fileno($hub));
    die "dup: $!" if !defined $dupfd || $dupfd < 0;
    my $ib = IMAPIDLE::Imsg->open($dupfd);
    my $sel = IO::Select->new($hub);
    my $fd = fileno($hub);
    die "worker fd\n" unless defined $fd;
    my $job = job(
        channel => $o{channel},
        account => $o{account} // 'acct',
        folder  => 'INBOX',
        kind    => 'idle',
        backoff => 2,
        ib      => $ib,
        fh      => $hub,
    );
    $job->{id} = $o{channel};
    return ($job, $sel, $fd);
}

sub peer_dropped {
    my ($job, $sel, $fd_job, $fd, $log, $channel) = @_;
    die "$channel: worker stayed armed\n" if $job->{armed};
    die "$channel: imsg still open\n" if $job->{ib};
    die "$channel: fd still mapped\n" if exists $fd_job->{$fd};
    die "$channel: fd still selected\n" if $sel->handles;
    die "$channel: log was: $log\n"
        unless $log =~ /\Q$channel\E: idle INBOX dropped, retry in 2s/;
    return;
}

sub writes_after_exit {
    my ($job, $sel, $fd) = dead_peer(channel => 'exit-list');
    my %jobs = ($job->{id} => $job);
    my %fd_job = ($fd => $job->{id});
    my $log = capture(sub {
        IMAPIDLE::Split::_ask_lists(\%jobs, $sel, \%fd_job);
    });
    peer_dropped($job, $sel, \%fd_job, $fd, $log, 'exit-list');

    set_track_due_for_test('exit-probe', 'INBOX', 0);
    ($job, $sel, $fd) = dead_peer(channel => 'exit-probe');
    %jobs = ($job->{id} => $job);
    %fd_job = ($fd => $job->{id});
    $log = capture(sub {
        IMAPIDLE::Split::_live_probes(\%jobs, $sel, \%fd_job);
    });
    peer_dropped($job, $sel, \%fd_job, $fd, $log, 'exit-probe');

    # No row for this account, so login sends SHUTDOWN and does not
    # run a password command.
    die "exit-nopass has a secret\n" if defined account_pass('exit-nopass');
    ($job, $sel, $fd) = dead_peer(
        channel => 'exit-login',
        account => 'exit-nopass',
    );
    %fd_job = ($fd => $job->{id});
    $log = capture(sub {
        IMAPIDLE::Split::_dry_login($job, $sel, \%fd_job);
    });
    peer_dropped($job, $sel, \%fd_job, $fd, $log, 'exit-login');

    ($job, $sel, $fd) = dead_peer(channel => 'exit-read');
    %jobs = ($job->{id} => $job);
    %fd_job = ($fd => $job->{id});
    my $quit;
    my $fh = $job->{fh};
    my $ib = $job->{ib};
    $log = capture(sub {
        $quit = IMAPIDLE::Split::_dry_read(
            $fh, $fh, $ib, \%jobs, \%fd_job, $sel);
    });
    die "exit-read: hub quit on the worker\n"
        unless defined $quit && $quit == 0;
    peer_dropped($job, $sel, \%fd_job, $fd, $log, 'exit-read');
    return;
}

{
    package HubDie;
    our $N = 0;
    sub new { $N = 0; return bless { n => 0 }, $_[0]; }
    sub send { $_[0]{n}++; $N++; die "imsgbuf_flush: Broken pipe\n"; }
    sub last_n { return $N; }
}

{
    package HubOk;
    sub new { return bless { n => 0 }, $_[0]; }
    sub send { $_[0]{n}++; return 1; }
}

{
    package HubRead;
    sub new { return bless {}, $_[0]; }
    sub read_more { $! = Errno::ECONNRESET; return -1; }
}
