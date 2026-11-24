#!/usr/bin/env python3
"""What a change needs, from the paths it touched. Used by scripts/verify.sh, which runs what this prints.

    python3 -I scripts/verify-plan.py PACKAGE_JSON DIFF_FILE < changed-paths

PACKAGE_JSON is `swift package dump-package`. DIFF_FILE is the change's `git diff`, for the lines that decide whether Release needs
checking. Prints one `key=value` per line:

    swift=0|1          lint, boundary rules and `swift build`
    boundary_self=0|1  the boundary rules' own self-test
    tests=all|none|T1,T2   swift test, all or these test targets
    memory=0|1         the two memory bounds, each alone
    apps=0|1           the Debug app builds, both platforms
    release=0|1        the Release builds and the check that development code stays out of them
    ui=...             UI scenarios that could show the change. Advice: verify.sh never runs them
    why=...            one line per decision, for the person reading
"""
import json
import re
import sys

# A change here can reach every test, or the build itself.
EVERYTHING = re.compile(
    r"^(Package\.swift|Package\.resolved|Vendor/|Tests/Fixtures/"
    r"|scripts/(build-native|run-tests|check|app-checks|verify)\.sh|scripts/verify-plan\.py)"
)
# The rules themselves: lint and the boundary rules run over the whole tree, whatever else changed.
RULES = re.compile(r"^(\.swiftlint\.yml|scripts/check-boundaries\.pl|scripts/test-boundaries\.sh)$")
# What only the full check shows: Debug-only code and the markers that must stay out of Release.
RELEASE_MARKERS = re.compile(r"#if DEBUG|NYA_|DevelopmentFileSecretStore|LocalRunGuard")
# The code a transfer's bytes go through, whose memory bound is checked in a process of its own. Changed itself, not merely above
# something that changed: a colour in DesignSystem moves no bytes.
MEMORY_MODULES = {"Transfers", "HostLink", "LocalHostLink", "SSHHostLink", "SSHKit"}
# Where a person could see the change, and the Mac scenario that would show it (`NYA_UI_ONLY=<name> scripts/ui-test-mac.sh`).
UI_SCENARIOS = {
    "FeatureWorkspace": ["workspace"],
    "FeatureTerminal": ["terminal", "paste"],
    "FeatureFiles": ["files"],
    "FeatureHosts": ["settings", "changed"],
    "FeatureKeys": ["settings"],
    "FeatureNotifications": ["settings"],
    "DesignSystem": ["screens"],
    "Navigation": ["screens"],
    "AppComposition": ["screens"],
}


def main() -> None:
    package = json.load(open(sys.argv[1]))
    diff = open(sys.argv[2], encoding="utf-8", errors="replace").read()
    paths = [line.strip() for line in sys.stdin if line.strip()]
    why: list[str] = []

    depends: dict[str, set[str]] = {}
    tests: set[str] = set()
    for target in package["targets"]:
        names = set()
        for dependency in target.get("dependencies", []):
            for value in dependency.values():
                names.add(value[0] if isinstance(value, list) else str(value))
        depends[target["name"]] = names
        if target["type"] == "test":
            tests.add(target["name"])

    swift = any(p.endswith(".swift") or EVERYTHING.match(p) or RULES.match(p) for p in paths)
    everything = sorted(p for p in paths if EVERYTHING.match(p))
    changed_modules = {p.split("/")[1] for p in paths if p.startswith("Sources/") and p.count("/") >= 2}
    changed_tests = {p.split("/")[1] for p in paths if p.startswith("Tests/") and p.split("/")[1] in tests}

    # Everything that depends on a changed module, however far down.
    affected = set(changed_modules)
    grew = True
    while grew:
        grew = False
        for name, needs in depends.items():
            if name not in affected and needs & affected:
                affected.add(name)
                grew = True
    chosen = (affected & tests) | changed_tests
    if any("/Resources/" in p or p.endswith(".xcstrings") for p in paths):
        chosen.add("LocalizationTests")

    if everything:
        test_plan = "all"
        why.append("tests: all, since " + ", ".join(everything[:3]) + " can reach any of them")
    elif not chosen:
        test_plan = "none"
        why.append("tests: none, no Swift module or test changed")
    elif chosen >= tests:
        test_plan = "all"
        why.append("tests: all, every test target depends on what changed")
    else:
        test_plan = ",".join(sorted(chosen))
        why.append(f"tests: {len(chosen)} of {len(tests)} targets, those that depend on " + ", ".join(sorted(changed_modules | changed_tests)))

    memory = bool(everything) or bool(changed_modules & MEMORY_MODULES)
    if memory:
        why.append("memory bounds: transfer or link code, or the build, changed")

    app_sources = any(p.startswith(("Sources/", "Apps/")) or p == "project.yml" for p in paths) or bool(everything)
    if app_sources:
        why.append("apps: Debug builds for macOS and the iOS simulator, as app code changed")

    # Only lines of app code count: the docs name these markers all the time.
    changed_lines, current = [], ""
    for line in diff.splitlines():
        if line.startswith("diff --git "):
            current = line.split(" b/", 1)[-1]
        elif line[:1] in "+-" and not line.startswith(("+++", "---")) and current.startswith(("Sources/", "Apps/")):
            changed_lines.append(line)
    changed_lines = "\n".join(changed_lines)
    release = bool(everything) or any(p == "project.yml" or p.startswith("Apps/") for p in paths) \
        or bool(RELEASE_MARKERS.search(changed_lines))
    if release:
        why.append("release: project, app or Debug-only code changed, so Release is built and checked for development code")

    boundary_self = bool(everything) or any(p.startswith(("scripts/check-boundaries.pl", "scripts/test-boundaries.sh")) for p in paths)

    ui = sorted({name for module in changed_modules for name in UI_SCENARIOS.get(module, [])})
    ui_ios = sorted({p.split("/")[-1] for p in paths if p.startswith("Tests/UITests/iOS/")})
    advice = []
    if ui:
        advice.append("mac: " + " ".join(ui))
    if ui_ios:
        advice.append("ios tests changed: " + " ".join(ui_ios))

    print(f"swift={int(swift)}")
    print(f"boundary_self={int(boundary_self)}")
    print(f"tests={test_plan}")
    print(f"memory={int(memory)}")
    print(f"apps={int(app_sources)}")
    print(f"release={int(release)}")
    print("ui=" + "; ".join(advice))
    for line in why:
        print("why=" + line)


main()
