#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/common.sh"

usage() {
    printf '%s\n' \
        'Usage: bash collect-db-status.sh SOURCE_ID MYSQL_DEFAULTS_FILE STORAGE_PATH' \
        'Targets MySQL/Percona 8.0. The defaults file selects the MAIN database server.' \
        'Use a dedicated monitoring account. Credentials must be in a private readable file (0600/0400).' \
        'One connection, SHOW GLOBAL STATUS and SHOW GLOBAL VARIABLES only; no business tables.' \
        'The command does not create accounts, change grants or enable database logging.' \
        'Exit: 0 saved status, 2 saved read failure, 75 lock held. Requires mysql and GNU awk.'
}

if (( $# == 1 )) && [[ "$1" == '--help' ]]; then
    usage
    exit 0
fi

if (( $# != 3 )); then
    usage >&2
    exit 1
fi

source_id=$1
kind=mysql
validate_source_id "$source_id"
defaults_file=$(readlink -f -- "$2")
[[ -f "$defaults_file" && -r "$defaults_file" ]] || fail 'Cannot read MYSQL_DEFAULTS_FILE.'
mode=$(stat -Lc '%a' -- "$defaults_file")
(( (8#$mode & 077) == 0 && (8#$mode & 0400) != 0 )) \
    || fail 'MYSQL_DEFAULTS_FILE must grant owner read access and no group or other access.'
command -v mysql >/dev/null || fail 'The mysql client is required.'
command -v gawk >/dev/null || fail 'GNU awk is required.'
mkdir -p -- "$3"
storage_path=$(cd -- "$3" && pwd -P)
data_dir="$storage_path/data/application/status/$source_id"
state_dir="$storage_path/state/application/status/$source_id"
mkdir -p -- "$data_dir" "$state_dir"
exec {lock_fd}>"$state_dir/lock"
flock -n "$lock_fd" || exit 75
staging_dir=''
state_temp=''
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/b24-db-status.XXXXXX")

cleanup() {
    rm -rf -- "$work_dir"

    if [[ -n "$staging_dir" && -d "$staging_dir" ]]; then
        rm -f -- "$staging_dir"/*.tsv
        rmdir -- "$staging_dir"
    fi

    if [[ -n "$state_temp" && -f "$state_temp" ]]; then
        rm -f -- "$state_temp"
    fi
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
bind_source "$(printf '%s\t%s' "$kind" "$defaults_file")"
staging_dir=$(mktemp -d "$data_dir/.pending.XXXXXX")
: > "$staging_dir/metrics.tsv"
timestamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
started=$(date -u '+%s%N')
query="SHOW GLOBAL STATUS WHERE Variable_name IN ('Uptime','Threads_connected','Threads_running','Questions','Queries','Connections','Aborted_connects','Aborted_clients','Connection_errors_max_connections','Slow_queries','Innodb_row_lock_current_waits','Innodb_row_lock_waits','Innodb_row_lock_time','Bytes_received','Bytes_sent'); SHOW GLOBAL VARIABLES WHERE Variable_name IN ('max_connections','server_uuid');"
set +e
timeout --kill-after=2s 12s env -u MYSQL_PWD -u MYSQL_HOST -u MYSQL_TCP_PORT -u MYSQL_UNIX_PORT \
    MYSQL_HISTFILE=/dev/null MYSQL_TEST_LOGIN_FILE="$work_dir/no-login.cnf" \
    mysql --defaults-file="$defaults_file" --batch --raw --skip-column-names --connect-timeout=4 --skip-reconnect \
        --execute="$query" 2>/dev/null | head -c 65537 > "$work_dir/response"
pipeline_status=("${PIPESTATUS[@]}")
set -e
result_code=${pipeline_status[0]}
(( pipeline_status[1] == 0 )) || fail 'Cannot save the bounded database response.'
finished=$(date -u '+%s%N')
elapsed=$(gawk -v a="$started" -v b="$finished" 'BEGIN { printf "%.6f", b >= a ? (b - a) / 1000000000 : 0 }')
outcome=error
reason=mysql_error

if (( $(stat -Lc '%s' -- "$work_dir/response") > 65536 )); then
    reason=response_too_large
elif (( result_code == 0 )); then
    if gawk -f "$script_dir/parse-db-status.awk" "$work_dir/response" > "$staging_dir/metrics.tsv"; then
        outcome=ok
        reason=none
    else
        reason=invalid_response
        : > "$staging_dir/metrics.tsv"
    fi
fi

publish_snapshot
[[ "$outcome" == ok ]] || exit 2
