#!/usr/bin/env bash
# The CloudKit schema the app writes, CloudKit/schema.ckdb, into the container's Development environment. Production cannot be
# written from here: after importing, deploy it in the CloudKit Console (Deploy Schema Changes…), which a signed Release build
# needs before its first save. The record types are SyncItem.Kind's, and the fields CloudKitRecords' (all encrypted).
#
#   scripts/cloudkit-schema.sh check     # how Development differs from the file, changing nothing
#   scripts/cloudkit-schema.sh import    # makes Development match the file
#   scripts/cloudkit-schema.sh export    # prints what Development has
#
# Needs a CloudKit management token (CloudKit Console › Settings › Tokens), saved once with
# `xcrun cktool save-token --type management --method file`.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEAM="${DEVELOPMENT_TEAM:-69SRA4N9BH}"
CONTAINER="iCloud.moe.lyn.nyaterminal"
FILE="$ROOT/CloudKit/schema.ckdb"
WHERE=(--team-id "$TEAM" --container-id "$CONTAINER" --environment development)

case "${1:-check}" in
    check) xcrun cktool validate-schema "${WHERE[@]}" --file "$FILE" ;;
    import) xcrun cktool import-schema "${WHERE[@]}" --validate --file "$FILE" ;;
    export) xcrun cktool export-schema "${WHERE[@]}" ;;
    *) echo "usage: $0 check|import|export" >&2; exit 2 ;;
esac
