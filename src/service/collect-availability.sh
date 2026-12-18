#!/usr/bin/env bash
set +x
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/availability-common.sh"

usage() {
    printf '%s\n' \
        'Usage: bash collect-availability.sh SOURCE_ID PRIVATE_CONFIG_JSON STORAGE_PATH PLANNED_UTC' \
        'PLANNED_UTC must be the intended minute start, YYYY-MM-DDTHH:MM:00Z. No scheduler is configured.' \
        'Config requires scenario_revision, max_start_delay_seconds, profile_auth_state (Unknown/Unavailable),' \
        'webhook_logging_confirmed=true, public{url,expected_status,match,value,timeout_seconds},' \
        'profile{url,expected_user_id,timeout_seconds}; optional ca_file selects an approved CA bundle.' \
        'public.match: body_contains (2xx) or location_prefix (3xx). profile URL must call /rest/USER/KEY/profile.json.' \
        'Both URLs must use HTTPS; certificates are verified, redirects/proxies/retries are disabled.' \
        'Confirm webhook masking in ALL relevant server logs before enabling profile calls; scripts cannot redact them.' \
        'Config must be owner-readable and private (0600/0400). Never pass webhook URLs as command arguments.' \
        'One result per probe/minute; repeated committed minutes do not send new requests. Config changes need a new SOURCE_ID.' \
        'Each response is capped at 64 KiB including headers. Timeouts (1-25s each) and lateness are explicit config values.' \
        'Exit: 0 both available/already saved, 2 saved Unavailable/Unknown, 75 lock held; other errors stop.'
}

if (( $# == 1 )) && [[ "$1" == --help ]]; then usage; exit 0; fi
if (( $# != 4 )); then usage >&2; exit 1; fi
source_id=$1
validate_source_id "$source_id"
planned=$4
validate_timestamp "$planned"
[[ "${planned:17:2}" == 00 ]] || fail 'PLANNED_UTC must be aligned to the start of a minute.'
planned_epoch=$(date -u -d "$planned" '+%s')
collector_started=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
collector_epoch=$(date -u -d "$collector_started" '+%s')
(( collector_epoch >= planned_epoch )) || fail 'The planned minute is in the future; no requests were sent.'
for tool in gawk jq curl; do command -v "$tool" >/dev/null || fail 'A required availability tool is missing.'; done
config_path=$(readlink -f -- "$2")
[[ -f "$config_path" && -r "$config_path" ]] || fail 'Cannot read the private configuration.'
mode=$(stat -Lc '%a' -- "$config_path")
(( (8#$mode & 077) == 0 && (8#$mode & 0400) != 0 )) || fail 'The configuration must be private and owner-readable (0600/0400).'
(( $(stat -Lc '%s' -- "$config_path") <= 16384 )) || fail 'Configuration exceeds 16 KiB.'
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/b24-availability.XXXXXX")
staging_dir=''
state_temp=''
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp -- "$config_path" "$work_dir/config.json"
config="$work_dir/config.json"
jq -e -f "$script_dir/validate-availability-config.jq" "$config" >/dev/null 2>&1 || fail 'Invalid availability configuration; see --help.'
revision=$(jq -r '.scenario_revision' "$config")
max_delay=$(jq -r '.max_start_delay_seconds' "$config")
auth_state=$(jq -r '.profile_auth_state' "$config")
ca_file=$(jq -r '.ca_file // ""' "$config")
[[ -z "$ca_file" || ( -f "$ca_file" && -r "$ca_file" ) ]] || fail 'Cannot read the configured CA bundle.'
config_digest=$(sha256sum -- "$config")
config_digest=${config_digest%% *}
mkdir -p -- "$3"
storage_path=$(cd -- "$3" && pwd -P)
data_dir="$storage_path/data/availability/$source_id"
state_dir="$storage_path/state/availability/$source_id"
mkdir -p -- "$data_dir" "$state_dir"
exec {lock_fd}>"$state_dir/lock"
flock -n "$lock_fd" || exit 75
descriptor="availability-v1:$config_digest"
if [[ -f "$state_dir/source" ]]; then
    saved=$(cat -- "$state_dir/source")
    [[ "$saved" == "$descriptor" ]] || fail 'SOURCE_ID is bound to another configuration; use a new ID for a changed scenario.'
else
    state_temp=$(mktemp "$state_dir/.source.XXXXXX")
    printf '%s\n' "$descriptor" > "$state_temp"
    mv -f -- "$state_temp" "$state_dir/source"
    state_temp=''
fi
batch_path="$data_dir/batch-$planned_epoch"
if [[ -e "$batch_path" ]]; then
    [[ -d "$batch_path" && -r "$batch_path/policy.tsv" && -r "$batch_path/public.tsv" && -r "$batch_path/profile.tsv" ]] \
        || fail 'The committed minute is missing metadata or results; do not delete state to retry.'
    printf 'source=%s planned=%s status=already_saved requests=0\n' "$source_id" "$planned"
    exit 0
fi
staging_dir=$(mktemp -d "$data_dir/.pending.XXXXXX")
unhealthy=0

probe() {
    local name=$1
    local actual finished state reason http_code curl_code duration timeout_seconds match_type expected_status parsed expected_user code response_code codes_valid
    local -a pipeline_status

    actual=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    state=Unknown
    reason=late_run
    http_code=000
    curl_code=0
    duration=0
    if (( collector_epoch - planned_epoch <= max_delay && $(date -u -d "$actual" '+%s') < planned_epoch + 60 )) \
        && [[ "$actual" > "$collector_started" || "$actual" == "$collector_started" ]]; then
        timeout_seconds=$(jq -r --arg name "$name" '.[$name].timeout_seconds' "$config")
        set +e
        jq -r --arg name "$name" '"url = " + (.[$name].url | @json), (if has("ca_file") then "cacert = " + (.ca_file | @json) else empty end)' "$config" \
            | curl --disable --config - --silent --noproxy '*' --proto '=https' --proto-redir '=https' \
                --connect-timeout "$timeout_seconds" --max-time "$timeout_seconds" --include \
                --write-out '%{stderr}%{http_code}\t%{time_total}\n' 2> "$work_dir/codes" \
            | head -c 65537 > "$work_dir/response"
        pipeline_status=("${PIPESTATUS[@]}")
        set -e
        curl_code=${pipeline_status[1]}
        codes_valid=0
        if IFS=$'\t' read -r response_code duration < "$work_dir/codes" \
            && [[ "$response_code" =~ ^[0-9]{3}$ && "$duration" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
            http_code=$response_code
            codes_valid=1
        else
            duration=0
        fi
        reason=collector_error
        if (( pipeline_status[0] != 0 || pipeline_status[2] != 0 || codes_valid == 0 )); then
            state=Unknown
        elif (( $(stat -Lc '%s' -- "$work_dir/response") > 65536 )); then
            reason=response_too_large
        elif (( curl_code != 0 )); then
            case "$curl_code" in
                6|7|18|28|35|51|52|55|56|60|80|92) state=Unavailable; reason=transport_error ;;
            esac
        elif ! gawk -v output_dir="$work_dir" -f "$script_dir/split-probe-response.awk" "$work_dir/response"; then
            reason=invalid_response
            state=Unavailable
        elif [[ "$name" == public ]]; then
            expected_status=$(jq -r '.public.expected_status' "$config")
            if [[ "$http_code" != "$expected_status" ]]; then
                state=Unavailable
                reason=http_mismatch
            else
                match_type=$(jq -r '.public.match' "$config")
                jq -j '.public.value' "$config" > "$work_dir/expected"
                if [[ "$match_type" == body_contains ]]; then
                    if grep -Fq -f "$work_dir/expected" "$work_dir/body"; then state=Available; reason=ok
                    else state=Unavailable; reason=body_mismatch; fi
                elif jq -e --rawfile expected "$work_dir/expected" --rawfile value "$work_dir/location" \
                    -n '$value | startswith($expected)' >/dev/null; then
                    state=Available
                    reason=ok
                else
                    state=Unavailable
                    reason=redirect_mismatch
                fi
            fi
        elif [[ "$http_code" == 401 || "$http_code" == 403 ]]; then
            state=$auth_state
            reason=auth_error
        elif [[ "$http_code" != 200 ]]; then
            state=Unavailable
            reason=http_mismatch
        else
            expected_user=$(jq -r '.profile.expected_user_id' "$config")
            code=0
            parsed=$(jq -er --arg expected "$expected_user" --arg auth "$auth_state" '
                if type != "object" then "Unavailable\tinvalid_response"
                elif .error? != null then
                    .error as $error
                    | if ($error | type) == "string" and (["INVALID_CREDENTIALS", "NO_AUTH_FOUND", "WRONG_AUTH_TYPE", "INVALID_TOKEN", "expired_token", "insufficient_scope", "ACCESS_DENIED", "ERROR_OAUTH"] | index($error)) != null then $auth + "\tauth_error"
                    else "Unavailable\tapi_error" end
                elif (.result | type) != "object" then "Unavailable\tinvalid_response"
                elif (.result.ID | tostring) != $expected then "Unknown\tuser_mismatch"
                else "Available\tok" end' "$work_dir/body" 2>/dev/null) || code=$?
            if (( code != 0 )); then
                state=Unavailable
                reason=invalid_response
            else
                IFS=$'\t' read -r state reason <<< "$parsed"
            fi
        fi
    fi
    finished=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    if [[ "$actual" < "$collector_started" || "$finished" < "$actual" ]]; then
        state=Unknown
        reason=clock_error
    elif (( $(date -u -d "$finished" '+%s') >= planned_epoch + 60 )); then
        state=Unknown
        reason=late_finish
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$planned" "$actual" "$finished" "$source_id" "$name" "$state" "$reason" "$http_code" "$curl_code" "$duration" \
        > "$staging_dir/$name.tsv"
    printf 'source=%s probe=%s planned=%s state=%s reason=%s\n' "$source_id" "$name" "$planned" "$state" "$reason"
    [[ "$state" == Available ]] || unhealthy=$(( unhealthy + 1 ))
}

probe public
probe profile
printf '1\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$source_id" "$revision" "$config_digest" \
    "$max_delay" "$auth_state" "$planned" "$collector_started" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" > "$staging_dir/policy.tsv"
mv -T -- "$staging_dir" "$batch_path"
staging_dir=''
(( unhealthy == 0 )) || exit 2
