#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/common.sh"

usage() {
    printf '%s\n' \
        'Usage: bash collect-filesystems.sh SOURCE_ID STORAGE_PATH MOUNTPOINT [MOUNTPOINT ...]' \
        'Select 1-64 exact absolute local mountpoints; subdirectories are not accepted.' \
        'Only ext2/3/4, xfs, btrfs, f2fs, zfs, vfat, exfat and ntfs3 are allowed.' \
        'Network, autofs and virtual filesystems are not traversed. Requires findmnt, jq, gawk and GNU df.' \
        'Records bytes and inode counts; negative available space is preserved. Names are URI-encoded.' \
        'Exit: 0 saved measurements, 2 saved partial/read failures, 75 lock held. No scheduling or cleanup.'
}

if (( $# == 1 )) && [[ "$1" == --help ]]; then usage; exit 0; fi
if (( $# < 3 || $# > 66 )); then usage >&2; exit 1; fi
source_id=$1
storage_arg=$2
shift 2
declare -A selected=()

for point in "$@"; do
    [[ "$point" == /* && "$point" != *$'\n'* && "$point" != *$'\r'* && "$point" != *$'\t'* ]] \
        || fail 'Mountpoints must be absolute paths without control separators.'
    [[ -z "${selected[$point]:-}" ]] || fail 'Duplicate mountpoint.'
    selected[$point]=1
done

for tool in findmnt jq gawk df; do command -v "$tool" >/dev/null || fail 'A required filesystem tool is missing.'; done
init_storage filesystems "$source_id" "$storage_arg"
bind_source "filesystems-v1:$machine_id"
start_snapshot
failed=0

mount_info() {
    timeout --kill-after=1s 5s findmnt --json --nocanonicalize --mountpoint "$point" \
        --output TARGET,SOURCE,FSTYPE,ID 2>/dev/null \
        | jq -er --arg point "$point" '
            .filesystems | select(type == "array" and length == 1) | .[0]
            | select(.target == $point and (.source | type) == "string" and (.fstype | type) == "string")
            | select((.id | tostring) | test("^[0-9]+$"))
            | [.target, .source, .fstype, (.id | tostring)] | @tsv'
}

record_failure() {
    printf 'F\t%s\t%s\tfilesystem\t%s\t%s\t%s\t-\n' \
        "$timestamp" "$source_id" "$entity" "$1" "$2" >> "$staging_dir/records.tsv"
    failed=$(( failed + 1 ))
}

for point in "$@"; do
    entity=$(jq -nr --arg value "$point" '$value | @uri')
    if ! before=$(mount_info); then record_failure mount_unavailable 1; continue; fi
    IFS=$'\t' read -r mount_target mount_device filesystem mount_id <<< "$before"
    case "$filesystem" in
        ext2|ext3|ext4|xfs|btrfs|f2fs|zfs|vfat|exfat|ntfs3) ;;
        *) record_failure disallowed_filesystem 1; continue ;;
    esac

    code=0
    timeout --kill-after=1s 8s df --local --block-size=1 --output=size,used,avail,itotal,iused,iavail \
        -- "$point" > "$work_dir/df" 2>/dev/null || code=$?
    if (( code != 0 )); then record_failure df_error "$code"; continue; fi
    if ! after=$(mount_info) || [[ "$before" != "$after" ]]; then record_failure mount_changed 1; continue; fi

    if ! gawk -v timestamp="$timestamp" -v source_id="$source_id" -v entity="$entity" \
        -f "$script_dir/parse-filesystem.awk" "$work_dir/df" > "$work_dir/measurements"; then
        record_failure invalid_df_response 1
        continue
    fi

    cat -- "$work_dir/measurements" >> "$staging_dir/records.tsv"
    encoded_device=$(jq -nr --arg value "$mount_device" '$value | @uri')
    printf 'I\t%s\t%s\tfilesystem\t%s\tdevice\t%s\t-\n' \
        "$timestamp" "$source_id" "$entity" "$encoded_device" >> "$staging_dir/records.tsv"
    printf 'I\t%s\t%s\tfilesystem\t%s\tfstype\t%s\t-\n' \
        "$timestamp" "$source_id" "$entity" "$filesystem" >> "$staging_dir/records.tsv"
done

if (( failed > 0 )); then outcome=partial; reason=read_failures; result_code=2; fi
publish_snapshot
(( failed == 0 )) || exit 2
