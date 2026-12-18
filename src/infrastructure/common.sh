#!/usr/bin/env bash

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

validate_source_id() {
    [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] \
        || fail 'SOURCE_ID must contain 1-64 lowercase letters, digits, underscores or hyphens.'
}

validate_timestamp() {
    local normalized

    [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ && "${1:0:4}" != 0000 ]] \
        || fail 'Expected YYYY-MM-DDTHH:MM:SSZ.'
    normalized=$(date -u -d "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) || fail 'Invalid UTC timestamp.'
    [[ "$normalized" == "$1" ]] || fail 'Invalid UTC timestamp.'
}

select_period() {
    if (( $# == 2 )); then
        start_utc=$1
        end_utc=$2
        validate_timestamp "$start_utc"
        validate_timestamp "$end_utc"
        start_epoch=$(date -u -d "$start_utc" '+%s')
        end_epoch=$(date -u -d "$end_utc" '+%s')
    else
        case "${1:-1h}" in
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
}

cleanup() {
    if [[ -n "${work_dir:-}" && -d "$work_dir" ]]; then rm -rf -- "$work_dir"; fi
    if [[ -n "${staging_dir:-}" && -d "$staging_dir" ]]; then rm -rf -- "$staging_dir"; fi
    if [[ -n "${state_temp:-}" && -f "$state_temp" ]]; then rm -f -- "$state_temp"; fi
}

init_storage() {
    kind=$1
    source_id=$2
    validate_source_id "$source_id"
    mkdir -p -- "$3"
    storage_path=$(cd -- "$3" && pwd -P)
    data_dir="$storage_path/data/infrastructure/$kind/$source_id"
    state_dir="$storage_path/state/infrastructure/$kind/$source_id"
    mkdir -p -- "$data_dir" "$state_dir"
    exec {lock_fd}>"$state_dir/lock"
    flock -n "$lock_fd" || exit 75
    work_dir=''
    staging_dir=''
    state_temp=''
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    IFS= read -r machine_id < /etc/machine-id
    [[ "$machine_id" =~ ^[0-9a-f]{32}$ ]] || fail 'Cannot identify the local machine.'
}

bind_source() {
    local descriptor=$1
    local saved

    if [[ -f "$state_dir/source" ]]; then
        saved=$(cat -- "$state_dir/source")
        [[ "$saved" == "$descriptor" ]] || fail 'SOURCE_ID is bound to another machine or configuration.'
    else
        state_temp=$(mktemp "$state_dir/.source.XXXXXX")
        printf '%s\n' "$descriptor" > "$state_temp"
        mv -f -- "$state_temp" "$state_dir/source"
        state_temp=''
    fi
}

start_snapshot() {
    timestamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    started=$(date -u '+%s%N')
    staging_dir=$(mktemp -d "$data_dir/.pending.XXXXXX")
    work_dir=$(mktemp -d "${TMPDIR:-/tmp}/b24-infrastructure.XXXXXX")
    : > "$staging_dir/records.tsv"
    outcome=ok
    reason=none
    result_code=0
}

publish_snapshot() {
    local rows finished elapsed target

    rows=$(gawk 'END { printf "%.0f", NR }' "$staging_dir/records.tsv")
    finished=$(date -u '+%s%N')
    elapsed=$(gawk -v a="$started" -v b="$finished" 'BEGIN { printf "%.6f", b >= a ? (b - a) / 1000000000 : 0 }')
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$timestamp" "$source_id" "$kind" "$outcome" "$reason" "$result_code" "$elapsed" "$rows" \
        > "$staging_dir/snapshot.tsv"
    target=${batch_target:-"$data_dir/batch-$started-${staging_dir##*.pending.}"}
    [[ ! -e "$target" ]] || fail 'The target batch already exists.'
    mv -T -- "$staging_dir" "$target"
    staging_dir=''
    printf 'source=%s kind=%s status=%s rows=%s timestamp=%s\n' "$source_id" "$kind" "$outcome" "$rows" "$timestamp"
}
