#!/usr/bin/env bash
set +x
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/common.sh"
source_dir=$(cd -- "$script_dir/.." && pwd -P)

usage() {
    printf '%s\n' \
        'Usage: bash run-scheduled.sh [--timer] INSTANCE STORAGE_PATH [PLANNED_UTC]' \
        'INSTANCE is ROLE-JOB, e.g. portal-http or db-main-db-status.' \
        'With --timer, the slot is derived from the matching timer LastTriggerUSec, not worker start.' \
        'The trigger must agree with the service activation slot; ambiguous/advanced triggers are refused.' \
        'Timer mode requires B24_ROLE=portal or B24_ROLE=db-main matching the instance; other-role jobs are refused.' \
        'A missing/invalid timer trigger records a planning failure without sending collector requests.' \
        'Manual runs use the current aligned slot unless PLANNED_UTC is explicitly supplied.' \
        'B24_PORTAL_HOST is required for HTTPS Nginx status; certificates remain verified on loopback.' \
        'B24_MAX_BYTES defaults to 1048576. B24_EVENTS_FROM defaults to 2026-12-21T00:00:00Z; keep it fixed.' \
        'B24_PORTAL_TIMEZONE defaults to Europe/Moscow, B24_DB_TIMEZONE to UTC.' \
        'Optional paths: B24_HTTP_LOG, B24_NGINX_ERROR_LOG, B24_APACHE_ERROR_LOG, B24_PHP_ERROR_LOG,' \
        'B24_BITRIX_EXCEPTION_LOG, B24_DB_ERROR_LOG, B24_DB_SLOW_LOG, B24_AVAILABILITY_CONFIG, B24_MYSQL_DEFAULTS.' \
        'B24_AVAILABILITY_SOURCE_ID defaults to portal-v1; changed availability config requires a new source ID.' \
        'Prepared systemd units load overrides from /etc/bitrix24-sre/operations.conf.' \
        'No native sysstat collector, inventory schedule or report schedule is created by this command.'
}

if (( $# == 1 )) && [[ "$1" == --help ]]; then usage; exit 0; fi
from_timer=0
if [[ "${1:-}" == --timer ]]; then from_timer=1; shift; fi
if (( $# < 2 || $# > 3 )); then usage >&2; exit 1; fi
if (( from_timer && $# != 2 )); then fail 'Timer mode does not accept a manually supplied slot.'; fi
instance=$1
storage=$2
case "$instance" in
    portal-*) role=portal; job=${instance#portal-} ;;
    db-main-*) role=db-main; job=${instance#db-main-} ;;
    *) fail 'Expected a portal-* or db-main-* instance.' ;;
esac
job_settings "$role" "$job"
if (( from_timer )); then
    [[ "${B24_ROLE:-}" == "$role" ]] || fail 'B24_ROLE must explicitly match this server instance before timer execution.'
fi
planned=${3:-}
if [[ -z "$planned" ]]; then
    if (( from_timer )); then
        trigger=$(timeout --kill-after=1s 3s systemctl show "bitrix24-sre-$instance.timer" \
            --property=LastTriggerUSec --value 2>/dev/null) || trigger=''
        activation=$(timeout --kill-after=1s 3s systemctl show "bitrix24-sre@$instance.service" \
            --property=InactiveExitTimestamp --value 2>/dev/null) || activation=''
        trigger_epoch=''
        activation_epoch=''
        if [[ -n "$trigger" && "$trigger" != n/a ]]; then
            trigger_epoch=$(date -u -d "$trigger" '+%s' 2>/dev/null) || trigger_epoch=''
        fi
        if [[ -n "$activation" && "$activation" != n/a ]]; then
            activation_epoch=$(date -u -d "$activation" '+%s' 2>/dev/null) || activation_epoch=''
        fi
        planned='-'
        if [[ "$trigger_epoch" =~ ^[0-9]+$ && "$activation_epoch" =~ ^[0-9]+$ ]]; then
            planned_epoch=$(( trigger_epoch - (trigger_epoch - phase) % interval ))
            activation_slot=$(( activation_epoch - (activation_epoch - phase) % interval ))
            if (( planned_epoch == activation_slot )); then
                planned=$(date -u -d "@$planned_epoch" '+%Y-%m-%dT%H:%M:%SZ')
            fi
        fi
    else
        now=$(date -u '+%s')
        planned_epoch=$(( now - (now - phase) % interval ))
        planned=$(date -u -d "@$planned_epoch" '+%Y-%m-%dT%H:%M:%SZ')
    fi
fi

max_bytes=${B24_MAX_BYTES:-1048576}
events_from=${B24_EVENTS_FROM:-2026-12-21T00:00:00Z}
portal_timezone=${B24_PORTAL_TIMEZONE:-Europe/Moscow}
db_timezone=${B24_DB_TIMEZONE:-UTC}
case "$job" in
    availability)
        command=(bash "$source_dir/service/collect-availability.sh" "${B24_AVAILABILITY_SOURCE_ID:-portal-v1}" \
            "${B24_AVAILABILITY_CONFIG:-/etc/bitrix24-sre/availability.json}" "$storage" "$planned")
        ;;
    http)
        command=(bash "$source_dir/service/collect-http.sh" "${B24_HTTP_LOG:-/var/log/nginx/perfomance.log}" "$storage" "$max_bytes")
        ;;
    nginx-status)
        command=(bash "$source_dir/application/collect-web-status.sh" nginx portal-nginx-https-v1 \
            https://127.0.0.1/nginx-status "$storage" "${B24_PORTAL_HOST:-}")
        ;;
    apache-status)
        command=(bash "$source_dir/application/collect-web-status.sh" apache portal-apache-v1 \
            'http://127.0.0.1:8889/server-status?auto' "$storage")
        ;;
    nginx-error)
        command=(bash "$source_dir/application/collect-log.sh" nginx_error portal-nginx-error-v1 \
            "${B24_NGINX_ERROR_LOG:-/var/log/nginx/error.log}" "$storage" "$portal_timezone" "$max_bytes")
        ;;
    apache-error)
        command=(bash "$source_dir/application/collect-log.sh" apache_error portal-apache-error-v1 \
            "${B24_APACHE_ERROR_LOG:-/var/log/httpd/error_log}" "$storage" "$portal_timezone" "$max_bytes")
        ;;
    php-error)
        command=(bash "$source_dir/application/collect-log.sh" php_error portal-php-error-v1 \
            "${B24_PHP_ERROR_LOG:-/var/log/php/error.log}" "$storage" "$portal_timezone" "$max_bytes")
        ;;
    bitrix-exceptions)
        command=(bash "$source_dir/application/collect-log.sh" bitrix_exception portal-bitrix-exceptions-v1 \
            "${B24_BITRIX_EXCEPTION_LOG:-/var/log/php/exceptions.log}" "$storage" "$portal_timezone" "$max_bytes")
        ;;
    db-status)
        command=(bash "$source_dir/application/collect-db-status.sh" db-main-v1 "${B24_MYSQL_DEFAULTS:-/root/.my.cnf}" "$storage")
        ;;
    db-error)
        command=(bash "$source_dir/application/collect-log.sh" mysql_error db-main-error-v1 \
            "${B24_DB_ERROR_LOG:-/var/log/mysql/error.log}" "$storage" "$db_timezone" "$max_bytes")
        ;;
    db-slow)
        command=(bash "$source_dir/application/collect-log.sh" mysql_slow db-main-slow-v1 \
            "${B24_DB_SLOW_LOG:-/var/lib/mysql-files/slow.log}" "$storage" "$db_timezone" "$max_bytes")
        ;;
    filesystems)
        if [[ "$role" == portal ]]; then mounts=(/ /boot /home1 /home /upload); else mounts=(/ /boot /home /mysql); fi
        command=(bash "$source_dir/infrastructure/collect-filesystems.sh" "$role" "$storage" "${mounts[@]}")
        ;;
    events)
        command=(bash "$source_dir/infrastructure/collect-events.sh" "$role" "$storage" "$events_from" 100)
        ;;
    heartbeat)
        command=(bash "$script_dir/collect-heartbeat.sh" "$role" "$storage" "$planned")
        ;;
esac
exec bash "$script_dir/run-job.sh" "$role" "$job" "$storage" "$planned" -- "${command[@]}"
