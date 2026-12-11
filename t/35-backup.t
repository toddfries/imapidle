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
use File::Basename qw(basename);
use File::Path qw(make_path remove_tree);
use File::Temp qw(tempdir tempfile);
use Test::More;

require './imapidle';

my $root  = tempdir('imapidle-backup-XXXX', CLEANUP => 1, TMPDIR => 1);
my $home  = "$root/home";
my $store = "$home/Mail";
my $bdir  = "$root/backups.mail";
my $state = "$root/state";
my $run   = "$root/run";
my $rc    = "$root/mbsyncrc";
make_path($home, $store, $run);
my $saved_home = $ENV{HOME};
$ENV{HOME} = $home;
END { $ENV{HOME} = $saved_home if defined $saved_home; }

set_runtime_dir_for_test($run);
set_state_dir_for_test($state);
set_backup_look_every_for_test(0);

my @hook_pids;
set_backup_hook_for_test(sub {
    push @hook_pids, 50000 + scalar @hook_pids;
    return $hook_pids[-1];
});

sub write_rc {
    open my $fh, '>', $rc or die $!;
    print $fh <<"RC";
MaildirStore near
Path $store/

Channel demo
Near :near:
Patterns *
RC
    close $fh;
}

sub write_conf {
    my ($track) = @_;
    my ($fh, $path) = tempfile('imapidle-XXXX', SUFFIX => '.conf', TMPDIR => 1);
    print $fh <<"EOF";
[track]
type = global
mbsyncrc = $rc
$track
[acct]
type = account
server = imap.example.com
user = a\@example.com
pass = secret
mbsync_channel = demo
EOF
    close $fh;
    return $path;
}

sub maildir {
    my ($box) = @_;
    my $dir = "$store/$box";
    make_path("$dir/cur", "$dir/new", "$dir/tmp");
    return $dir;
}

sub add_msg {
    my ($dir, $sub, $name, $when) = @_;
    my $path = "$dir/$sub/$name";
    open my $fh, '>', $path or die $!;
    print $fh "x\n";
    close $fh;
    utime($when, $when, $path) if defined $when;
    return $path;
}

sub write_file {
    my ($path, $body, $when) = @_;
    make_path($bdir) unless -d $bdir;
    open my $fh, '>', $path or die $!;
    print $fh $body;
    close $fh;
    utime($when, $when, $path) if defined $when;
    return $path;
}

sub slurp {
    my ($path) = @_;
    open my $fh, '<', $path or return;
    local $/;
    return scalar <$fh>;
}

write_rc();

like(load_config(write_conf("backup = 2\n")),
    qr/\[track\] bad backup/, 'backup other than 0 or 1 is rejected');

is(load_config(write_conf("backup = 1\n")), '', 'backup without a directory loads');
is(backup_dir_for_test(), "$home/.cache/backups.mail",
    'an omitted backup_dir is ~/.cache/backups.mail');

is(load_config(write_conf("backup = 0\nbackup_dir = $bdir\n")), '', 'backup 0 loads');
my $inbox = maildir('INBOX');
my $t0    = time() + 10_000;
my $msg   = add_msg($inbox, 'cur', 'a', $t0);
pump_backup($t0);
ok(!defined backup_flag_for_test('demo', 'INBOX'), 'backup 0 does not flag');
ok(!-e "$bdir/Mail.INBOX.tar.xz.gpg", 'backup 0 writes no archive');

is(load_config(write_conf("backup = 1\nbackup_dir = $bdir\n")), '', 'backup 1 loads');
my $out = "$bdir/Mail.INBOX.tar.xz.gpg";
write_file($out, "OLD\n", $t0 + 10);
write_file("$inbox/.mbsyncstate", "FarUidValidity 1\n", $t0 + 50);
write_file("$inbox/.mbsyncstate.lock", "lock\n", $t0 + 50);
write_file("$inbox/.uidvalidity", "1\n", $t0 + 50);
write_file("$inbox/dovecot-uidlist", "3\n", $t0 + 50);
write_file("$inbox/dovecot.index", "idx\n", $t0 + 50);
utime($t0, $t0, $msg);
pump_backup($t0 + 60);
ok(!defined backup_flag_for_test('demo', 'INBOX'),
    'a newer sync file does not flag');

utime($t0 + 80, $t0 + 80, $msg);
pump_backup($t0 + 80);
is(backup_flag_for_test('demo', 'INBOX'), $t0 + 80,
    'a newer message in cur flags the mailbox');
is(backup_running_for_test(), 0, 'a new flag does not start an archive');
my $mode = (stat "$state/backup-state")[2];
is($mode & 0777, 0600, 'backup state is mode 0600');
backup_reread_for_test();
is(backup_flag_for_test('demo', 'INBOX'), $t0 + 80,
    'the flag time survives a restart');

my $newer = add_msg($inbox, 'new', 'b', $t0 + 90);
pump_backup($t0 + 90);
is(backup_flag_for_test('demo', 'INBOX'), $t0 + 80,
    'a later message does not move the flag');

my $wait = backup_wait_for_test();
my $due  = $t0 + 80 + $wait;
pump_backup($due - 1);
is(backup_running_for_test(), 0, 'the archive does not start before 24h');
is_deeply([backup_queue_for_test()], [], 'the folder is not queued early');

open my $pause, '>', "$run/pause.mail" or die $!;
print $pause "test\n";
close $pause;
pump_backup($due);
is(backup_running_for_test(), 0, 'a pause starts no archive');
is_deeply([backup_queue_for_test()], ['demo:INBOX'],
    'a due folder stays queued during a pause');
unlink "$run/pause.mail";

@hook_pids = ();
pump_backup($due);
is(backup_running_for_test(), 'demo:INBOX', 'the folder is archived at 24h');
my $pid = $hook_pids[-1];
ok($pid, 'the archive hook ran');
my $cmd = backup_cmd_for_test();
like($cmd, qr/tar cXf - 'Mail\/INBOX'/, 'tar archives the home-relative mailbox');
like($cmd, qr/xz -9e/, 'the pipeline uses xz -9e');
like($cmd, qr/gpg -e -r 'todd\@fries\.net' -z 0/,
    'the pipeline encrypts to todd@fries.net');
my ($tmp, $finished) = backup_paths_for_test($pid);
is($finished, $out, 'the finished name is Mail.INBOX.tar.xz.gpg');
is(basename($tmp), '.' . basename($finished),
    'the in-progress name is the finished name with a leading dot');
like(`ls -ldo '$tmp'`, qr/nodump/, 'the in-progress archive is nodump');

ok(finish_backup_for_test($pid, 1), 'the failed archive is reaped');
ok(!-e $tmp, 'a failed archive leaves no dot file');
is(slurp($out), "OLD\n", 'a failed archive leaves the finished file');
is(backup_flag_for_test('demo', 'INBOX'), $t0 + 80,
    'a failed archive keeps the flag and does not start a new 24h');
pump_backup($due);
is(backup_running_for_test(), 0,
    'a failed archive does not start again in the same wake');
backup_wake_for_test();
pump_backup($due);
is(backup_running_for_test(), 'demo:INBOX', 'the next wake retries the archive');
$pid = $hook_pids[-1];
($tmp, $finished) = backup_paths_for_test($pid);
ok(finish_backup_for_test($pid, 0), 'a later archive can finish');
ok(!defined backup_flag_for_test('demo', 'INBOX'),
    'a finished archive clears the flag');
ok(-f $out, 'a finished archive replaces the previous file');
ok(!-e $tmp, 'a finished archive removes the dot file');

utime($t0 + 100, $t0 + 100, $out);
utime($t0 + 200, $t0 + 200, $newer);
pump_backup($t0 + 200);
is(backup_flag_for_test('demo', 'INBOX'), $t0 + 200,
    'the next newer message starts a new flag');
pump_backup($t0 + 200 + $wait - 1);
is(backup_running_for_test(), 0, 'the new flag waits another 24h');
utime($t0 + 300, $t0 + 300, $out);
pump_backup($t0 + 300);
ok(!defined backup_flag_for_test('demo', 'INBOX'),
    'a mailbox no newer than its archive is not flagged');

my $other = maildir('Other');
my $t1    = $t0 + 100_000;
my $omsg  = add_msg($other, 'new', 'c', $t1);
pump_backup($t1);
is(backup_flag_for_test('demo', 'Other'), $t1,
    'a message in new flags the mailbox');
utime($t1 + 5, $t1 + 5, $msg);
pump_backup($t1 + 5);
is(backup_flag_for_test('demo', 'INBOX'), $t1 + 5,
    'INBOX is flagged again from its own first notice');
is(backup_flag_for_test('demo', 'Other'), $t1,
    'the other flag stays at its own first notice');

my $both = $t1 + 5 + $wait;
@hook_pids = ();
pump_backup($both);
is(backup_running_for_test(), 'demo:Other',
    'the earlier flag is archived first');
is_deeply([backup_queue_for_test()], ['demo:INBOX'],
    'the later folder waits on the queue');
my $opid = $hook_pids[-1];
pump_backup($both);
is(backup_running_for_test(), 'demo:Other',
    'a second folder does not start while the first archive runs');

reset_batch_for_test();
queue_folder('demo', 'INBOX', $both, $both);
queue_folder('demo', 'Other', $both, $both);
my @jobs = take_due_batches($both);
is(scalar @jobs, 1, 'the channel still syncs during an archive');
is_deeply($jobs[0]{args}, ['demo:INBOX'],
    'the held mailbox is left out of mbsync');
is_deeply([batch_folders_for_test()], ['demo:Other'],
    'the held mailbox stays queued for mbsync');

note_child_for_test(7, 'mbsync demo:INBOX');
ok(finish_backup_for_test($opid, 0), 'the first of the pair finishes');
ok(!defined backup_flag_for_test('demo', 'Other'),
    'a finished archive clears that flag');
utime($both + 1, $both + 1, "$bdir/Mail.Other.tar.xz.gpg");
pump_backup($both);
is(backup_running_for_test(), 0,
    'an archive waits while that mailbox is inside mbsync');
forget_child_for_test(7);
pump_backup($both);
is(backup_running_for_test(), 'demo:INBOX',
    'the archive starts once that mbsync has exited');
my $ipid = $hook_pids[-1];
ok(finish_backup_for_test($ipid, 0), 'the second archive finishes');
ok(!defined backup_flag_for_test('demo', 'INBOX'), 'INBOX flag is clear');
ok(!defined backup_flag_for_test('demo', 'Other'), 'Other flag is clear');
my $park = $both + 10;
utime($park, $park, $out, "$bdir/Mail.Other.tar.xz.gpg");
pump_backup($park);
ok(!defined backup_flag_for_test('demo', 'INBOX'),
    'INBOX stays clear when the archive is newer');
ok(!defined backup_flag_for_test('demo', 'Other'),
    'Other stays clear when the archive is newer');

my $kept = maildir('Kept');
my $kout = "$bdir/Mail.Kept.tar.xz.gpg";
add_msg($kept, 'cur', 'k', $t1);
write_file($kout, "KEEP\n", $t1 + 50);
pump_backup($t1 + 50);
ok(!defined backup_gone_for_test('demo', 'Kept'),
    'a mailbox that still has mail is not marked gone');

unlink $msg, $newer;
my $empty_at = $t1 + 60;
pump_backup($empty_at);
is(backup_gone_for_test('demo', 'INBOX'), $empty_at,
    'an empty mailbox is noted');
ok(-f $out, 'the empty mailbox keeps its archive');
my $week = backup_gone_wait_for_test();
pump_backup($empty_at + $week - 1);
ok(-f $out, 'the archive stays until seven days');
my $dot = "$bdir/.Mail.INBOX.tar.xz.gpg";
write_file($dot, "DOT\n", $empty_at);
pump_backup($empty_at + $week);
ok(!-f $out, 'the finished archive is removed after seven days');
ok(-f $dot, 'a leading-dot archive is left in place');
ok(!defined backup_gone_for_test('demo', 'INBOX'),
    'the empty stamp is cleared with the archive');

my $away_at = $empty_at + $week + 10;
pump_backup($away_at);
ok(defined backup_flag_for_test('demo', 'Other')
    || -d $other, 'Other is still present before it goes away');
remove_tree($other);
pump_backup($away_at + 1);
is(backup_gone_for_test('demo', 'Other'), $away_at + 1,
    'a removed mailbox is noted');
my $oout = "$bdir/Mail.Other.tar.xz.gpg";
write_file($oout, "OTHER\n", $away_at) unless -f $oout;
pump_backup($away_at + 1 + $week - 1);
ok(-f $oout, 'a removed mailbox keeps its archive for seven days');
pump_backup($away_at + 1 + $week);
ok(!-f $oout, 'a removed mailbox loses the finished archive after seven days');

pump_backup($away_at + 1 + $week);
ok(-f $kout, 'a mailbox that still has mail keeps its archive');
is(slurp($kout), "KEEP\n", 'that archive is not rewritten by the removal');

my $off = write_conf("backup = 0\nbackup_dir = $bdir\n");
is(load_config($off), '', 'backup off loads again');
my $file_before = slurp($off);
my $dotbox = maildir('INBOX.2026-11');
my $now = time();
add_msg($dotbox, 'cur', 'm', $now);
my $dot_out = "$bdir/Mail.INBOX.2026-11.tar.xz.gpg";

is(ctl_reply('backups.onetime=nope:INBOX'), "error bad value\n",
    'an unknown channel is rejected');
is(ctl_reply('backups.onetime=demo:Missing'), "error bad value\n",
    'an unknown folder is rejected');
is(ctl_reply('backups.onetime=demo'), "error bad value\n",
    'a one-shot needs channel:folder');
is(ctl_reply('backups.onetime'), "backups.onetime=\n",
    'a rejected one-shot is not remembered');

my $hooks = @hook_pids;
is(ctl_reply('backups.onetime=demo:INBOX.2026-11'),
    "backups.onetime=demo:INBOX.2026-11\n",
    'one mailbox can be archived while backup is off');
is(@hook_pids, $hooks + 1, 'the one-shot started an archive');
is(backup_running_for_test(), 'demo:INBOX.2026-11',
    'the one-shot does not wait 24 hours');
ok(!defined backup_flag_for_test('demo', 'INBOX.2026-11'),
    'a one-shot does not start the 24h flag');
like(ctl_reply('backup'), qr/^backup=0$/m, 'the one-shot leaves backup off');
is(slurp($off), $file_before, 'the one-shot does not rewrite the file');
my $dotcmd = backup_cmd_for_test();
like($dotcmd, qr/tar cXf - 'Mail\/INBOX\.2026-11'/,
    'the dotted folder is archived under its path');
my $dotpid = $hook_pids[-1];
ok(finish_backup_for_test($dotpid, 1), 'a failed one-shot is reaped');
is_deeply([backup_queue_for_test()], ['demo:INBOX.2026-11'],
    'a failed one-shot stays queued');
pump_backup($now);
is(backup_running_for_test(), 0, 'a failed one-shot waits for the next wake');
backup_wake_for_test();
pump_backup($now);
is(backup_running_for_test(), 'demo:INBOX.2026-11',
    'the next wake retries the one-shot');
$dotpid = $hook_pids[-1];
ok(finish_backup_for_test($dotpid, 0), 'the retried one-shot finishes');
ok(-f $dot_out, 'the one-shot wrote the archive');
ok(!defined backup_flag_for_test('demo', 'INBOX.2026-11'),
    'a finished one-shot leaves no flag');
utime($now + 50, $now + 50, $dot_out);

$hooks = @hook_pids;
is(ctl_reply('backups.onetime=demo:INBOX.2026-11'),
    "backups.onetime=demo:INBOX.2026-11\n",
    'a one-shot archives a mailbox that is already current');
is(@hook_pids, $hooks + 1, 'a current mailbox still starts');
$dotpid = $hook_pids[-1];
ok(finish_backup_for_test($dotpid, 0), 'the current mailbox finishes');
utime($now + 60, $now + 60, $dot_out);

is(ctl_reply('pause=1'), "pause=1\n", 'pause can be set');
is(ctl_reply('backups.onetime=demo:INBOX.2026-11'),
    "backups.onetime=demo:INBOX.2026-11\n",
    'a paused one-shot is accepted');
is(backup_running_for_test(), 0, 'a pause holds the one-shot');
is(ctl_reply('backup.queue.demo.INBOX..2026-11'),
    "backup.queue.demo.INBOX..2026-11=1\n",
    'the waiting mailbox doubles the dot');
is(ctl_reply('pause=0'), "pause=0\n", 'pause can be cleared');
pump_backup($now);
is(backup_running_for_test(), 'demo:INBOX.2026-11',
    'the one-shot starts when the pause clears');
$dotpid = $hook_pids[-1];
ok(finish_backup_for_test($dotpid, 0), 'the paused one-shot finishes');
utime($now + 70, $now + 70, $dot_out);

my $side = maildir('Side');
add_msg($side, 'cur', 's', $now);
pump_backup($now);
ok(!defined backup_flag_for_test('demo', 'Side'),
    'backup off does not flag another mailbox');
is(ctl_reply('backup=2'), "error bad value\n",
    'backup rejects a value other than 0 or 1');
is(ctl_reply('backup=1'), "backup=1\n", 'backup can be turned on');
is(slurp($off), $file_before, 'backup=1 does not rewrite the file');
pump_backup($now);
is(backup_flag_for_test('demo', 'Side'), $now,
    'backup on flags a changed mailbox');
is(backup_running_for_test(), 0,
    'turning backup on does not archive before 24h');
is(ctl_reply('backup.dir=/tmp/nope'), "error read-only\n",
    'the archive directory cannot be written');
is(reload_config_now($off), '', 'a reload reads the file');
like(ctl_reply('backup'), qr/^backup=0$/m, 'a reload puts the file value back');
my $side2 = maildir('SideTwo');
add_msg($side2, 'cur', 's', $now);
pump_backup($now + 1);
ok(!defined backup_flag_for_test('demo', 'SideTwo'),
    'backup off again does not flag');

done_testing;
