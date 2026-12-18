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

    [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
        || fail 'Expected YYYY-MM-DDTHH:MM:SSZ.'
    normalized=$(date -u -d "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) \
        || fail 'Invalid UTC timestamp.'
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

bind_source() {
    local descriptor=$1
    local saved_descriptor

    if [[ -f "$state_dir/source" ]]; then
        saved_descriptor=$(cat -- "$state_dir/source")
        [[ "$saved_descriptor" == "$descriptor" ]] \
            || fail 'SOURCE_ID is already bound to a different source or configuration.'
    else
        state_temp=$(mktemp "$state_dir/.source.XXXXXX")
        printf '%s\n' "$descriptor" > "$state_temp"
        mv -f -- "$state_temp" "$state_dir/source"
        state_temp=''
    fi
}

publish_snapshot() {
    local target

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$timestamp" "$source_id" "$kind" "$outcome" "$reason" "$result_code" "$elapsed" \
        > "$staging_dir/snapshot.tsv"
    target="$data_dir/batch-$started-${staging_dir##*.pending.}"
    mv -T -- "$staging_dir" "$target"
    staging_dir=''
    printf 'source=%s kind=%s status=%s reason=%s timestamp=%s\n' \
        "$source_id" "$kind" "$outcome" "$reason" "$timestamp"
}
