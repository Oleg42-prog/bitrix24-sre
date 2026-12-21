#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/common.sh"

usage() {
    printf '%s\n' \
        'Usage: bash report-operations.sh ROLE STORAGE_PATH [1h|24h|7d|30d]' \
        '       bash report-operations.sh ROLE STORAGE_PATH START_UTC END_UTC' \
        'Reads saved local run/heartbeat history only; does not call collectors, databases or systemctl.' \
        'Shows expected slots, missing records, completion freshness, unfinished runs and saved source backlog.' \
        'Completion is stale after two intervals plus the job timeout and five seconds of kill grace.' \
        'Timer activation is not verified. Missing records do not establish portal downtime.' \
        'Native sysstat status/mtime comes from saved heartbeat observations, not live resource collection.' \
        'Private temporary files and per-day input are used; old history is scanned to find latest known outcomes.' \
        'Exit: 0 generated, 2 malformed/conflicting history excluded; other errors stop.'
}

if (( $# == 1 )) && [[ "$1" == --help ]]; then usage; exit 0; fi
if (( $# < 2 || $# > 4 )); then usage >&2; exit 1; fi
role=$1
validate_role "$role"
storage_path=$(readlink -f -- "$2")
[[ -d "$storage_path" && -r "$storage_path" && -x "$storage_path" ]] || fail 'Cannot read monitoring storage.'
shift 2
select_period "$@"
for tool in gawk flock; do command -v "$tool" >/dev/null || fail 'A required operations report tool is missing.'; done
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/b24-operations-report.XXXXXX")
trap 'rm -f -- "$work_dir/input.tsv"; rmdir -- "$work_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
input="$work_dir/input.tsv"
: > "$input"
shopt -s nullglob
mapfile -t jobs < <(job_names "$role")
for job in "${jobs[@]}"; do
    job_settings "$role" "$job"
    job_id="$role-$job"
    printf 'P\t%s\t%s\t%s\t%s\n' "$job_id" "$interval" "$budget" "$phase" >> "$input"
    job_dir="$storage_path/data/operations/runs/$role/$job"
    for file in "$job_dir"/????-??-??.tsv "$job_dir"/????-??-??.tsv.gz; do
        name=${file##*/}
        stream_history "$file" | gawk -v mode=runs -v job_id="$job_id" -v file_day="${name:0:10}" \
            -v interval="$interval" -v budget="$budget" -v phase="$phase" \
            -f "$script_dir/normalize-history.awk" >> "$input"
    done
done
job_settings "$role" heartbeat
heartbeat_dir="$storage_path/data/operations/heartbeat/$role"
for file in "$heartbeat_dir"/????-??-??.tsv "$heartbeat_dir"/????-??-??.tsv.gz; do
    name=${file##*/}
    stream_history "$file" | gawk -v mode=heartbeat -v role="$role" -v job_id="$role-heartbeat" \
        -v file_day="${name:0:10}" -v interval="$interval" -v phase="$phase" \
        -f "$script_dir/normalize-history.awk" >> "$input"
done
nice -n 10 gawk -v role="$role" -v start_utc="$start_utc" -v end_utc="$end_utc" \
    -v start_epoch="$start_epoch" -v end_epoch="$end_epoch" \
    -f "$script_dir/summarize-operations.awk" "$input"
