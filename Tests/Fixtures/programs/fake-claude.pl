# Stands in for Claude Code's fullscreen view in tests: tracks the mouse (SGR), draws its own selection in reverse video, and
# scrolls its lines on the wheel. Started as `exec -a claude perl fake-claude.pl`, so that herdr names the agent claude. Perl,
# since macOS's python re-executes itself and loses the name.
use strict;
use warnings;
$| = 1;
system("stty raw -echo");
my @lines = map { sprintf("line %03d ", $_) . ("abcdefghij" x 4) } 0 .. 299;
my ($top, $anchor, $end) = (0, undef, undef);

sub rows { my $size = `stty size`; my ($r) = split ' ', $size; return $r || 24 }

sub draw {
    my $out = "\e[H";
    my ($low, $high) = defined $anchor ? sort { $a <=> $b } ($anchor, $end) : (undef, undef);
    for my $r (0 .. rows() - 1) {
        my $i = $top + $r;
        my $mark = defined $low && $i >= $low && $i <= $high;
        $out .= "\e[" . ($r + 1) . ";1H\e[2K" . ($mark ? "\e[7m" : "") . $lines[$i % @lines] . "\e[0m";
    }
    print $out;
}

print "\e[?1049h\e[?1000h\e[?1002h\e[?1006h";
draw();
my $pending = "";
while (sysread(STDIN, my $chunk, 4096)) {
    last if $chunk =~ /\x03/;
    $pending .= $chunk;
    while ($pending =~ s/\e\[<(\d+);(\d+);(\d+)([Mm])//) {
        my ($button, $row, $kind) = ($1, $3 - 1, $4);
        if ($button == 64) { $top = $top > 3 ? $top - 3 : 0 }
        elsif ($button == 65) { $top += 3 }
        elsif ($button == 0 && $kind eq "M") { $anchor = $end = $top + $row }
        elsif ($button == 32) { $end = $top + $row }
        draw();
    }
    $pending = "" if length($pending) > 64;
}
print "\e[?1006l\e[?1002l\e[?1000l\e[?1049l";
system("stty sane");
