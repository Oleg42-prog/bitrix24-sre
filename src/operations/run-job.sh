#!/usr/bin/env bash
set +x
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/common.sh"

usage() {
    printf '%s\n' \
        'Usage: bash run-job.sh ROLE JOB STORAGE_PATH PLANNED_UTC -- COMMAND [ARG ...]' \
        'ROLE: portal or db-main. Known jobs use fixed interval, phase and timeout contracts.' \
        'PLANNED_UTC must be an aligned scheduled slot; - records a planning failure without execution.' \
        'Writes daily start/finish history and a temporary running marker; unfinished runs remain visible.' \
        'Only allowlisted counters are retained. Command arguments and raw stdout/stderr are not logged.' \
        'Private temporary stdout is capped at 64 KiB; forced termination may leave temporary files.' \
        'Exit 2 means a collector-specific warning, not necessarily a failed collection or portal outage.' \
        'No scheduler, native sysstat collection or retention is enabled.'
}

if (( $# == 1 )) && [[ "$1" == --help ]]; then usage; exit 0; fi
if (( $# < 6 )) || [[ "$5" != -- ]]; then usage >&2; exit 1; fi
role=$1
job=$2
storage_arg=$3
planned=$4
shift 5
job_settings "$role" "$job"
job_id="$role-$job"
planned_epoch=''
if [[ "$planned" != '-' ]]; then
    validate_timestamp "$planned"
    planned_epoch=$(date -u -d "$planned" '+%s')
    (( (planned_epoch - phase) % interval == 0 )) || fail 'PLANNED_UTC does not match this job cadence and phase.'
fi
for tool in gawk flock timeout nice head stat; do command -v "$tool" >/dev/null || fail 'A required operations tool is missing.'; done
started=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
started_epoch=$(date -u -d "$started" '+%s')
read -r started_uptime unused < /proc/uptime
IFS= read -r uuid < /proc/sys/kernel/random/uuid
run_id="$(date -u '+%s%N')-$uuid"
init_storage "$storage_arg" "$role"
state_dir="$storage_path/state/operations/jobs/$job_id"
history_file="$storage_path/data/operations/runs/$role/$job/${started:0:10}.tsv"
mkdir -p -- "$state_dir"
start_row=$(printf 'run-v1\tstart\t%s\t%s\t%s\t%s\t-\t%s\t%s\t-\tstarted\t-\t-\t-' \
    "$job_id" "$run_id" "$planned" "$started" "$interval" "$budget")
append_record "$history_file" "$start_row" || fail 'Cannot record the job start; command was not executed.'
finished_saved=0
owns_lock=0
work_dir=''
state_temp=''
summary='-'

finish_run() {
    local code=$1
    local outcome=$2
    local reason=$3
    local finished finished_epoch finished_uptime elapsed finish_row

    finished=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    finished_epoch=$(date -u -d "$finished" '+%s')
    read -r finished_uptime unused < /proc/uptime
    elapsed=$(gawk -v a="$started_uptime" -v b="$finished_uptime" 'BEGIN { printf "%.2f", b-a }')
    if (( finished_epoch < started_epoch )); then
        code=70
        outcome=failed
        reason=clock_change
    fi
    finish_row=$(printf 'run-v1\tfinish\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
        "$job_id" "$run_id" "$planned" "$started" "$finished" "$interval" "$budget" "$code" "$outcome" "$reason" "$elapsed" "$summary")
    append_record "$history_file" "$finish_row" || return 1
    finished_saved=1
    if (( owns_lock )); then rm -f -- "$state_dir/running.tsv"; fi
    printf 'job=%s planned=%s outcome=%s reason=%s exit_code=%s elapsed_s=%s\n' \
        "$job_id" "$planned" "$outcome" "$reason" "$code" "$elapsed"
    final_code=$code
}

on_exit() {
    local code=$?

    if (( ! finished_saved )); then
        if (( code == 0 )); then code=70; fi
        outcome=failed
        reason=wrapper_exit
        if (( code == 130 || code == 143 )); then outcome=interrupted; reason=signal; fi
        if ! finish_run "$code" "$outcome" "$reason"; then
            printf '%s\n' 'Cannot record the job finish; the start remains incomplete.' >&2
        fi
    fi
    if [[ -n "$state_temp" ]]; then rm -f -- "$state_temp"; fi
    if [[ -n "$work_dir" ]]; then rm -f -- "$work_dir/output"; rmdir -- "$work_dir"; fi
}

trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
exec {job_lock}>"$state_dir/lock"
if ! flock -n "$job_lock"; then
    finish_run 75 locked wrapper_lock
    exit "$final_code"
fi
owns_lock=1
state_temp=$(mktemp "$state_dir/.running.XXXXXX")
printf '%s\n' "$start_row" > "$state_temp"
mv -f -- "$state_temp" "$state_dir/running.tsv"
state_temp=''
if [[ "$planned" == '-' ]]; then
    finish_run 70 failed plan_unavailable
    exit "$final_code"
fi
if (( planned_epoch > started_epoch )); then
    finish_run 70 failed plan_future
    exit "$final_code"
fi

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/b24-run.XXXXXX")
set +e
timeout --kill-after=5s "${budget}s" nice -n 10 "$@" 2>/dev/null \
    | head -c 65537 > "$work_dir/output"
pipeline_status=("${PIPESTATUS[@]}")
set -e
collector_code=${pipeline_status[0]}
summary="collector_exit=$collector_code"
result=$collector_code
case "$collector_code" in
    0) outcome=ok; reason=none ;;
    2) outcome=warning; reason=collector_warning ;;
    75) outcome=locked; reason=collector_lock ;;
    124) outcome=timeout; reason=time_limit ;;
    *) outcome=failed; reason=collector_exit ;;
esac
if (( pipeline_status[1] != 0 )); then
    result=70
    outcome=failed
    reason=output_capture_failure
elif (( $(stat -Lc '%s' -- "$work_dir/output") > 65536 )); then
    result=70
    outcome=failed
    reason=output_limit
elif counters=$(gawk -f "$script_dir/parse-run-output.awk" "$work_dir/output"); then
    if [[ "$counters" != '-' ]]; then summary="$summary;$counters"; fi
else
    result=70
    outcome=failed
    reason=output_parse_failure
fi
finish_run "$result" "$outcome" "$reason"
exit "$final_code"
