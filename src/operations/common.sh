#!/usr/bin/env bash

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

validate_role() {
    [[ "$1" == portal || "$1" == db-main ]] || fail 'Expected role portal or db-main.'
}

validate_timestamp() {
    local normalized

    [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
        || fail 'Expected a UTC timestamp, YYYY-MM-DDTHH:MM:SSZ.'
    normalized=$(date -u -d "$1" '+%Y-%m-%dT%H:%M:%SZ') || fail 'Invalid UTC timestamp.'
    [[ "$normalized" == "$1" && "${1:0:4}" != 0000 ]] || fail 'Invalid UTC timestamp.'
}

job_names() {
    validate_role "$1"
    if [[ "$1" == portal ]]; then
        printf '%s\n' availability http nginx-status apache-status nginx-error apache-error php-error bitrix-exceptions events filesystems heartbeat
    else
        printf '%s\n' db-status db-error db-slow events filesystems heartbeat
    fi
}

job_settings() {
    validate_role "$1"
    interval=60
    budget=45

    case "$1:$2" in
        portal:availability) phase=0; budget=65 ;;
        portal:http) phase=10 ;;
        portal:nginx-status) phase=5; budget=20 ;;
        portal:apache-status) phase=8; budget=20 ;;
        portal:nginx-error) phase=15 ;;
        portal:apache-error) phase=20 ;;
        portal:php-error) phase=25 ;;
        portal:bitrix-exceptions) phase=30 ;;
        db-main:db-status) phase=5; budget=20 ;;
        db-main:db-error) phase=15 ;;
        db-main:db-slow) phase=25 ;;
        portal:events|db-main:events) phase=35; budget=30 ;;
        portal:filesystems|db-main:filesystems) interval=300; phase=40; budget=120 ;;
        portal:heartbeat|db-main:heartbeat) phase=50; budget=15 ;;
        *) fail 'The requested job does not belong to this server role.' ;;
    esac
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

    (( start_epoch < end_epoch )) || fail 'START must be before END.'
    period_seconds=$(( end_epoch - start_epoch ))
}

init_storage() {
    local binding saved temporary binding_fd existing

    validate_role "$2"
    mkdir -p -- "$1"
    storage_path=$(cd -- "$1" && pwd -P)
    mkdir -p -- "$storage_path/state/operations" "$storage_path/data/operations"
    IFS= read -r machine_id < /etc/machine-id
    [[ "$machine_id" =~ ^[0-9a-f]{32}$ ]] || fail 'Cannot identify the local machine.'
    binding="operations-v1:$machine_id:$2"
    exec {binding_fd}>"$storage_path/state/operations/source.lock"
    flock -w 5 "$binding_fd" || fail 'Cannot lock the operations source binding.'

    if [[ -f "$storage_path/state/operations/source" ]]; then
        saved=$(cat -- "$storage_path/state/operations/source")
        [[ "$saved" == "$binding" ]] || fail 'Operations storage belongs to another machine or role.'
    else
        existing=$(find "$storage_path/data/operations" -type f -print -quit)
        [[ -z "$existing" ]] || fail 'Operations source binding is missing; preserve existing history and state.'
        temporary=$(mktemp "$storage_path/state/operations/.source.XXXXXX")
        printf '%s\n' "$binding" > "$temporary"
        mv -f -- "$temporary" "$storage_path/state/operations/source"
    fi

    flock -u "$binding_fd"
    exec {binding_fd}>&-
}

append_record() {
    local file=$1
    local row=$2
    local append_fd result=0

    mkdir -p -- "$(dirname -- "$file")"
    exec {append_fd}>>"$file" || return 1
    if ! flock -w 5 "$append_fd"; then
        exec {append_fd}>&-
        return 1
    fi
    printf '%s\n' "$row" >&"$append_fd" || result=$?
    flock -u "$append_fd" || result=1
    exec {append_fd}>&-
    return "$result"
}

stream_history() {
    local file=$1
    local read_fd result=0

    if [[ "$file" == *.gz ]]; then
        [[ ! -e "${file%.gz}" ]] || fail 'Both plain and compressed operations history exist.'
        gzip -cd -- "$file"
        return
    fi
    [[ ! -e "$file.gz" ]] || fail 'Both plain and compressed operations history exist.'
    exec {read_fd}<"$file" || return 1
    if ! flock -s -w 5 "$read_fd"; then
        exec {read_fd}<&-
        return 1
    fi
    cat <&"$read_fd" || result=$?
    flock -u "$read_fd" || result=1
    exec {read_fd}<&-
    return "$result"
}
