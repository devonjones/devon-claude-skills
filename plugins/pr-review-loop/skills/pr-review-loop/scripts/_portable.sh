#!/usr/bin/env bash
# Stand-ins for the GNU/Linux tools stock macOS lacks. Each one uses the
# real tool when it is installed, so Linux behaviour is unchanged.

# lock_fd FD: take an exclusive lock on an already-open descriptor, held
# until every copy of it is closed (normally when the caller exits).
# Without flock(1), Perl's flock() locks the same inherited open file
# description, so the lock outlives the perl process.
lock_fd() {
    if command -v flock >/dev/null 2>&1; then
        flock "$1"
    else
        perl -MFcntl=:flock -e \
            'open(my $fh, ">&=", $ARGV[0]) or die "lock_fd: fd $ARGV[0]: $!\n";
             flock($fh, LOCK_EX) or die "lock_fd: $!\n"' "$1"
    fi
}

# file_mtime FILE: modification time in epoch seconds (GNU stat, else BSD).
file_mtime() {
    stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"
}

# run_timeout KILL_AFTER SECS CMD...: GNU `timeout -k KILL_AFTER SECS CMD...`.
# Without timeout(1), Perl sends TERM at SECS, KILL KILL_AFTER seconds later,
# and exits 124 if it had to stop the command.
run_timeout() {
    if command -v timeout >/dev/null 2>&1; then
        timeout -k "$@"
        return
    fi
    perl -MPOSIX -e '
        my ($k, $t, @cmd) = @ARGV;
        my $pid = fork() // die "run_timeout: fork: $!\n";
        if (!$pid) {
            exec { $cmd[0] } @cmd;
            my $missing = $!{ENOENT};
            warn "run_timeout: $cmd[0]: $!\n";
            POSIX::_exit($missing ? 127 : 126);   # as GNU timeout
        }
        my $stopped = 0;
        $SIG{ALRM} = sub {
            if ($stopped) { kill "KILL", $pid; return }
            $stopped = 1; kill "TERM", $pid; alarm $k;
        };
        alarm $t;
        1 while waitpid($pid, 0) == -1 && $!{EINTR};
        alarm 0;
        exit 124 if $stopped;
        exit(($? & 127) ? 128 + ($? & 127) : $? >> 8);
    ' "$@"
}
