# future-todo

These options are not in the program. Each leaf says what that option would do.

## One process per account

Next. Today each watched folder is its own process, titled `imapidle: idle ACCOUNT FOLDER`. This runs every watched folder of one account in one process. Each folder still has its own IMAP connection and its own IDLE. One connection cannot IDLE more than one mailbox, and the Dovecot server does not offer NOTIFY, so this is not one IDLE for the whole account. A dropped folder reconnects inside that process. The process stays up. A pulse account is already one process. The connection limit still counts IMAP sessions, not processes.

## Pidfile

The boot script finds the process by matching the perl command line. It does not read a pid file. This option writes the daemon pid after the handoff and removes that file on shutdown, so another program can signal that process from the number in the file.

## Logging

### Log level

Choose how much a background process writes, without staying in the foreground. Today -d keeps the process in the foreground and copies every line to stderr, and -v adds the IDLE keepalive and the re-arm line. A level would select quiet, normal, or the keepalive noise while the process still daemonizes.
