#!/usr/bin/perl
# Enforces the docs/ARCHITECTURE.md rules that SwiftLint cannot express.
#
#   check-boundaries.pl [ROOT]
#
# Source rules cover ROOT/Sources and ROOT/Apps. The manifest rule needs `swift package
# dump-package`, reads ROOT/Package.swift, and is skipped when ROOT has no manifest (self-test).
# Exit status is non-zero on any violation. Tests and Spikes are exempt, as the document allows.
use strict;
use warnings;
use File::Find;
use JSON::PP;

my $root = $ARGV[0] // '.';
my @errors;

sub fail { push @errors, $_[0] }

# Blanks comments and string contents, keeping line structure, so rules see only code.
sub strip_code {
    my ($text) = @_;
    my $out = '';
    my $i = 0;
    my $n = length $text;
    my ($comment, $string, $multi) = (0, 0, 0);
    while ($i < $n) {
        my $c = substr($text, $i, 1);
        my $two = substr($text, $i, 2);
        my $three = substr($text, $i, 3);
        if ($comment) {
            if ($two eq '/*') { $comment++; $out .= '  '; $i += 2; next }
            if ($two eq '*/') { $comment--; $out .= '  '; $i += 2; next }
            $out .= $c eq "\n" ? "\n" : ' ';
            $i++;
            next;
        }
        if ($multi) {
            if ($three eq '"""') { $multi = 0; $out .= '"""'; $i += 3; next }
            $out .= $c eq "\n" ? "\n" : ' ';
            $i++;
            next;
        }
        if ($string) {
            if ($c eq '\\') { $out .= '  '; $i += 2; next }
            if ($c eq '"' || $c eq "\n") { $string = 0; $out .= $c; $i++; next }
            $out .= ' ';
            $i++;
            next;
        }
        if ($two eq '//') {
            while ($i < $n && substr($text, $i, 1) ne "\n") { $out .= ' '; $i++ }
            next;
        }
        if ($two eq '/*') { $comment = 1; $out .= '  '; $i += 2; next }
        if ($three eq '"""') { $multi = 1; $out .= '"""'; $i += 3; next }
        if ($c eq '"') { $string = 1; $out .= $c; $i++; next }
        $out .= $c;
        $i++;
    }
    return $out;
}

# Depth of if/for/while/switch/do/repeat blocks. A guard's else body exits, so it does not count.
sub check_statement_nesting {
    my ($rel, $code) = @_;
    my @stack;
    my $depth = 0;
    my $segment = '';
    my $line = 1;
    my $limit = 3;
    for my $c (split //, $code) {
        $line++ if $c eq "\n";
        if ($c eq '{') {
            my $statement = 0;
            if ($segment =~ /\b(guard)\b/) { $statement = 0 }
            elsif ($segment =~ /\b(if|for|while|switch|do|repeat|else|catch)\b/) { $statement = 1 }
            push @stack, $statement;
            $depth += $statement;
            fail("$rel:$line: statement nesting $depth exceeds $limit") if $statement && $depth > $limit;
            $segment = '';
        } elsif ($c eq '}') {
            my $statement = pop(@stack) // 0;
            $depth -= $statement;
            $segment = '';
        } elsif ($c eq ';') {
            $segment = '';
        } elsif ($c eq "\n") {
            # A statement header may continue on the next line after `,`, `&&`, `||` or `(`.
            $segment = '' unless $segment =~ /(,|&&|\|\||\(|\b(if|for|while|switch|guard)\b.*)\s*$/;
        } else {
            $segment .= $c;
        }
    }
}

# The plaintext secrets store exists only in Debug builds, so Release cannot fall back to it. Every
# mention must sit in the DEBUG branch of an `#if DEBUG`, in the only two targets allowed to know it.
sub check_development_store {
    my ($rel, $code) = @_;
    my @branches;
    my $line = 0;
    my $target = target_of($rel);
    for my $text (split /\n/, $code) {
        $line++;
        if ($text =~ /^\s*#\s*if\b(.*)/) {
            push @branches, ($1 =~ /^\s*DEBUG\s*$/ ? 1 : 0);
        } elsif ($text =~ /^\s*#\s*else\b/) {
            $branches[-1] = 0 if @branches;
        } elsif ($text =~ /^\s*#\s*endif\b/) {
            pop @branches;
        }
        next unless $text =~ /\bDevelopmentFileSecretStore\b/;
        fail("$rel:$line: DevelopmentFileSecretStore only allowed in Vault and AppComposition")
            unless $target =~ /^(Vault|AppComposition)$/;
        fail("$rel:$line: DevelopmentFileSecretStore outside #if DEBUG") unless grep { $_ } @branches;
    }
}

sub target_of {
    my ($rel) = @_;
    return $rel =~ m{^Sources/([^/]+)/} ? $1 : $rel =~ m{^Apps/} ? 'Apps' : '';
}

my %ghostty_importers;

sub check_file {
    my ($path, $rel) = @_;
    open my $fh, '<:encoding(UTF-8)', $path or do { fail("$rel: cannot read"); return };
    local $/;
    my $raw = <$fh>;
    close $fh;
    my $code = strip_code($raw);
    my $target = target_of($rel);
    my @raw_lines = split /\n/, $raw;
    my @lines = split /\n/, $code;

    for my $i (0 .. $#lines) {
        my $line = $lines[$i];
        my $at = "$rel:" . ($i + 1);

        if ($line =~ /^\s*(?:\@\w+\s+)*import\s+(?:\w+\s+)?(CLibSSH2|COpenSSL)\b/) {
            fail("$at: import $1 only allowed in SSHKit and Vault") unless $target =~ /^(SSHKit|Vault)$/;
        }
        if ($line =~ /^\s*(?:\@\w+\s+)*import\s+(?:\w+\s+)?(GhosttyTerminal|GhosttyKit)\b/) {
            fail("$at: import $1 only allowed in FeatureTerminal") unless $target eq 'FeatureTerminal';
            $ghostty_importers{$rel} = 1;
        }
        if ($line =~ /^\s*#\s*(?:if|elseif)\b.*\bos\s*\(/) {
            fail("$at: #if os only allowed in DesignSystem, Vault and Apps") unless $target =~ /^(DesignSystem|Vault|Apps)$/;
        }
        if ($line =~ /\@unchecked\s+Sendable/) {
            fail("$at: \@unchecked Sendable only allowed in SSHKit and LocalHostLink")
                unless $target =~ /^(SSHKit|LocalHostLink)$/;
            my $prev = $i > 0 ? $raw_lines[$i - 1] : '';
            my $same = $raw_lines[$i] // '';
            fail("$at: \@unchecked Sendable needs a comment explaining why")
                unless $prev =~ m{//} || $same =~ m{//};
        }
        # The runtime's links refuse unknown host keys. Anything outside the transport goes through
        # SSHHostLink.forMachineRuntime, so it cannot inherit the options' trust-on-first-use default.
        if ($line =~ /\bSSHHostLink\s*\(/ && $target ne 'SSHHostLink') {
            fail("$at: build links with SSHHostLink.forMachineRuntime, it requires known host keys");
        }
        # A Local link's default is a person's real herdr. It is made in one place, which refuses automated runs: see LocalRunGuard.
        if ($line =~ /\bLocalHostLink\s*\(/ && $target ne 'LocalHostLink' && $rel !~ m{Sources/AppComposition/LocalMachine\.swift$}) {
            fail("$at: LocalHostLink is only made in LocalMachine.swift, which keeps automated runs off the real server");
        }
        # Starting the app makes nothing outside its own data, and ~/Documents is protected: a person could get a prompt at launch.
        if ($line =~ /\.documentDirectory\b/ && $rel !~ m{Sources/AppComposition/LaunchSettings\.swift$}) {
            fail("$at: the documents directory is only worked out in LaunchSettings.swift");
        }
        if ($line =~ /\bcreateDirectory\b/ && $rel =~ m{Sources/AppComposition/LaunchSettings\.swift$}) {
            fail("$at: LaunchSettings makes nothing: a directory is made when something goes in it");
        }
        # A raw line is parsed by whatever login shell the account has. The product builds words and one-line `sh -c` scripts.
        if ($line =~ /RemoteCommand\s*\(\s*loginShellLine\s*:/) {
            fail("$at: RemoteCommand(loginShellLine:) is for tests; build commands with arguments: or script(_:)");
        }
        if ($line =~ /\btrustOnFirstUse\b/ && $target ne 'SSHHostLink') {
            fail("$at: trustOnFirstUse is not allowed outside SSHHostLink");
        }
        # The system's notifications are a Mac's alone, and posted from one file. Asking for their permission raises a system
        # prompt, so nothing else may: see "Agent notifications (Mac)" in docs/ARCHITECTURE.md.
        if (($line =~ /\.requestAuthorization\s*\(/ || $line =~ /\bimport\s+UserNotifications\b/)
            && $rel !~ m{^Apps/NyaMac/MacNotifications\.swift$}) {
            fail("$at: notifications: requestAuthorization and UserNotifications only in Apps/NyaMac/MacNotifications.swift");
        }
        if ($line =~ /\btry!/) { fail("$at: try! is not allowed") }
        if ($line =~ /\bas!/) { fail("$at: as! is not allowed") }
        if ($line =~ /\b(fatalError|preconditionFailure)\s*\(/) { fail("$at: $1 is not allowed") }
        if ($line =~ /\bstatic\s+(?:let|var)\s+(shared|sharedInstance|default|instance|current)\b/) {
            fail("$at: singleton '$1' is not allowed, inject from AppComposition");
        }
        if ($line =~ /\bstatic\s+var\s+\w+\s*(?::[^={]*)?=/ || $line =~ /\bstatic\s+var\s+\w+\s*:\s*[^={]+$/) {
            fail("$at: static var is global mutable state");
        }
        if ($line =~ /\bnonisolated\s*\(\s*unsafe\s*\)/) {
            fail("$at: nonisolated(unsafe) is global mutable state");
        }
    }

    check_development_store($rel, $code);

    # Top-level `var` is global mutable state. Apps' @main types hold no such thing either.
    my $depth = 0;
    my $n = 0;
    for my $line (@lines) {
        $n++;
        if ($depth == 0 && $line =~ /^\s*(?:(?:public|internal|private|fileprivate|package)\s+)?var\s+\w+/) {
            fail("$rel:$n: top-level var is global mutable state");
        }
        my $open = () = $line =~ /\{/g;
        my $close = () = $line =~ /\}/g;
        $depth += $open - $close;
    }

    check_statement_nesting($rel, $code);
}

for my $dir ('Sources', 'Apps') {
    next unless -d "$root/$dir";
    find({
        no_chdir => 1,
        wanted => sub {
            return unless -f $_ && /\.swift$/;
            (my $rel = $_) =~ s{^\Q$root\E/?}{};
            check_file($_, $rel);
        },
    }, "$root/$dir");
}

if (-d "$root/Sources/FeatureTerminal") {
    my $count = keys %ghostty_importers;
    fail("GhosttyTerminal must be imported by exactly one file in FeatureTerminal, found $count: "
        . join(', ', sort keys %ghostty_importers)) if $count != 1;
}

# Layering: each target's dependencies must be on this table. Same-layer edges are the ones
# docs/ARCHITECTURE.md draws (SSHHostLink -> SSHKit) or names (Fleet aggregates MachineRuntime, CloudSync follows HostCatalog).
my %allowed = (
    Domain => [], Vault => ['COpenSSL', 'CLibSSH2'], DesignSystem => [],
    HostLink => [], SSHKit => ['CLibSSH2', 'COpenSSL'],
    SSHHostLink => ['HostLink', 'SSHKit', 'Domain', 'Vault'], LocalHostLink => ['HostLink', 'Domain'],
    TerminalBackend => ['Domain', 'HostLink'],
    HerdrClient => ['Domain', 'HostLink', 'TerminalBackend'],
    MachineRuntime => ['Domain', 'HostLink', 'TerminalBackend', 'Vault'],
    Fleet => ['Domain', 'HostLink', 'MachineRuntime', 'TerminalBackend'],
    Transfers => ['Domain', 'HostLink'], Navigation => ['Domain'], HostCatalog => ['Domain'],
    CloudSync => ['Domain', 'Vault', 'HostCatalog'],
);
my @runtime = qw(MachineRuntime Fleet Transfers Navigation HostCatalog CloudSync);
# Features see backends only through TerminalBackend: which one runs is the composition's choice. See docs/BACKENDS.md.
my @base = qw(Domain Vault DesignSystem HostLink TerminalBackend);
$allowed{$_} = [@base, @runtime] for qw(FeatureHosts FeatureKeys FeatureWorkspace FeatureTerminal FeatureFiles FeatureNotifications);
push @{ $allowed{FeatureTerminal} }, 'GhosttyTerminal';

if (-f "$root/Package.swift") {
    my $json = qx(cd "$root" && swift package dump-package 2>/dev/null);
    fail('swift package dump-package failed') if $? != 0;
    my $manifest = $? == 0 ? decode_json($json) : { targets => [] };
    my %seen;
    # dump-package reports swiftLanguageModes under its old name.
    my $modes = join ',', @{ $manifest->{swiftLanguageVersions} // [] };
    fail("Package.swift: swiftLanguageModes must be exactly [6], found [$modes]") unless $modes =~ /^6(\.0)?$/;
    for my $target (@{ $manifest->{targets} }) {
        my $name = $target->{name};
        $seen{$name} = 1;
        for my $setting (@{ $target->{settings} // [] }) {
            my $text = encode_json($setting);
            fail("$name: must not override the language mode") if $text =~ /swiftLanguageMode/;
        }
        next if $target->{type} eq 'test' || $target->{type} eq 'binary';
        next if $name eq 'AppComposition';
        my $rules = $allowed{$name};
        unless ($rules) { fail("$name: target has no row in the layering table"); next }
        my %ok = map { $_ => 1 } @$rules;
        for my $dep (@{ $target->{dependencies} }) {
            my $dep_name = $dep->{byName}[0] // $dep->{target}[0] // $dep->{product}[0] // '?';
            fail("$name: dependency on $dep_name crosses a layer") unless $ok{$dep_name};
        }
    }
    for my $name (keys %allowed, 'AppComposition') {
        fail("Package.swift: target $name from the architecture is missing") unless $seen{$name};
    }
    for my $target (@{ $manifest->{targets} }) {
        next unless $target->{name} eq 'AppComposition';
        for my $dep (@{ $target->{dependencies} }) {
            my $dep_name = $dep->{byName}[0] // $dep->{target}[0] // '?';
            next unless $dep_name eq 'LocalHostLink';
            my $platforms = encode_json($dep);
            fail('AppComposition: LocalHostLink edge must be conditional on macOS') unless $platforms =~ /macos/ && $platforms !~ /ios/;
        }
    }
    # The app targets are compiled by Xcode, so the same language settings must hold there.
    open my $yml, '<', "$root/project.yml" or fail('project.yml missing');
    if ($yml) {
        local $/;
        my $text = <$yml>;
        fail('project.yml: SWIFT_VERSION must be 6') unless $text =~ /SWIFT_VERSION:\s*"?6/;
        fail('project.yml: SWIFT_STRICT_CONCURRENCY must be complete') unless $text =~ /SWIFT_STRICT_CONCURRENCY:\s*complete/;
    }
}

if (@errors) {
    print STDERR "boundary violation: $_\n" for sort @errors;
    printf STDERR "%d boundary violation(s)\n", scalar @errors;
    exit 1;
}
print "boundaries ok\n";
