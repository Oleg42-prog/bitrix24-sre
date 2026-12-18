#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/common.sh"

usage() {
    printf '%s\n' \
        'Usage: bash report-infrastructure.sh STORAGE_PATH [1h|24h|7d|30d]' \
        '       bash report-infrastructure.sh STORAGE_PATH START_UTC END_UTC' \
        'Start inclusive, end exclusive; default 1h. Reads saved snapshots and registered native sysstat files.' \
        'Requires gawk and jq; native history also needs a compatible sadf (sysstat 12.x JSON schema).' \
        'No df, journal reads, sadc, live resource probes, scheduling or source modifications are performed.' \
        'Native exports: timeout 60s/file, maximum 64 MiB JSON/file; use a shorter period if necessary.' \
        'Rates/CPU means are interval-weighted; disk await/request size are IO-weighted.' \
        'Only complete nonoverlapping native rate intervals inside the selected period are aggregated.' \
        'Names are URI-encoded. Inventory is the latest saved observation before END, possibly older than START.' \
        'Exit: 0 report generated (coverage may be Unknown), 2 malformed/overlapping data excluded; other errors stop.'
}

if (( $# == 1 )) && [[ "$1" == --help ]]; then usage; exit 0; fi
if (( $# < 1 || $# > 3 )); then usage >&2; exit 1; fi
for tool in gawk jq; do command -v "$tool" >/dev/null || fail 'A required report tool is missing.'; done
storage_path=$(readlink -f -- "$1")
shift
select_period "$@"
root="$storage_path/data/infrastructure"
[[ -d "$root" && -r "$root" && -x "$root" ]] || fail 'Cannot read infrastructure data.'
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/b24-infrastructure-report.XXXXXX")
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
: > "$work_dir/input.tsv"
shopt -s nullglob

stream_records() {
    local plain=$1

    [[ ! -e "$plain" || ! -e "$plain.gz" ]] || fail 'Both plain and compressed copies exist; refusing duplicate input.'
    if [[ -f "$plain.gz" && -r "$plain.gz" ]]; then gzip -cd -- "$plain.gz"
    elif [[ -f "$plain" && -r "$plain" ]]; then cat -- "$plain"
    else fail 'A committed batch is missing readable records.'; fi
}

for group in host filesystems events; do
    for source_dir in "$root/$group"/*; do
        [[ -d "$source_dir" ]] || continue
        source_id=${source_dir##*/}
        validate_source_id "$source_id"
        total_entries=0
        total_ignored=0
        total_rejected=0
        total_batches=0
        find "$source_dir" -mindepth 1 -maxdepth 1 -type d -name 'batch-*' -print0 > "$work_dir/batches.list"

        while IFS= read -r -d '' batch_path; do
            [[ -r "$batch_path/snapshot.tsv" ]] || fail 'Snapshot metadata is missing.'
            mapfile -t metadata < "$batch_path/snapshot.tsv"
            (( ${#metadata[@]} == 1 )) || fail 'Invalid snapshot metadata length.'
            extra=''
            IFS=$'\t' read -r timestamp saved_source saved_kind outcome reason code elapsed rows extra <<< "${metadata[0]}"
            validate_timestamp "$timestamp"
            [[ "$saved_source" == "$source_id" && "$saved_kind" == "$group" && -z "$extra" ]] || fail 'Snapshot source does not match its directory.'
            [[ "$rows" =~ ^(0|[1-9][0-9]{0,14})$ && "$code" =~ ^[0-9]{1,3}$ && "$elapsed" =~ ^[0-9]+([.][0-9]+)?$ ]] || fail 'Invalid snapshot counters.'
            [[ ( "$outcome $reason $code" == 'ok none 0' ) \
                || ( "$outcome" == partial && "$reason" =~ ^(read_failures|unsupported_payloads)$ && "$code" == 2 ) ]] || fail 'Invalid snapshot outcome.'
            stream_records "$batch_path/records.tsv" | gawk -v source_id="$source_id" -v expected_rows="$rows" \
                -f "$script_dir/normalize-report.awk" >> "$work_dir/input.tsv"
            printf 'S\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$timestamp" "$source_id" "$group" "$outcome" "$reason" "$code" "$elapsed" "$rows" >> "$work_dir/input.tsv"
            total_batches=$(( total_batches + 1 ))

            if [[ "$group" == events ]]; then
                [[ -r "$batch_path/checkpoint.tsv" && -r "$batch_path/stats.tsv" ]] || fail 'Journal batch metadata is missing.'
                extra=''
                IFS=$'\t' read -r entries categorized ignored rejected events boots extra < "$batch_path/stats.tsv"
                for value in "$entries" "$categorized" "$ignored" "$rejected" "$events" "$boots"; do
                    [[ "$value" =~ ^(0|[1-9][0-9]{0,14})$ ]] || fail 'Invalid journal counters.'
                done
                [[ -z "$extra" ]] && (( entries == categorized + ignored + rejected && events == categorized + boots && rows == events )) \
                    || fail 'Inconsistent journal counters.'
                total_entries=$(( total_entries + entries ))
                total_ignored=$(( total_ignored + ignored ))
                total_rejected=$(( total_rejected + rejected ))
            fi
        done < "$work_dir/batches.list"

        if [[ "$group" == events ]]; then
            gap_file="$storage_path/state/infrastructure/events/$source_id/gaps.tsv"
            gaps=0
            if [[ -e "$gap_file" ]]; then
                [[ -r "$gap_file" ]] || fail 'Cannot read journal gaps.'
                gaps=$(gawk 'END { printf "%.0f", NR }' "$gap_file")
            fi
            printf 'Q\t-\t%s\tevents\t%s\t%s\t%s\t%s\t%s\n' \
                "$source_id" "$total_entries" "$total_ignored" "$total_rejected" "$gaps" "$total_batches" >> "$work_dir/input.tsv"
        fi
    done
done

declare -A seen_files=()
for source_dir in "$root/sysstat"/*; do
    [[ -d "$source_dir" ]] || continue
    source_id=${source_dir##*/}
    validate_source_id "$source_id"
    [[ -r "$source_dir/source.tsv" ]] || fail 'Registered sysstat metadata is missing.'
    mapfile -t metadata < "$source_dir/source.tsv"
    (( ${#metadata[@]} == 1 )) || fail 'Invalid sysstat metadata length.'
    extra=''
    IFS=$'\t' read -r version machine_id sa_dir extra <<< "${metadata[0]}"
    [[ "$version" == sysstat-v1 && "$machine_id" =~ ^[0-9a-f]{32}$ && "$sa_dir" == /* && -z "$extra" ]] || fail 'Invalid sysstat source metadata.'
    [[ -d "$sa_dir" && -r "$sa_dir" && -x "$sa_dir" ]] || fail 'Cannot read registered sysstat history.'
    count_files=0
    compressed_files=0
    same_files=0
    host_digest=''
    seen_files=()
    find "$sa_dir" -mindepth 1 -maxdepth 1 -type f -print0 > "$work_dir/native.list"

    while IFS= read -r -d '' native_file; do
        name=${native_file##*/}
        if [[ "$name" =~ ^sa([0-9]{2}|[0-9]{8})\.(gz|xz|bz2)$ ]]; then compressed_files=$(( compressed_files + 1 )); continue; fi
        [[ "$name" =~ ^sa([0-9]{2}|[0-9]{8})$ ]] || continue
        [[ -r "$native_file" ]] || fail 'Cannot read a native sysstat file.'
        identity=$(stat -Lc '%d:%i' -- "$native_file")
        if [[ -n "${seen_files[$identity]:-}" ]]; then same_files=$(( same_files + 1 )); continue; fi
        seen_files[$identity]=1
        command -v sadf >/dev/null || fail 'sadf is required to read registered native history.'
        sadf_args=(-j -P ALL)
        if [[ "${start_utc:0:10}" == "${end_utc:0:10}" ]]; then sadf_args+=(-s "${start_utc:11:8}" -e "${end_utc:11:8}"); fi
        set +e
        timeout --kill-after=5s 60s nice -n 10 sadf "${sadf_args[@]}" "$native_file" \
            -- -u ALL -q -r ALL -S -W -d -n DEV,EDEV 2>/dev/null \
            | head -c 67108865 > "$work_dir/native.json"
        pipeline_status=("${PIPESTATUS[@]}")
        set -e
        (( $(stat -Lc '%s' -- "$work_dir/native.json") <= 67108864 )) || fail 'Native export exceeds 64 MiB; choose a shorter period.'
        (( pipeline_status[0] == 0 && pipeline_status[1] == 0 )) || fail 'sadf failed or timed out; check binary/version compatibility.'
        current_host=$(jq -er '.sysstat.hosts | select(type == "array" and length == 1) | .[0].nodename | select(type == "string" and length > 0)' \
            "$work_dir/native.json" 2>/dev/null | sha256sum) || fail 'Invalid sysstat host metadata.'
        [[ -z "$host_digest" || "$host_digest" == "$current_host" ]] || fail 'A sysstat source contains files from different hosts.'
        host_digest=$current_host
        jq -r --arg source_id "$source_id" -f "$script_dir/normalize-sysstat.jq" "$work_dir/native.json" \
            > "$work_dir/native.tsv" 2>/dev/null || fail 'Unsupported or malformed sadf JSON.'
        gawk -v source_id="$source_id" -f "$script_dir/normalize-report.awk" "$work_dir/native.tsv" >> "$work_dir/input.tsv"
        count_files=$(( count_files + 1 ))
    done < "$work_dir/native.list"

    printf 'Q\t-\t%s\tsysstat\t%s\t%s\t%s\t0\t0\n' "$source_id" "$count_files" "$compressed_files" "$same_files" >> "$work_dir/input.tsv"
done

nice -n 10 sort --buffer-size=32M --parallel=1 --temporary-directory="$work_dir" \
    -t $'\t' -k2,2 -k3,3 -k4,4 -k5,5 -k6,6 -k1,1 -k8,8 "$work_dir/input.tsv" > "$work_dir/sorted.tsv"
nice -n 10 gawk -v start_utc="$start_utc" -v end_utc="$end_utc" -v start_epoch="$start_epoch" \
    -v period_seconds="$period_seconds" -f "$script_dir/summarize-infrastructure.awk" "$work_dir/sorted.tsv"
