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
use File::Path qw(make_path);
use File::Temp qw(tempdir tempfile);
use Test::More;

require './imapidle';

my $pend = {};
my $inbox = parse_list_line('* LIST (\HasNoChildren) "/" "INBOX"', $pend);
is($inbox->{name}, 'INBOX', 'a quoted LIST name is kept');
ok(!$pend->{need}, 'a one-line LIST leaves no literal pending');

my $gmail = parse_list_line('* LIST (\Noselect \HasChildren) "/" "[Gmail]"', {});
is($gmail->{name}, '[Gmail]', 'a Noselect mailbox is still parsed');
my @kept = folder_names_from_list([
    $inbox,
    $gmail,
    parse_list_line('* LIST (\HasNoChildren) NIL "Foo Bar"', {}),
]);
is_deeply(\@kept, ['INBOX', 'Foo Bar'], 'Noselect is left out and a NIL delimiter is fine');

my $lit = {};
ok(!parse_list_line('* LIST (\HasNoChildren) "/" {6}', $lit), 'a literal name waits for the next line');
is(parse_list_line("Folder", $lit)->{name}, 'Folder', 'the next line is that mailbox');
ok(!$lit->{need}, 'the literal is consumed');

my $box = { account => 'acct', total => 10 };
ok(!imsg_mail_line($box, '* 4 EXPUNGE', 0), 'a removal does not sync');
is($box->{total}, 9, 'the removal lowers the remembered total');
ok(imsg_mail_line($box, '* 10 EXISTS', 0), 'mail back to the old total syncs');
is($box->{total}, 10, 'that arrival is the new total');

my $hyper = { account => 'acct', total => 10 };
ok(imsg_mail_line($hyper, '* 3 EXPUNGE', 1), 'hyperdelete syncs a removal');
is($hyper->{total}, 9, 'hyperdelete still lowers the total');

my $gone = { total => 10 };
ok(!imsg_mail_line($gone, '* VANISHED 8:10', 0), 'VANISHED does not sync');
is($gone->{total}, 7, 'VANISHED lowers the total by the uid span');

is(noop_wait(100, 100), 30, 'a fresh pulse socket waits 30s for NOOP');
is(noop_wait(100, 140), 0.05, 'a late NOOP does not spin');
ok(noop_wait(100, 129.97) >= 0.05, 'the wait stays positive near the deadline');

is(bye_suffix('  * BYE  AccessTokenExpired '), ': * BYE AccessTokenExpired',
    'a BYE is one short suffix');
is(bye_suffix(''), '', 'an empty close has no suffix');
is(bye_suffix(undef), '', 'a missing BYE has no suffix');

open my $rc, '<', 'pkg/imapidle.rc' or die "rc: $!";
my $text = do { local $/; <$rc> };
close $rc;
like($text, qr/^pexp="imapidle: parent"$/m, 'rc matches the parent title');
unlike($text, qr/perl \$\{daemon\}/, 'rc does not match the perl command line');

my $root = tempdir('imapidle-local-XXXX', CLEANUP => 1, TMPDIR => 1);
my $store = "$root/mail";
my $else = "$root/else";
make_path("$store/INBOX/cur", "$store/Kept/cur", "$store/Kept/Sub/cur", "$store/Notes");
make_path("$else/cur");
symlink($else, "$store/Linked") or die "symlink: $!";
my @local = local_mailbox_names({
    path => $store,
    inbox => "$store/INBOX",
    subfolders => 'Verbatim',
});
is_deeply(\@local, ['INBOX', 'Kept', 'Kept/Sub'],
    'a local list keeps maildirs and skips links and non-mail');

my $mbsyncrc = <<"RC";
MaildirStore near
Path $store/
Inbox $store/INBOX/
SubFolders Verbatim

Channel box
Near :near:
Patterns *
RC
make_path("$store/Gone/cur");
apply_folder_list('box', ['INBOX', 'Kept', 'Empty', 'Gone'], {}, 1, 1000);
set_list_next_for_test('box', 1000 + 99999);
set_foreground_for_test(1);
my $listed = capture(sub { resume_folder_lists(2000, $mbsyncrc); });
is(list_next_for_test('box'), 0, 'resume makes the remote list due now');
unlike($listed, qr/missing locally|-Empty|-Gone/,
    'resume does not log a gap before LIST returns');
like($listed, qr/4 local folders, listing remotely/, 'resume counts the local mailboxes');
ok((grep { $_->{box} eq 'Empty' } track_rows_for_test()),
    'a local miss stays tracked until the server list returns');

my $held = capture(sub {
    apply_folder_list('box', ['INBOX', 'Kept'], {}, 0, 2050);
});
unlike($held, qr/-Empty|-Gone|folder \S+ removed/, 'a failed list logs no gap');
ok((grep { $_->{box} eq 'Empty' } track_rows_for_test()),
    'a failed list keeps a mailbox that is gone on disk');
ok((grep { $_->{box} eq 'Gone' } track_rows_for_test()),
    'a failed list keeps a mailbox the server has not confirmed');

my $sides = capture(sub {
    apply_folder_list('box', ['INBOX', 'Kept', 'Empty'], {}, 1, 2100);
});
like($sides, qr/: -Empty local$/m, 'gone only on disk is a local gap');
like($sides, qr/: -Gone remote$/m, 'gone only on the server is a remote gap');
unlike($sides, qr/remote\+local|folder \S+ removed/,
    'a one-sided gap does not drop');
ok((grep { $_->{box} eq 'Empty' } track_rows_for_test()),
    'a mailbox gone only on disk stays tracked');
ok((grep { $_->{box} eq 'Gone' } track_rows_for_test()),
    'a mailbox gone only on the server stays tracked');

rmdir "$store/Gone/cur" or die "rmdir Gone/cur: $!";
rmdir "$store/Gone" or die "rmdir Gone: $!";
capture(sub { resume_folder_lists(2200, $mbsyncrc); });
my $both = capture(sub {
    apply_folder_list('box', ['INBOX', 'Kept'], {}, 1, 2300);
});
like($both, qr/: -Empty remote\+local = drop$/m,
    'gone on both sides is one drop line');
like($both, qr/: -Gone remote\+local = drop$/m,
    'a name removed on both sides since the last compare is dropped');
unlike($both, qr/: -Empty local$|: -Gone remote$/m,
    'a two-sided gap is not also a one-sided line');
ok((!grep { $_->{box} eq 'Empty' || $_->{box} eq 'Gone' } track_rows_for_test()),
    'a mailbox gone on both sides leaves the track set');
ok((grep { $_->{box} eq 'Kept' } track_rows_for_test()),
    'a mailbox present on both sides stays tracked');

# A later list, not a resume, keeps a one-sided gap quiet and
# still drops only when both sides are gone.
capture(sub { apply_folder_list('box', ['INBOX', 'Kept', 'Quiet'], {}, 1, 2400); });
make_path("$store/Quiet/cur");
enable_local_list_for_test(1);
set_list_rc_for_test($mbsyncrc);
my $later = capture(sub {
    apply_folder_list('box', ['INBOX', 'Kept'], {}, 1, 2500);
});
unlike($later, qr/-Quiet/, 'a later list does not repeat a one-sided gap');
ok((grep { $_->{box} eq 'Quiet' } track_rows_for_test()),
    'a later list keeps a mailbox that is still on disk');
rmdir "$store/Quiet/cur" or die "rmdir Quiet/cur: $!";
rmdir "$store/Quiet" or die "rmdir Quiet: $!";
my $later_drop = capture(sub {
    apply_folder_list('box', ['INBOX', 'Kept'], {}, 1, 2600);
});
like($later_drop, qr/: -Quiet remote\+local = drop$/m,
    'a later list drops a mailbox once both sides are gone');
ok((!grep { $_->{box} eq 'Quiet' } track_rows_for_test()),
    'that later drop leaves the track set');
set_foreground_for_test(0);

done_testing;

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
    die $err if $err;
    return $buf;
}
