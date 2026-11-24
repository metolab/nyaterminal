#!/usr/bin/env bash
# Proves that check-boundaries.pl and the SwiftLint limits catch each violation they claim to.
# Every case plants one bad file in a scratch tree and must fail for the expected reason.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'status=$?; rm -rf "$TMP"; exit "$status"' EXIT
failures=0

expect() { # name, relative path, swift source, expected message
    local name="$1" rel="$2" source="$3" want="$4" case_dir out
    case_dir="$TMP/$name"
    mkdir -p "$case_dir/$(dirname "$rel")" "$case_dir/Sources/FeatureTerminal"
    # A valid single Ghostty importer, so only the planted file can trigger the case.
    printf 'import GhosttyTerminal\n' >"$case_dir/Sources/FeatureTerminal/Host.swift"
    printf '%s\n' "$source" >>"$case_dir/$rel"
    if out="$(perl "$ROOT/scripts/check-boundaries.pl" "$case_dir" 2>&1)"; then
        printf 'FAIL %s: not detected\n' "$name"; failures=$((failures + 1))
    elif grep -q -- "$want" <<<"$out"; then
        printf 'ok   %s\n' "$name"
    else
        printf 'FAIL %s: wrong reason: %s\n' "$name" "$out"; failures=$((failures + 1))
    fi
}

allow() { # name, relative path, swift source
    local name="$1" rel="$2" source="$3" case_dir out
    case_dir="$TMP/$name"
    mkdir -p "$case_dir/$(dirname "$rel")" "$case_dir/Sources/FeatureTerminal"
    printf 'import GhosttyTerminal\n' >"$case_dir/Sources/FeatureTerminal/Host.swift"
    printf '%s\n' "$source" >>"$case_dir/$rel"
    if out="$(perl "$ROOT/scripts/check-boundaries.pl" "$case_dir" 2>&1)"; then
        printf 'ok   %s\n' "$name"
    else
        printf 'FAIL %s: false positive: %s\n' "$name" "$out"; failures=$((failures + 1))
    fi
}

expect prompt-anywhere    Sources/Fleet/A.swift            'func f() { center.requestAuthorization(options: []) }' 'only in Apps/NyaMac/MacNotifications.swift'
expect notifications      Sources/AppComposition/A.swift   'import UserNotifications'              'only in Apps/NyaMac/MacNotifications.swift'
expect notifications-mac  Apps/NyaMac/A.swift              'import UserNotifications'              'only in Apps/NyaMac/MacNotifications.swift'
expect libssh2-outside   Sources/Fleet/A.swift            'import CLibSSH2'                       'only allowed in SSHKit'
expect openssl-outside   Sources/HerdrClient/A.swift      'import COpenSSL'                       'only allowed in SSHKit'
expect ghostty-outside   Sources/Domain/A.swift           'import GhosttyTerminal'                'only allowed in FeatureTerminal'
expect ghostty-twice     Sources/FeatureTerminal/B.swift  'import GhosttyTerminal'                'exactly one file'
expect if-os             Sources/Fleet/A.swift            $'#if os(iOS)\n#endif'                  '#if os only allowed'
expect unchecked-where   Sources/Fleet/A.swift            $'// why\nfinal class A: @unchecked Sendable {}' 'only allowed in SSHKit and LocalHostLink'
expect unchecked-why     Sources/SSHKit/A.swift           'final class A: @unchecked Sendable {}' 'needs a comment'
expect try-bang          Sources/Fleet/A.swift            'func f() { try! g() }'                 'try! is not allowed'
expect as-bang           Sources/Fleet/A.swift            'func f(a: Any) -> Int { a as! Int }'   'as! is not allowed'
expect fatal-error       Sources/Fleet/A.swift            'func f() { fatalError("x") }'          'fatalError is not allowed'
expect singleton         Sources/Fleet/A.swift            'final class A { static let shared = A() }' 'singleton'
expect static-var        Sources/Fleet/A.swift            'enum A { static var count = 0 }'       'static var'
expect top-level-var     Sources/Fleet/A.swift            'var counter = 0'                       'top-level var'
expect nested-4          Sources/Fleet/A.swift            $'func f() {\nif a {\nfor b in c {\nwhile d {\nif e {\n}\n}\n}\n}\n}' 'statement nesting 4'

expect link-direct       Sources/AppComposition/A.swift   'let a = SSHHostLink(host: h, keys: k)' 'forMachineRuntime'
expect tofu-outside      Sources/MachineRuntime/A.swift   'let a = HostKeyPolicy.trustOnFirstUse'  'trustOnFirstUse is not allowed'
expect raw-command       Sources/MachineRuntime/A.swift   'let a = RemoteCommand(loginShellLine: "ls")'  'is for tests'

expect local-link-direct Sources/AppComposition/A.swift   'let a = LocalHostLink(options: o)' 'only made in LocalMachine'
expect documents-elsewhere Sources/FeatureFiles/A.swift   'let a = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)' 'only worked out in LaunchSettings'
expect launch-makes-dir  Sources/AppComposition/LaunchSettings.swift 'try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)' 'LaunchSettings makes nothing'
allow  local-link-home   Sources/AppComposition/LocalMachine.swift 'let a = LocalHostLink(options: o)'
allow link-factory       Sources/AppComposition/A.swift   'let a = SSHHostLink.forMachineRuntime(host: h)'
allow link-inside        Sources/SSHHostLink/A.swift      'let a = SSHHostLink(host: h)'
allow unchecked-ok       Sources/SSHKit/A.swift           $'// libssh2 access is confined to one executor.\nfinal class A: @unchecked Sendable {}'
allow if-os-ok           Sources/DesignSystem/A.swift     $'#if os(iOS)\n#endif'
allow notifications-ok    Apps/NyaMac/MacNotifications.swift $'import UserNotifications\nfunc f() { center.requestAuthorization(options: []) }'
allow text-in-string     Sources/Fleet/A.swift            'let a = "try! fatalError(x) import CLibSSH2 #if os(iOS)"'
allow text-in-comment    Sources/Fleet/A.swift            '// as! try! import COpenSSL'
allow guard-else-free    Sources/Fleet/A.swift            $'func f() {\nif a {\nfor b in c {\nwhile d {\nguard e else { return }\n}\n}\n}\n}'
allow closure-free       Sources/Fleet/A.swift            $'func f() {\nif a {\nfor b in c {\nwhile d {\nx.map { $0 }\n}\n}\n}\n}'
allow nested-3           Sources/Fleet/A.swift            $'func f() {\nif a {\nfor b in c {\nwhile d {\n}\n}\n}\n}'

# Manifest rules, through a throwaway manifest.
manifest_case() { # name, expected message, swift language modes, Domain dependency
    local name="$1" want="$2" modes="$3" dep="$4" dir out
    dir="$TMP/manifest-$name"
    mkdir -p "$dir/Sources/FeatureTerminal"
    printf 'import GhosttyTerminal\n' >"$dir/Sources/FeatureTerminal/Host.swift"
    printf 'SWIFT_VERSION: "6.0"\nSWIFT_STRICT_CONCURRENCY: complete\n' >"$dir/project.yml"
    cat >"$dir/Package.swift" <<EOF
// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "T", targets: [
    .target(name: "Fleet", path: "Sources/FeatureTerminal"),
    .target(name: "Domain", dependencies: [$dep], path: "Sources/FeatureTerminal"),
], swiftLanguageModes: [$modes])
EOF
    if out="$(perl "$ROOT/scripts/check-boundaries.pl" "$dir" 2>&1)"; then
        printf 'FAIL manifest %s: not detected\n' "$name"; failures=$((failures + 1))
    elif grep -q -- "$want" <<<"$out"; then
        printf 'ok   manifest %s\n' "$name"
    else
        printf 'FAIL manifest %s: wrong reason: %s\n' "$name" "$out"; failures=$((failures + 1))
    fi
}
manifest_case upward-edge 'dependency on Fleet crosses a layer' '.v6' '"Fleet"'
manifest_case language-mode 'must be exactly \[6\]' '.v5' ''
manifest_case missing-target 'target Navigation from the architecture is missing' '.v6' ''

expect dev-store-release Sources/AppComposition/A.swift 'let store = DevelopmentFileSecretStore(directory: url)' 'outside #if DEBUG'
expect dev-store-else    Sources/Vault/A.swift            "$(printf '#if DEBUG\nlet a = 1\n#else\nlet store = DevelopmentFileSecretStore()\n#endif')" 'outside #if DEBUG'
expect dev-store-feature Sources/FeatureHosts/A.swift     "$(printf '#if DEBUG\nlet store = DevelopmentFileSecretStore()\n#endif')" 'only allowed in Vault'
allow  dev-store-debug   Sources/AppComposition/A.swift   "$(printf '#if DEBUG\nlet store = DevelopmentFileSecretStore()\n#endif')"

# SwiftLint limits. The planted files are generated, so each one breaks exactly one rule.
lint_case() { # name, expected rule identifier, file contents on stdin
    local name="$1" rule="$2" dir out
    dir="$TMP/lint-$name"
    mkdir -p "$dir/Sources/Fleet"
    cat >"$dir/Sources/Fleet/A.swift"
    cp "$ROOT/.swiftlint.yml" "$dir/.swiftlint.yml"
    out="$(cd "$dir" && swiftlint lint --strict --quiet 2>&1 || true)"
    if grep -q "($rule)" <<<"$out"; then
        printf 'ok   lint %s\n' "$name"
    else
        printf 'FAIL lint %s: %s not reported: %s\n' "$name" "$rule" "$out"; failures=$((failures + 1))
    fi
}

{ for i in $(seq 1 401); do echo "// line $i"; done; } | lint_case file-length file_length
{ echo 'struct A {'; for i in $(seq 1 252); do echo "    let v$i = 1"; done; echo '}'; } | lint_case type-body type_body_length
{ echo 'func f() {'; for i in $(seq 1 52); do echo "    g($i)"; done; echo '}'; } | lint_case function-body function_body_length
printf 'struct A {\n    struct B {\n        struct C {\n            struct D {}\n        }\n    }\n}\n' | lint_case type-nesting nesting

if [[ "$failures" -ne 0 ]]; then
    echo "$failures boundary self-test case(s) failed" >&2
    exit 1
fi
echo "boundary self-test ok"
