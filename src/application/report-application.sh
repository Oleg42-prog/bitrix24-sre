#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/common.sh"

usage() {
    printf '%s\n' \
        'Usage: bash report-application.sh STORAGE_PATH [1h|24h|7d|30d]' \
        '       bash report-application.sh STORAGE_PATH START_UTC END_UTC' \
        'Reads saved application batches only; includes the existing HTTP report when available.' \
        'UTC periods are start-inclusive, end-exclusive. Default: 1h. Requires GNU awk.' \
        'Counter rates require successful consecutive snapshots at most 90 seconds apart.' \
        'Batch rejection/gap/ignored/undated-line counts cover all available history, not just the period.' \
        'Recognized undated Apache messages are reported separately, never assigned an event time or SLI.' \
        'No SQL, HTTP requests, source logs, configuration changes or cleanup are performed.' \
        'Exit: 0 report complete, 2 malformed saved records excluded; other errors stop the report.'
}

if (( $# == 1 )) && [[ "$1" == '--help' ]]; then
    usage
    exit 0
fi

if (( $# < 1 || $# > 3 )); then
    usage >&2
    exit 1
fi

command -v gawk >/dev/null || fail 'GNU awk is required.'
storage_path=$(readlink -f -- "$1")
shift
select_period "$@"
data_dir="$storage_path/data/application"
[[ -d "$data_dir" && -r "$data_dir" && -x "$data_dir" ]] || fail 'Cannot read application data.'
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/b24-application-report.XXXXXX")

cleanup() {
    rm -rf -- "$work_dir"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
shopt -s nullglob
: > "$work_dir/input.tsv"

stream_file() {
    local plain=$1

    [[ ! -e "$plain" || ! -e "$plain.gz" ]] || fail 'Both plain and compressed versions exist; refusing duplicate data.'

    if [[ -f "$plain.gz" && -r "$plain.gz" ]]; then
        gzip -cd -- "$plain.gz" || return 1
    elif [[ -f "$plain" && -r "$plain" ]]; then
        cat -- "$plain" || return 1
    else
        fail 'A committed batch is missing a readable data file.'
    fi
}

for source_dir in "$data_dir/logs"/*; do
    [[ -d "$source_dir" ]] || continue
    source_id=${source_dir##*/}
    validate_source_id "$source_id"
    source_rejected=0
    source_ignored=0
    source_undated=0
    source_batches=0
    find "$source_dir" -mindepth 1 -maxdepth 1 -type d -name 'batch-*' -print0 > "$work_dir/batches.list"

    while IFS= read -r -d '' batch_path; do
        [[ -r "$batch_path/stats.tsv" && -r "$batch_path/checkpoint.tsv" ]] || fail 'Log batch metadata is missing.'
        extra=''
        IFS=$'\t' read -r bytes records accepted rejected ignored last_timestamp undated extra < "$batch_path/stats.tsv"
        undated=${undated:-0}

        for value in "$bytes" "$records" "$accepted" "$rejected" "$ignored" "$undated"; do
            [[ "$value" =~ ^(0|[1-9][0-9]{0,14})$ ]] || fail 'Invalid log batch counters.'
        done

        [[ -z "$extra" && ( "$last_timestamp" == '-' || "$last_timestamp" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ) ]] \
            || fail 'Invalid log batch metadata.'
        (( records == accepted + rejected + ignored + undated )) || fail 'Inconsistent log batch counters.'
        source_rejected=$(( source_rejected + rejected ))
        source_ignored=$(( source_ignored + ignored ))
        source_undated=$(( source_undated + undated ))
        source_batches=$(( source_batches + 1 ))

        if (( accepted > 0 )) || [[ -e "$batch_path/events.tsv" || -e "$batch_path/events.tsv.gz" ]]; then
            stream_file "$batch_path/events.tsv" | gawk \
                -v mode=events -v source_id="$source_id" -v expected_count="$accepted" \
                -f "$script_dir/normalize-report.awk" >> "$work_dir/input.tsv"
        fi

        if (( undated > 0 )) || [[ -e "$batch_path/undated.tsv" || -e "$batch_path/undated.tsv.gz" ]]; then
            stream_file "$batch_path/undated.tsv" | gawk \
                -v mode=undated -v source_id="$source_id" -v expected_count="$undated" \
                -f "$script_dir/normalize-report.awk" >> "$work_dir/input.tsv"
        fi
    done < "$work_dir/batches.list"

    gaps=0
    gap_path="$storage_path/state/application/logs/$source_id/gaps.tsv"

    if [[ -e "$gap_path" ]]; then
        [[ -r "$gap_path" ]] || fail 'Cannot read recorded log gaps.'
        gaps=$(gawk 'END { printf "%.0f", NR }' "$gap_path")
    fi

    printf 'Q\t-\t%s\tlogs\t%s\t%s\t%s\t%s\t%s\n' \
        "$source_id" "$source_rejected" "$source_ignored" "$source_batches" "$gaps" "$source_undated" >> "$work_dir/input.tsv"
done

for source_dir in "$data_dir/status"/*; do
    [[ -d "$source_dir" ]] || continue
    source_id=${source_dir##*/}
    validate_source_id "$source_id"
    find "$source_dir" -mindepth 1 -maxdepth 1 -type d -name 'batch-*' -print0 > "$work_dir/batches.list"

    while IFS= read -r -d '' batch_path; do
        sample_id=${batch_path##*/}
        [[ "$sample_id" =~ ^batch-[A-Za-z0-9_-]+$ ]] || fail 'Invalid status batch name.'
        [[ -r "$batch_path/snapshot.tsv" ]] || fail 'Status batch metadata is missing.'
        {
            cat -- "$batch_path/snapshot.tsv"
            stream_file "$batch_path/metrics.tsv"
        } | gawk -v mode=status -v source_id="$source_id" -v sample_id="$sample_id" \
            -f "$script_dir/normalize-report.awk" >> "$work_dir/input.tsv"
    done < "$work_dir/batches.list"
done

nice -n 10 sort --buffer-size=32M --parallel=1 --temporary-directory="$work_dir" \
    -t $'\t' -k2,2 -k3,3 -k1,1 -k10,10 -k8,8 "$work_dir/input.tsv" > "$work_dir/sorted.tsv"
set +e
nice -n 10 gawk -v start_utc="$start_utc" -v end_utc="$end_utc" \
    -v start_epoch="$start_epoch" -v period_seconds="$period_seconds" \
    -f "$script_dir/summarize-application.awk" "$work_dir/sorted.tsv"
report_code=$?
set -e
(( report_code == 0 || report_code == 2 )) || exit "$report_code"

if [[ -d "$storage_path/data/http" ]]; then
    printf '\nHTTP traffic (shared service data):\n'
    set +e
    bash "$script_dir/../service/report-http.sh" "$storage_path" "$start_utc" "$end_utc"
    http_code=$?
    set -e
    (( http_code == 0 || http_code == 2 )) || exit "$http_code"
    (( http_code == 0 )) || report_code=2
else
    printf '\nHTTP traffic: N/A; no saved HTTP data in this storage.\n'
fi

exit "$report_code"
