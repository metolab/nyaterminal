# Releasing

How a build of nyaterminal gets to people: iOS through TestFlight (and later the App Store), the Mac as a Developer ID app,
notarized, in a disk image. Every step that can be is a script; the few that cannot are marked **Account Holder**, as Apple lets
only the account's holder do them, on the website. `docs/DEFERRED.md` §17 has what is still to check by hand before the first
public release.

## Where things are

| What | Where |
| --- | --- |
| App Store Connect app | Nya Terminal, `moe.lyn.nyaterminal`, Apple ID 6830545849, team 69SRA4N9BH |
| TestFlight | groups Internal (no review) and Public, link https://testflight.apple.com/join/xezYsYCS (after Beta App Review) |
| iCloud container | `iCloud.moe.lyn.nyaterminal`, https://icloud.developer.apple.com/dashboard/ |
| Credentials | `~/Code/apple-sign/.secrets/`, never in the repository: the App Store Connect API key (Admin), and in `developer-id/` the Developer ID private key, its certificate, the signing keychain and its password, and the Developer ID provisioning profile |
| Environment for the scripts | `source ~/Code/apple-sign/release.env` (paths and IDs only) |
| CloudKit management token | `~/.config/cktool`, saved by `xcrun cktool save-token --type management --method file` |
| Account notes | `~/Code/apple-sign/状态.md` |
| Archives (symbols) | `~/Library/Developer/Xcode/Archives/<date>/nyaterminal-<version>-<build>-<ios\|mac>.xcarchive`, kept by the scripts |
| What is handed out (Mac) | `.build/release/mac/nyaterminal-<version>-<build>.dmg`, and a `.zip` of the same app |

## Each release

1. **Start clean.** `git status` empty, on `main`. `scripts/check.sh` passes. For a change to the UI, the UI tests too
   (`docs/TESTING.md`).
2. **Number it.** In `project.yml`, raise `CURRENT_PROJECT_VERSION` (every upload; App Store Connect refuses a number it has
   seen) and, for a release people should see as new, `MARKETING_VERSION`. Commit.
3. **iCloud schema, if the record types changed** (`SyncItem.Kind`, `CloudKitRecords`). Edit `CloudKit/schema.ckdb`, then
   `scripts/cloudkit-schema.sh check` and `scripts/cloudkit-schema.sh import` (Development). **Account Holder:** CloudKit Console,
   the container, Deploy Schema Changes…. Check it arrived:
   `xcrun cktool export-schema --team-id 69SRA4N9BH --container-id iCloud.moe.lyn.nyaterminal --environment production`.
   This comes before any build that writes the new types: a signed build talks only to Production, and Production refuses a
   type or field it does not have. Production only adds; a type or field once deployed stays.
4. **Write what to test**, a file with a `zh-Hans:` paragraph and an `en-US:` one.
5. **iOS.** `source ~/Code/apple-sign/release.env`, then `scripts/release-ios.sh --notes NOTES [--external]`. It archives,
   signs in the cloud, uploads, waits for processing, checks export compliance (answered by the Info.plist), and sets what to
   test. Internal testers have it then. `--external` also submits it for Beta App Review behind the public link; App Store
   Connect refuses that while another build of the same version is in review, and `scripts/testflight.py <build> --external`
   submits it later.
6. **Mac.** `scripts/release-mac.sh --install` (same environment). It archives, signs with Developer ID, checks the signature,
   the hardened runtime, the entitlements and profile (iCloud Production, push production), notarizes and staples the app and
   the disk image, asks Gatekeeper and `syspolicy_check`, and installs the app from that disk image in /Applications. Quit the
   app first; `scripts/install-mac.sh <dmg>` installs a disk image already made.
7. **Try it as a first launch** (below), on the Mac and on a phone from TestFlight with the old app deleted first.
8. **Tag it.** `git tag v<version>-<build>` on the commit that was built, and push when there is a remote.

## Trying a first launch

What a new user meets, and where a sync engine starts from nothing. On the Mac, with the app quit:

```
F="$HOME/Library/Application Support/nyaterminal/cloud-engine.json"
cp "$F" /tmp/cloud-engine.backup.json && rm "$F"
open -g -a "/Applications/Nya Terminal.app"    # in the background: it does not take focus
```

A minute later: the process is still there (`pgrep -fl "Nya Terminal"`), no new `Nya Terminal-*.ips` in
`~/Library/Logs/DiagnosticReports`, and the state file names the records the server took:

```
python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["systemFields"]))' "$F"
```

Settings › iCloud says up to date only when nothing waits to be sent, and failed, with the reason, when the server refused.

## When it goes wrong

| Seen | Meaning, and what to do |
| --- | --- |
| A crash report | `~/Library/Logs/DiagnosticReports/Nya Terminal-*.ips` on a Mac. Symbolicate the app's frames with the kept archive: `xcrun atos -o "<archive>/dSYMs/Nya Terminal.app.dSYM/Contents/Resources/DWARF/Nya Terminal" -arch arm64 -l <load address> <addresses>`. An assertion inside a system framework says what it wants in its message, in the framework's strings near the crashing address. iOS crashes from TestFlight are in App Store Connect › TestFlight › Crashes, symbolicated with the uploaded symbols. |
| `missingApp(bundleId:)` on upload | No app record. **Account Holder:** App Store Connect › Apps › + (the API cannot make one). |
| ITMS-90592, export compliance code | The Info.plist says YES to non-exempt encryption without a code. It says NO, the Account Holder's answer; see `project.yml`. |
| `Cloud signing permission error` | An API key may not use the cloud-managed Developer ID certificate. The Mac signs with the local one; check the environment is sourced. |
| No Developer ID identity, or it expired | The certificate ends 2027-12-04. **Account Holder:** a new Developer ID Application (G2) certificate from a CSR of the key (`scripts/setup-mac-signing.sh` prints the command), then `scripts/setup-mac-signing.sh KEY CERT DIR` again, and a new Developer ID profile for it (API, type `MAC_APP_DIRECT`). |
| Notarization not accepted | `.build/release/mac/notary-log.json` names each file and why. |
| Gatekeeper refuses the disk image | It is not signed; the script signs it with the Developer ID identity. |
| `ANOTHER_BUILD_IN_REVIEW` | One build per version in Beta App Review at a time: wait, then `scripts/testflight.py <build> --external`. A build that should not reach anyone can be expired in App Store Connect. |
| cktool: session expired or invalid | The token is wrong or of the wrong kind: a **Management** token, saved again with `--force`. |
| cktool: not applicable in production | Production is changed in the CloudKit Console only. |
| Sync says failed after a release | Usually a type or field the build writes that Production lacks: step 3. Records refused that way are sent again at the next launch. |

## What only the Account Holder can do

Make the App Store Connect app; make a Developer ID certificate; deploy the CloudKit schema to Production; make a CloudKit
management token; accept new agreements on developer.apple.com (uploads stop until they are). Everything else here is done
with the API key.
