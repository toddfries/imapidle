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
use ExtUtils::MakeMaker 7.12;

WriteMakefile(
    NAME             => 'IMAPIDLE',
    VERSION          => '0.4',
    ABSTRACT         => 'IMAP IDLE daemon that runs mbsync',
    AUTHOR           => 'Todd T. Fries <todd@fries.net>',
    # ISC text is in the sources. This EU::MM does not know the SPDX name.
    LICENSE          => 'open_source',
    MIN_PERL_VERSION => '5.010',
    INSTALLDIRS      => 'site',
    EXE_FILES        => [qw(imapidle imapidlectl)],
    PMLIBDIRS        => ['lib'],
    # .xs sits beside its .pm so the .so lands in auto/IMAPIDLE/.
    XSMULTI          => 1,
    # imsg is linked from libutil. asr does not need it.
    LIBS             => ['-lutil'],
    PREREQ_PM        => {
        'Config::Tiny'     => 0,
        'DBD::SQLite'      => 0,
        'DBI'              => 0,
        'IO::Socket::SSL'  => 0,
        'Mail::IMAPClient' => 0,
    },
    TEST_REQUIRES    => {
        'Test::More' => 0,
    },
    # OpenBSD mdoc, not POD. Installed from the postamble.
    MAN1PODS         => {},
    MAN3PODS         => {},
    clean            => { FILES => 'MYMETA.json MYMETA.yml' },
);

package MY;

sub libscan {
    my ($self, $path) = @_;
    return '' if $path =~ /\.(?:c|o|bs|so)$/;
    return $self->SUPER::libscan($path);
}

sub postamble {
    return <<'MAKE_FRAG';
# Install the mdoc pages. pod2man would rewrite them.
install :: install_man

install_man ::
	$(NOECHO) $(MKPATH) $(DESTDIR)$(INSTALLSITEMAN1DIR)
	$(NOECHO) $(MKPATH) $(DESTDIR)$(INSTALLSITEMAN1DIR:S/man1/man5/)
	$(CP) man/imapidle.1 $(DESTDIR)$(INSTALLSITEMAN1DIR)/imapidle.1
	$(CP) man/imapidlectl.1 $(DESTDIR)$(INSTALLSITEMAN1DIR)/imapidlectl.1
	$(CP) man/imapidle.conf.5 $(DESTDIR)$(INSTALLSITEMAN1DIR:S/man1/man5/)/imapidle.conf.5
	$(CHMOD) $(PERM_RW) $(DESTDIR)$(INSTALLSITEMAN1DIR)/imapidle.1
	$(CHMOD) $(PERM_RW) $(DESTDIR)$(INSTALLSITEMAN1DIR)/imapidlectl.1
	$(CHMOD) $(PERM_RW) $(DESTDIR)$(INSTALLSITEMAN1DIR:S/man1/man5/)/imapidle.conf.5
MAKE_FRAG
}
