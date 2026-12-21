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
        'Usage: bash collect-heartbeat.sh ROLE STORAGE_PATH PLANNED_UTC' \
        'Writes a local heartbeat and observations of native sysstat file mtime/timer state.' \
        'PLANNED_UTC uses the heartbeat cadence: every minute at second 50 UTC.' \
        'Does not read native measurements, start collectors, enable timers or change retention.' \
        'A native file mtime is not a measurement timestamp or proof of complete collection.'
}

if (( $# == 1 )) && [[ "$1" == --help ]]; then usage; exit 0; fi
if (( $# != 3 )); then usage >&2; exit 1; fi
role=$1
planned=$3
job_settings "$role" heartbeat
validate_timestamp "$planned"
planned_epoch=$(date -u -d "$planned" '+%s')
(( (planned_epoch - phase) % interval == 0 )) || fail 'Invalid heartbeat slot.'
for tool in gawk flock find timeout; do command -v "$tool" >/dev/null || fail 'A required heartbeat tool is missing.'; done
init_storage "$2" "$role"
actual=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
(( $(date -u -d "$actual" '+%s') >= planned_epoch )) || fail 'The heartbeat slot is in the future.'
native_state=unregistered
native_mtime='-'
timer_state=unknown
native_source="$storage_path/data/infrastructure/sysstat/$role/source.tsv"
if [[ -r "$native_source" ]]; then
    native_state=unreadable
    if IFS=$'\t' read -r version saved_machine sa_dir extra < "$native_source" \
        && [[ "$version" == sysstat-v1 && "$saved_machine" == "$machine_id" && "$sa_dir" == /* \
        && -z "$extra" && -d "$sa_dir" && -r "$sa_dir" && -x "$sa_dir" ]]; then
        if native_epoch=$(timeout --kill-after=1s 3s find "$sa_dir" -maxdepth 1 \
            -regextype posix-extended -type f -size +0c -regex '.*/sa([0-9]{2}|[0-9]{8})' -printf '%T@\n' 2>/dev/null \
            | gawk 'BEGIN { newest=-1 } $1>newest { newest=$1 } END { if (newest<0) print "-"; else printf "%.0f\n", int(newest) }'); then
            native_state=empty
            if [[ "$native_epoch" != '-' ]]; then
                if native_mtime=$(date -u -d "@$native_epoch" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) \
                    && [[ "$native_mtime" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
                    native_state=observed
                else
                    native_state=unreadable
                    native_mtime='-'
                fi
            fi
        fi
    fi
fi
if command -v systemctl >/dev/null; then
    observed_timer=$(timeout --kill-after=1s 3s systemctl show sysstat-collect.timer --property=ActiveState --value 2>/dev/null) || observed_timer=''
    case "$observed_timer" in
        active|inactive|failed|activating|deactivating|reloading) timer_state=$observed_timer ;;
    esac
fi
actual=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
(( $(date -u -d "$actual" '+%s') >= planned_epoch )) || fail 'The clock moved before the planned heartbeat slot.'
row=$(printf 'heartbeat-v1\t%s\t%s\t%s\t%s\t%s\t%s' \
    "$role" "$planned" "$actual" "$native_state" "$native_mtime" "$timer_state")
append_record "$storage_path/data/operations/heartbeat/$role/${actual:0:10}.tsv" "$row" \
    || fail 'Cannot save the heartbeat.'
printf 'source=%s kind=heartbeat status=ok rows=1\n' "$role"
