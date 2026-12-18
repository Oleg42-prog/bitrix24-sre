#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

usage() {
    printf '%s\n' \
        'Usage: bash report-http.sh [--threshold SECONDS] STORAGE_PATH [1h|24h|7d|30d]' \
        '       bash report-http.sh [--threshold SECONDS] STORAGE_PATH START_UTC END_UTC' \
        'UTC timestamps: YYYY-MM-DDTHH:MM:SSZ; start inclusive, end exclusive.' \
        'The default period is the last hour. Only saved HTTP data is read.' \
        'SLI-03 counts 2xx/3xx requests with duration <= the explicit threshold (0-86400 seconds).' \
        'No threshold is assumed; without --threshold, SLI-03 is N/A. Other calculations are unchanged.' \
        'Temporary files use TMPDIR (default /tmp); sort buffer: 32 MiB.'
}

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

validate_timestamp() {
    local normalized

    [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
        || fail 'Expected a UTC timestamp in YYYY-MM-DDTHH:MM:SSZ format.'
    normalized=$(date -u -d "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) \
        || fail 'Invalid UTC timestamp.'
    [[ "$normalized" == "$1" ]] || fail 'Invalid UTC timestamp.'
}

if (( $# == 1 )) && [[ "$1" == '--help' ]]; then
    usage
    exit 0
fi

threshold=''
if [[ "${1:-}" == --threshold ]]; then
    (( $# >= 3 )) || fail '--threshold requires SECONDS and STORAGE_PATH.'
    threshold=$2
    [[ "$threshold" =~ ^(0|[1-9][0-9]{0,5})(\.[0-9]{1,6})?$ ]] || fail 'Invalid threshold: use decimal seconds with at most six fractional digits.'
    awk -v value="$threshold" 'BEGIN { exit !(value + 0 <= 86400) }' || fail 'Threshold must not exceed 86400 seconds.'
    shift 2
fi

if (( $# < 1 || $# > 3 )); then
    usage >&2
    exit 1
fi

if (( $# == 3 )); then
    start_utc=$2
    end_utc=$3
    validate_timestamp "$start_utc"
    validate_timestamp "$end_utc"
    start_epoch=$(date -u -d "$start_utc" '+%s')
    end_epoch=$(date -u -d "$end_utc" '+%s')
else
    case "${2:-1h}" in
        1h) period_seconds=3600 ;;
        24h) period_seconds=86400 ;;
        7d) period_seconds=604800 ;;
        30d) period_seconds=2592000 ;;
        *) fail 'Supported periods: 1h, 24h, 7d, 30d.' ;;
    esac

    end_epoch=$(date -u '+%s')
    start_epoch=$(( end_epoch - period_seconds ))
    start_utc=$(date -u -d "@$start_epoch" '+%Y-%m-%dT%H:%M:%SZ')
    end_utc=$(date -u -d "@$end_epoch" '+%Y-%m-%dT%H:%M:%SZ')
fi

(( start_epoch < end_epoch )) || fail 'START_UTC must be earlier than END_UTC.'
period_seconds=$(( end_epoch - start_epoch ))
start_day=${start_utc:0:10}
last_day=$(date -u -d "@$(( end_epoch - 1 ))" '+%Y-%m-%d')

storage_path=$(readlink -f -- "$1")
data_dir="$storage_path/data/http"
[[ -d "$data_dir" && -r "$data_dir" && -x "$data_dir" ]] \
    || fail 'Cannot read the HTTP data directory.'

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
[[ -r "$script_dir/summarize-http.awk" && -r "$script_dir/format-http-report.awk" ]] \
    || fail 'Cannot read the HTTP report awk files.'

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/b24-http-report.XXXXXX")

cleanup() {
    rm -rf -- "$work_dir"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

find "$data_dir" -mindepth 1 -maxdepth 1 -type d -name 'batch-*' -print0 > "$work_dir/batches.list"
: > "$work_dir/files.list"
: > "$work_dir/statuses.tsv"
batch_count=0
selected_files=0
collector_rejected=0
shopt -s nullglob

while IFS= read -r -d '' batch_path; do
    [[ -r "$batch_path/checkpoint.tsv" && -r "$batch_path/stats.tsv" ]] \
        || fail 'A committed batch is missing readable metadata.'

    extra=''
    IFS=$'\t' read -r batch_bytes batch_records batch_accepted batch_rejected batch_last extra \
        < "$batch_path/stats.tsv"

    for value in "$batch_bytes" "$batch_records" "$batch_accepted" "$batch_rejected"; do
        [[ "$value" =~ ^(0|[1-9][0-9]*)$ ]] || fail 'Invalid batch counters.'
    done

    [[ -z "$extra" ]] || fail 'Unexpected fields in batch metadata.'
    [[ "$batch_last" == '-' || "$batch_last" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
        || fail 'Invalid batch timestamp.'
    (( batch_records == batch_accepted + batch_rejected )) || fail 'Inconsistent batch counters.'
    collector_rejected=$(( collector_rejected + batch_rejected ))
    batch_count=$(( batch_count + 1 ))

    for request_path in "$batch_path"/????-??-??.tsv "$batch_path"/????-??-??.tsv.gz; do
        request_name=${request_path##*/}
        request_day=${request_name:0:10}
        [[ "$request_day" < "$start_day" || "$request_day" > "$last_day" ]] && continue
        [[ -f "$request_path" && -r "$request_path" ]] || fail 'Cannot read a selected request file.'

        if [[ "$request_path" == *.gz && -e "${request_path%.gz}" ]]; then
            fail 'Both plain and compressed versions of a request file exist; refusing to count them twice.'
        fi

        printf '%s\0' "$request_path" >> "$work_dir/files.list"
        selected_files=$(( selected_files + 1 ))
    done
done < "$work_dir/batches.list"

recorded_gaps=0
gap_path="$storage_path/state/http/gaps.tsv"

if [[ -e "$gap_path" ]]; then
    [[ -r "$gap_path" ]] || fail 'Cannot read recorded collector gaps.'
    recorded_gaps=$(awk 'END { printf "%.0f", NR }' "$gap_path")
fi

stream_requests() {
    local request_path

    while IFS= read -r -d '' request_path; do
        if [[ "$request_path" == *.gz ]]; then
            gzip -cd -- "$request_path" || return 1
        else
            cat -- "$request_path" || return 1
        fi
    done < "$work_dir/files.list"
}

stream_requests | nice -n 10 awk \
    -v start_utc="$start_utc" \
    -v end_utc="$end_utc" \
    -v threshold="$threshold" \
    -v output_dir="$work_dir" \
    -f "$script_dir/summarize-http.awk" \
    | nice -n 10 sort \
        --buffer-size=32M \
        --parallel=1 \
        --temporary-directory="$work_dir" \
        -t $'\t' \
        -k1,1n \
        -k2,2n \
        > "$work_dir/latencies.tsv"

sort -t $'\t' -k1,1n "$work_dir/statuses.tsv" > "$work_dir/statuses-sorted.tsv"

nice -n 10 awk \
    -v start_utc="$start_utc" \
    -v end_utc="$end_utc" \
    -v threshold="$threshold" \
    -v period_seconds="$period_seconds" \
    -v batch_count="$batch_count" \
    -v selected_files="$selected_files" \
    -v collector_rejected="$collector_rejected" \
    -v recorded_gaps="$recorded_gaps" \
    -f "$script_dir/format-http-report.awk" \
    "$work_dir/totals.tsv" \
    "$work_dir/statuses-sorted.tsv" \
    "$work_dir/latencies.tsv"
