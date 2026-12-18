#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/availability-common.sh"

usage() {
    printf '%s\n' \
        'Usage: bash report-availability.sh STORAGE_PATH [1h|24h|7d|30d]' \
        '       bash report-availability.sh STORAGE_PATH START_UTC END_UTC' \
        'Reads saved availability data only; no requests, configuration reads, credentials or state changes.' \
        'Each on-time probe represents its planned UTC minute, clipped to the period. Public/profile stay separate.' \
        'Missing/late/conflicting/malformed slots are Unknown; results completed after END are not used.' \
        'Prints observed availability, observation coverage, whole-period bounds and a run-length timeline.' \
        'Does not claim full SSO/CRM availability or establish a monthly SLO. GNU awk is required.' \
        'Exit: 0 report generated, 2 malformed/conflicting saved results counted as Unknown; other errors stop.'
}

if (( $# == 1 )) && [[ "$1" == --help ]]; then usage; exit 0; fi
if (( $# < 1 || $# > 3 )); then usage >&2; exit 1; fi
command -v gawk >/dev/null || fail 'GNU awk is required.'
storage_path=$(readlink -f -- "$1")
shift
select_period "$@"
first_slot=$(( (start_epoch / 60 - (start_epoch % 60 < 0)) * 60 ))
root="$storage_path/data/availability"
[[ -d "$root" && -r "$root" && -x "$root" ]] || fail 'Cannot read availability data.'
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/b24-availability-report.XXXXXX")
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
: > "$work_dir/input.tsv"
shopt -s nullglob

stream_result() {
    local plain=$1

    [[ ! -e "$plain" || ! -e "$plain.gz" ]] || fail 'Plain and compressed results both exist; refusing ambiguous input.'
    if [[ -f "$plain.gz" && -r "$plain.gz" ]]; then gzip -cd -- "$plain.gz"
    elif [[ -f "$plain" && -r "$plain" ]]; then cat -- "$plain"
    else fail 'A committed minute is missing a readable probe result.'; fi
}

for source_dir in "$root"/*; do
    [[ -d "$source_dir" ]] || continue
    source_id=${source_dir##*/}
    validate_source_id "$source_id"
    printf 'S\t-\t%s\n' "$source_id" >> "$work_dir/input.tsv"
    scenario=''
    find "$source_dir" -mindepth 1 -maxdepth 1 -type d -name 'batch-*' -print0 > "$work_dir/batches.list"

    while IFS= read -r -d '' batch_path; do
        name=${batch_path##*/}
        [[ "$name" =~ ^batch-(-?[0-9]{1,12})$ ]] || fail 'Invalid committed minute name.'
        slot=${BASH_REMATCH[1]}
        (( slot >= first_slot && slot < end_epoch )) || continue
        [[ -r "$batch_path/policy.tsv" ]] || fail 'A committed minute is missing policy metadata.'
        mapfile -t metadata < "$batch_path/policy.tsv"
        (( ${#metadata[@]} == 1 )) || fail 'Invalid policy metadata length.'
        extra=''
        IFS=$'\t' read -r version saved_source revision digest max_delay auth_state planned collector_started batch_finished extra <<< "${metadata[0]}"
        [[ "$version" == 1 && "$saved_source" == "$source_id" && -z "$extra" ]] || fail 'Invalid availability source metadata.'
        [[ "$revision" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ && "$digest" =~ ^[0-9a-f]{64}$ ]] || fail 'Invalid scenario metadata.'
        [[ "$max_delay" =~ ^(0|[1-9][0-9]?)$ && "$auth_state" =~ ^(Unknown|Unavailable)$ ]] \
            && (( max_delay < 60 )) || fail 'Invalid slot policy.'
        validate_timestamp "$planned"
        validate_timestamp "$collector_started"
        validate_timestamp "$batch_finished"
        [[ "${planned:17:2}" == 00 ]] && (( $(date -u -d "$planned" '+%s') == slot )) || fail 'Planned minute does not match its directory.'
        current_scenario="$revision:$digest:$max_delay:$auth_state"
        [[ -z "$scenario" || "$scenario" == "$current_scenario" ]] || fail 'One SOURCE_ID contains incompatible scenario policies.'
        scenario=$current_scenario

        for probe in public profile; do
            stream_result "$batch_path/$probe.tsv" | gawk -v source_id="$source_id" -v probe="$probe" \
                -v planned="$planned" -v collector_started="$collector_started" -v max_delay="$max_delay" \
                -v auth_state="$auth_state" -f "$script_dir/normalize-availability.awk" >> "$work_dir/input.tsv"
        done
    done < "$work_dir/batches.list"
    if [[ -n "$scenario" ]]; then
        printf 'P\t-\t%s\t%s\t%s\t%s\n' "$source_id" "$revision" "$max_delay" "$auth_state" >> "$work_dir/input.tsv"
    fi
done

gawk -v start_epoch="$start_epoch" -v end_epoch="$end_epoch" -v start_utc="$start_utc" -v end_utc="$end_utc" \
    -v first_slot="$first_slot" -f "$script_dir/summarize-availability.awk" "$work_dir/input.tsv"
