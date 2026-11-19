# Writes the terminal's size to a file when it starts and each time it changes, as a program in the foreground sees it, on the
# main screen or, given `alternate`, on the alternate one as Claude Code's fullscreen view is. A shell's `trap ... WINCH` around
# `while :; do sleep 0.1; done` is no measure: while sleep runs, it is the terminal's foreground process group and the signal is
# its own, so nearly every resize goes unseen. Started as `perl size-log.pl LOG [alternate]`, ended with ^C.
use strict;
use warnings;
my ($log, $screen) = @ARGV;
my $alternate = defined $screen && $screen eq 'alternate';
$| = 1;
open(my $out, '>>', $log) or die "$log: $!";
$out->autoflush(1);
sub size { my $size = `stty size 2>/dev/null`; chomp $size; return $size }
print "\e[?1049h\e[H\e[2Jsize-log on the alternate screen\r\n" if $alternate;
print $out "start ", size(), "\n";
$SIG{WINCH} = sub { print $out size(), "\n" };
$SIG{INT} = sub { print "\e[?1049l" if $alternate; exit 0 };
sleep 1 while 1;
