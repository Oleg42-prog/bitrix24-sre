#!/usr/bin/env bash

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

validate_source_id() {
    [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] || fail 'Invalid SOURCE_ID: use 1-64 lowercase letters, digits, underscores or hyphens.'
}

validate_timestamp() {
    local normalized

    [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ && "${1:0:4}" != 0000 ]] || fail 'Expected YYYY-MM-DDTHH:MM:SSZ.'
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
