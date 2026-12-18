#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/common.sh"

usage() {
    printf '%s\n' \
        'Usage: bash collect-web-status.sh nginx|apache SOURCE_ID URL STORAGE_PATH [HOST_HEADER [MAX_WORKERS]]' \
        'URL must use HTTP or HTTPS on 127.0.0.1 or [::1]; Apache needs /server-status?auto.' \
        'No redirects, proxies, authentication or endpoint configuration changes are made.' \
        'HOST_HEADER optionally selects a virtual host. It must be a hostname, optionally with a port.' \
        'HTTPS requires HOST_HEADER for TLS/SNI; connections stay on loopback and certificates are verified.' \
        'Use - for an omitted HOST_HEADER. MAX_WORKERS is an optional verified Apache MaxRequestWorkers.' \
        'Apache BusyWorkers/IdleWorkers are saved; their sum is NOT MaxRequestWorkers.' \
        'Exit: 0 saved status, 2 saved read failure, 75 lock held. GNU awk is required.'
}

if (( $# == 1 )) && [[ "$1" == '--help' ]]; then
    usage
    exit 0
fi

if (( $# < 4 || $# > 6 )); then
    usage >&2
    exit 1
fi

kind=$1
source_id=$2
url=$3
host_header=${5:-}
max_workers=${6:-}
[[ "$host_header" != '-' ]] || host_header=''
[[ "$kind" == nginx || "$kind" == apache ]] || fail 'Expected nginx or apache.'
validate_source_id "$source_id"
[[ "$url" =~ ^(https?)://(127\.0\.0\.1|\[::1\])(:([0-9]{1,5}))?/[A-Za-z0-9_./-]*(\?auto)?$ ]] \
    || fail 'Only a loopback HTTP or HTTPS status URL is allowed.'
scheme=${BASH_REMATCH[1]}
loopback_address=${BASH_REMATCH[2]}
port=${BASH_REMATCH[4]:-}
if [[ -z "$port" ]]; then
    if [[ "$scheme" == https ]]; then port=443; else port=80; fi
fi
(( 10#$port > 0 && 10#$port <= 65535 )) || fail 'Invalid port.'
port=$(( 10#$port ))
[[ -z "$host_header" || "$host_header" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]{1,5})?$ ]] \
    || fail 'Invalid HOST_HEADER.'
[[ "$scheme" != https || -n "$host_header" ]] \
    || fail 'HTTPS requires HOST_HEADER for TLS certificate verification and SNI.'
if [[ -n "$max_workers" ]]; then
    [[ "$kind" == apache && "$max_workers" =~ ^[1-9][0-9]{0,6}$ ]] || fail 'MAX_WORKERS must be a positive Apache worker limit.'
fi
command -v gawk >/dev/null || fail 'GNU awk is required.'
mkdir -p -- "$4"
storage_path=$(cd -- "$4" && pwd -P)
data_dir="$storage_path/data/application/status/$source_id"
state_dir="$storage_path/state/application/status/$source_id"
mkdir -p -- "$data_dir" "$state_dir"
exec {lock_fd}>"$state_dir/lock"
flock -n "$lock_fd" || exit 75
staging_dir=''
state_temp=''
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/b24-web-status.XXXXXX")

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
bind_source "$(printf '%s\t%s\t%s' "$kind" "$url" "${host_header:--}")"
staging_dir=$(mktemp -d "$data_dir/.pending.XXXXXX")
: > "$staging_dir/metrics.tsv"
timestamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
started=$(date -u '+%s%N')
curl_args=(--disable --silent --noproxy '*' --proto "=$scheme" --connect-timeout 3 --max-time 8 --write-out '%{stderr}%{http_code}')
[[ -z "$host_header" ]] || curl_args+=(--header "Host: $host_header")
request_url=$url
if [[ "$scheme" == https ]]; then
    tls_hostname=${host_header%%:*}
    request_path=${url#*://}
    request_path=/${request_path#*/}
    request_url="https://$tls_hostname:$port$request_path"
    curl_args+=(--resolve "$tls_hostname:$port:$loopback_address")
fi
set +e
curl "${curl_args[@]}" -- "$request_url" 2> "$work_dir/http-code" | head -c 65537 > "$work_dir/response"
pipeline_status=("${PIPESTATUS[@]}")
set -e
result_code=${pipeline_status[0]}
(( pipeline_status[1] == 0 )) || fail 'Cannot save the bounded status response.'
finished=$(date -u '+%s%N')
elapsed=$(gawk -v a="$started" -v b="$finished" 'BEGIN { printf "%.6f", b >= a ? (b - a) / 1000000000 : 0 }')
outcome=error
reason=transport_error
http_code=$(cat -- "$work_dir/http-code")

if (( $(stat -Lc '%s' -- "$work_dir/response") > 65536 )); then
    reason=response_too_large
elif (( result_code == 0 )); then
    if [[ "$http_code" != 200 ]]; then
        reason=http_error
        if [[ "$http_code" =~ ^[0-9]{3}$ ]]; then
            result_code=$(( 10#$http_code ))
        fi
    elif gawk -v kind="$kind" -v max_workers="$max_workers" -f "$script_dir/parse-web-status.awk" \
        "$work_dir/response" > "$staging_dir/metrics.tsv"; then
        outcome=ok
        reason=none
    else
        reason=invalid_response
        : > "$staging_dir/metrics.tsv"
    fi
fi

publish_snapshot
[[ "$outcome" == ok ]] || exit 2
