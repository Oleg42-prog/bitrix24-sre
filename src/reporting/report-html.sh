#!/usr/bin/env bash
set +x
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source_dir=$(cd -- "$script_dir/.." && pwd -P)
source "$source_dir/infrastructure/common.sh"

usage() {
    printf '%s\n' \
        'Usage: bash report-html.sh ROLE STORAGE_PATH OUTPUT_HTML [1h|24h|7d|30d]' \
        '       bash report-html.sh ROLE STORAGE_PATH OUTPUT_HTML START_UTC END_UTC' \
        'ROLE: portal or db-main. Default period: 1h. Exact dates are UTC.' \
        'Creates a standalone Russian HTML report with embedded SVG charts.' \
        'Reads saved batches and registered native sysstat only; no live probes or SQL.' \
        'The output must be a new file outside STORAGE_PATH; existing files are not overwritten.' \
        'Requires Bash, GNU awk, jq and standard GNU utilities; native history requires sadf.' \
        'No Python, gnuplot, browser installation, web server or internet is needed.' \
        'Exit 0: generated; 2: generated with input-quality warnings; other: generation failed.'
}

if (( $# == 1 )) && [[ "$1" == --help ]]; then usage; exit 0; fi
if (( $# < 3 || $# > 5 )); then usage >&2; exit 1; fi
role=$1
case "$role" in portal|db-main) ;; *) fail 'Expected role portal or db-main.' ;; esac
storage_path=$(readlink -e -- "$2") || fail 'Storage does not exist.'
[[ -d "$storage_path/data" ]] || fail 'Cannot read saved data.'
if [[ -f "$storage_path/state/operations/source" ]]; then
    IFS= read -r binding < "$storage_path/state/operations/source"
    [[ "$binding" =~ ^operations-v1:[0-9a-f]{32}:$role$ ]] || fail 'The storage binding does not match ROLE.'
fi
output=$(readlink -m -- "$3")
[[ ! -e "$output" && ! -L "$output" && -d "$(dirname -- "$output")" ]] \
    || fail 'Output must be a new file in an existing directory.'
[[ "$output" != "$storage_path" && "$output" != "$storage_path/"* ]] \
    || fail 'Save the HTML outside monitoring storage.'
shift 3
select_period "$@"
(( period_seconds <= 2678400 )) || fail 'Choose a period no longer than 31 days.'
for tool in gawk jq sort find gzip timeout stat head; do
    command -v "$tool" >/dev/null || fail "A required tool is missing: $tool"
done
for file in summarize-html.awk report-template.html; do
    [[ -r "$script_dir/$file" ]] || fail 'HTML reporting files are incomplete.'
done
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/b24-html.XXXXXX")
output_temp=''
cleanup_html() {
    if [[ -n "$output_temp" ]]; then rm -f -- "$output_temp"; fi
    if [[ -n "$work_dir" ]]; then rm -rf -- "$work_dir"; fi
}
trap cleanup_html EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
: > "$work_dir/input.tsv"
: > "$work_dir/http.tsv"
shopt -s nullglob

stream_file() {
    local path=$1
    [[ ! -e "$path" || ! -e "$path.gz" ]] || fail 'Plain/gzip duplicates found; refusing double counting.'
    if [[ -f "$path.gz" && -r "$path.gz" ]]; then
        gzip -cd -- "$path.gz"
    elif [[ -f "$path" && -r "$path" ]]; then
        cat -- "$path"
    else
        fail 'A committed batch is missing a readable file.'
    fi
}

batch_list() {
    find "$1" -mindepth 1 -maxdepth 1 -type d -name 'batch-*' -print0 > "$work_dir/batches.list"
}

stream_http() {
    stream_file "$1" | gawk -v mode=http -v start_utc="$start_utc" -v end_utc="$end_utc" \
        -v quality_file="$work_dir/input.tsv" -f "$script_dir/summarize-html.awk" >> "$work_dir/http.tsv"
}

count_gaps() {
    if [[ -e "$1" ]]; then gawk 'END { print NR+0 }' "$1"; else printf '0\n'; fi
}

if [[ "$role" == portal && -d "$storage_path/data/http" ]]; then
    batch_list "$storage_path/data/http"
    while IFS= read -r -d '' batch; do
        extra=''
        IFS=$'\t' read -r bytes records accepted rejected last extra < "$batch/stats.tsv"
        for value in "$bytes" "$records" "$accepted" "$rejected"; do
            [[ "$value" =~ ^(0|[1-9][0-9]{0,14})$ ]] || fail 'Invalid HTTP batch metadata.'
        done
        [[ -z "$extra" && -r "$batch/checkpoint.tsv" ]] || fail 'Invalid HTTP batch metadata.'
        (( records == accepted + rejected )) || fail 'Inconsistent HTTP batch counters.'
        printf 'QH\t-\t%s\n' "$rejected" >> "$work_dir/input.tsv"
        for path in "$batch"/????-??-??.tsv "$batch"/????-??-??.tsv.gz; do
            name=${path##*/}
            day=${name:0:10}
            [[ "$day" < "${start_utc:0:10}" || "$day" > "${end_utc:0:10}" ]] && continue
            [[ "$path" != *.gz || ! -e "${path%.gz}" ]] || fail 'Duplicate HTTP daily files.'
            [[ "$path" == *.gz ]] && continue
            stream_http "$path"
        done
        for path in "$batch"/????-??-??.tsv.gz; do
            name=${path##*/}
            day=${name:0:10}
            [[ "$day" < "${start_utc:0:10}" || "$day" > "${end_utc:0:10}" ]] && continue
            stream_http "${path%.gz}"
        done
    done < "$work_dir/batches.list"
    printf 'QG\t-\thttp\t%s\n' "$(count_gaps "$storage_path/state/http/gaps.tsv")" >> "$work_dir/input.tsv"
fi

for source_path in "$storage_path/data/application/logs"/*; do
    [[ -d "$source_path" ]] || continue
    source_id=${source_path##*/}
    validate_source_id "$source_id"
    batch_list "$source_path"
    while IFS= read -r -d '' batch; do
        extra=''
        IFS=$'\t' read -r bytes records accepted rejected ignored last undated extra < "$batch/stats.tsv"
        undated=${undated:-0}
        for value in "$bytes" "$records" "$accepted" "$rejected" "$ignored" "$undated"; do
            [[ "$value" =~ ^(0|[1-9][0-9]{0,14})$ ]] || fail 'Invalid application batch metadata.'
        done
        [[ -z "$extra" && -r "$batch/checkpoint.tsv" ]] || fail 'Invalid application batch metadata.'
        (( records == accepted + rejected + ignored + undated )) || fail 'Inconsistent application batch counters.'
        printf 'QL\t-\t%s\t%s\t%s\n' "$source_id" "$rejected" "$undated" >> "$work_dir/input.tsv"
        if (( accepted > 0 )) || [[ -e "$batch/events.tsv" || -e "$batch/events.tsv.gz" ]]; then
            stream_file "$batch/events.tsv" | gawk -v mode=events -v source_id="$source_id" \
                -v expected_count="$accepted" -f "$source_dir/application/normalize-report.awk" >> "$work_dir/input.tsv"
        fi
        if (( undated > 0 )) || [[ -e "$batch/undated.tsv" || -e "$batch/undated.tsv.gz" ]]; then
            stream_file "$batch/undated.tsv" | gawk -v mode=undated -v source_id="$source_id" \
                -v expected_count="$undated" -f "$source_dir/application/normalize-report.awk" >> "$work_dir/input.tsv"
        fi
    done < "$work_dir/batches.list"
    printf 'QG\t-\t%s\t%s\n' "$source_id" \
        "$(count_gaps "$storage_path/state/application/logs/$source_id/gaps.tsv")" >> "$work_dir/input.tsv"
done

for source_path in "$storage_path/data/application/status"/*; do
    [[ -d "$source_path" ]] || continue
    source_id=${source_path##*/}
    validate_source_id "$source_id"
    batch_list "$source_path"
    while IFS= read -r -d '' batch; do
        sample_id=${batch##*/}
        [[ "$sample_id" =~ ^batch-[A-Za-z0-9_-]+$ ]] || fail 'Invalid status batch name.'
        {
            cat -- "$batch/snapshot.tsv"
            stream_file "$batch/metrics.tsv"
        } | gawk -v mode=status -v source_id="$source_id" -v sample_id="$sample_id" \
            -f "$source_dir/application/normalize-report.awk" >> "$work_dir/input.tsv"
    done < "$work_dir/batches.list"
done

for group in host filesystems events; do
    source_path="$storage_path/data/infrastructure/$group/$role"
    [[ -d "$source_path" ]] || continue
    batch_list "$source_path"
    while IFS= read -r -d '' batch; do
        mapfile -t metadata < "$batch/snapshot.tsv"
        (( ${#metadata[@]} == 1 )) || fail 'Invalid infrastructure snapshot metadata.'
        extra=''
        IFS=$'\t' read -r timestamp saved_source kind outcome reason code elapsed rows extra <<< "${metadata[0]}"
        validate_timestamp "$timestamp"
        [[ "$saved_source" == "$role" && "$kind" == "$group" && -z "$extra" && "$rows" =~ ^[0-9]{1,14}$ ]] \
            || fail 'Invalid infrastructure snapshot metadata.'
        [[ ( "$outcome $reason $code" == 'ok none 0' ) || ( "$outcome" == partial && "$code" == 2 \
            && "$reason" =~ ^(read_failures|unsupported_payloads)$ ) ]] || fail 'Invalid infrastructure outcome.'
        stream_file "$batch/records.tsv" | gawk -v source_id="$role" -v expected_rows="$rows" \
            -f "$source_dir/infrastructure/normalize-report.awk" \
            | gawk 'BEGIN { FS=OFS="\t" } { $1="I" $1; print }' >> "$work_dir/input.tsv"
        if [[ "$group" == events ]]; then
            extra=''
            IFS=$'\t' read -r entries categorized ignored rejected events boots extra < "$batch/stats.tsv"
            for value in "$entries" "$categorized" "$ignored" "$rejected" "$events" "$boots"; do
                [[ "$value" =~ ^[0-9]{1,14}$ ]] || fail 'Invalid journal batch counters.'
            done
            [[ -z "$extra" ]] && (( entries == categorized + ignored + rejected && events == categorized + boots && rows == events )) \
                || fail 'Inconsistent journal batch counters.'
            printf 'QI\t-\tjournal_rejected\t%s\n' "$rejected" >> "$work_dir/input.tsv"
        fi
    done < "$work_dir/batches.list"
done
printf 'QG\t-\tjournal\t%s\n' \
    "$(count_gaps "$storage_path/state/infrastructure/events/$role/gaps.tsv")" >> "$work_dir/input.tsv"

native_source="$storage_path/data/infrastructure/sysstat/$role/source.tsv"
if [[ -r "$native_source" ]]; then
    extra=''
    IFS=$'\t' read -r version machine_id sa_dir extra < "$native_source"
    [[ "$version" == sysstat-v1 && "$machine_id" =~ ^[0-9a-f]{32}$ && "$sa_dir" == /* && -z "$extra" \
        && -d "$sa_dir" ]] || fail 'Invalid native sysstat registration.'
    command -v sadf >/dev/null || fail 'sadf is required for registered native history.'
    declare -A seen_native=()
    find "$sa_dir" -mindepth 1 -maxdepth 1 -type f -print0 > "$work_dir/native.list"
    native_host=''
    while IFS= read -r -d '' path; do
        name=${path##*/}
        if [[ "$name" =~ ^sa([0-9]{2}|[0-9]{8})\.(gz|xz|bz2)$ ]]; then
            printf 'QI\t-\tnative_compressed\t1\n' >> "$work_dir/input.tsv"
            continue
        fi
        [[ "$name" =~ ^sa([0-9]{2}|[0-9]{8})$ ]] || continue
        identity=$(stat -Lc '%d:%i' -- "$path")
        [[ -z "${seen_native[$identity]:-}" ]] || continue
        seen_native[$identity]=1
        sadf_args=(-j -U)
        if [[ "${start_utc:0:10}" == "${end_utc:0:10}" ]]; then
            sadf_args+=(-s "${start_utc:11:8}" -e "${end_utc:11:8}")
        fi
        set +e
        timeout --kill-after=5s 60s nice -n 10 sadf "${sadf_args[@]}" "$path" \
            -- -u ALL -q -r ALL -S -W -d -n DEV,EDEV 2>/dev/null \
            | head -c 67108865 > "$work_dir/native.json"
        pipeline_status=("${PIPESTATUS[@]}")
        set -e
        (( $(stat -Lc '%s' -- "$work_dir/native.json") <= 67108864 )) || fail 'Native export exceeds 64 MiB; choose a shorter period.'
        (( pipeline_status[0] == 0 && pipeline_status[1] == 0 )) || fail 'sadf failed or timed out.'
        current_host=$(jq -er '.sysstat.hosts | select(type == "array" and length == 1) | .[0].nodename | select(type == "string" and length > 0)' \
            "$work_dir/native.json" | sha256sum)
        [[ -z "$native_host" || "$native_host" == "$current_host" ]] || fail 'Native registration contains different hosts.'
        native_host=$current_host
        jq -r --arg source_id "$role" -f "$source_dir/infrastructure/normalize-sysstat.jq" "$work_dir/native.json" \
            | gawk -v source_id="$role" -f "$source_dir/infrastructure/normalize-report.awk" \
            | gawk 'BEGIN { FS=OFS="\t" } { $1="I" $1; print }' >> "$work_dir/input.tsv"
    done < "$work_dir/native.list"
fi

if [[ "$role" == portal ]]; then
    for source_path in "$storage_path/data/availability"/*; do
        [[ -d "$source_path" ]] || continue
        source_id=${source_path##*/}
        validate_source_id "$source_id"
        printf 'AS\t-\t%s\n' "$source_id" >> "$work_dir/input.tsv"
        policy=''
        batch_list "$source_path"
        while IFS= read -r -d '' batch; do
            name=${batch##*/}
            [[ "$name" =~ ^batch-(-?[1-9][0-9]{0,11}|0)$ ]] || fail 'Invalid availability batch name.'
            slot=${BASH_REMATCH[1]}
            (( slot >= start_epoch / 60 * 60 && slot < end_epoch )) || continue
            mapfile -t metadata < "$batch/policy.tsv"
            (( ${#metadata[@]} == 1 )) || fail 'Invalid availability policy metadata.'
            extra=''
            IFS=$'\t' read -r version saved_source revision digest max_delay auth_state planned collector_started finished extra <<< "${metadata[0]}"
            [[ "$version" == 1 && "$saved_source" == "$source_id" && "$revision" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ \
                && "$digest" =~ ^[0-9a-f]{64}$ && "$max_delay" =~ ^[0-9]{1,2}$ && "$auth_state" =~ ^(Unknown|Unavailable)$ \
                && -z "$extra" ]] || fail 'Invalid availability policy.'
            validate_timestamp "$planned"
            validate_timestamp "$collector_started"
            validate_timestamp "$finished"
            [[ $(date -u -d "$planned" '+%s') == "$slot" ]] || fail 'Availability slot does not match policy.'
            current_policy="$revision:$digest:$max_delay:$auth_state"
            [[ -z "$policy" || "$policy" == "$current_policy" ]] || fail 'Incompatible policies in one availability source.'
            policy=$current_policy
            for probe in public profile; do
                stream_file "$batch/$probe.tsv" | gawk -v source_id="$source_id" -v probe="$probe" \
                    -v planned="$planned" -v collector_started="$collector_started" -v max_delay="$max_delay" -v auth_state="$auth_state" \
                    -f "$source_dir/service/normalize-availability.awk" \
                    | gawk 'BEGIN { FS=OFS="\t" } { $1="A" $1; print }' >> "$work_dir/input.tsv"
            done
        done < "$work_dir/batches.list"
    done
fi

source "$source_dir/operations/common.sh"
for job in $(job_names "$role"); do
    job_settings "$role" "$job"
    printf 'OJ\t-\t%s\t%s\t%s\n' "$role-$job" "$interval" "$budget" >> "$work_dir/input.tsv"
    for path in "$storage_path/data/operations/runs/$role/$job"/????-??-??.tsv \
        "$storage_path/data/operations/runs/$role/$job"/????-??-??.tsv.gz; do
        name=${path##*/}
        day=${name:0:10}
        [[ "$day" > "${end_utc:0:10}" ]] && continue
        [[ "$path" != *.gz || ! -e "${path%.gz}" ]] || fail 'Duplicate operations history files.'
        [[ "$path" == *.gz ]] && continue
        stream_history "$path" | gawk -v mode=runs -v job_id="$role-$job" -v file_day="$day" \
            -v interval="$interval" -v phase="$phase" -v budget="$budget" \
            -f "$source_dir/operations/normalize-history.awk" \
            | gawk 'BEGIN { FS=OFS="\t" } { $1="O" $1; print }' >> "$work_dir/input.tsv"
    done
    for path in "$storage_path/data/operations/runs/$role/$job"/????-??-??.tsv.gz; do
        name=${path##*/}
        day=${name:0:10}
        [[ "$day" > "${end_utc:0:10}" ]] && continue
        stream_history "$path" | gawk -v mode=runs -v job_id="$role-$job" -v file_day="$day" \
            -v interval="$interval" -v phase="$phase" -v budget="$budget" \
            -f "$source_dir/operations/normalize-history.awk" \
            | gawk 'BEGIN { FS=OFS="\t" } { $1="O" $1; print }' >> "$work_dir/input.tsv"
    done
done

nice -n 10 sort --buffer-size=32M --parallel=1 --temporary-directory="$work_dir" \
    -t $'\t' -k3,3n "$work_dir/http.tsv" > "$work_dir/http-sorted.tsv"
nice -n 10 sort --buffer-size=32M --parallel=1 --temporary-directory="$work_dir" \
    -t $'\t' -k2,2 -k3,3 -k1,1 -k4,4 -k5,5 -k10,10 -k8,8 "$work_dir/input.tsv" > "$work_dir/sorted.tsv"
set +e
nice -n 10 gawk -v role="$role" -v start_utc="$start_utc" -v end_utc="$end_utc" \
    -v start_epoch="$start_epoch" -v end_epoch="$end_epoch" -v period_seconds="$period_seconds" \
    -v generated="$(date -u '+%Y-%m-%dT%H:%M:%SZ')" -v http_file="$work_dir/http-sorted.tsv" \
    -f "$script_dir/summarize-html.awk" "$work_dir/sorted.tsv" > "$work_dir/report.json"
report_code=$?
set -e
(( report_code == 0 || report_code == 2 )) || fail 'HTML data aggregation failed.'
jq -e 'type == "object" and .version == 1' "$work_dir/report.json" >/dev/null
output_temp=$(mktemp "$(dirname -- "$output")/.b24-html.XXXXXX")
gawk -v data_file="$work_dir/report.json" '
    $0 == "__REPORT_DATA__" {
        while ((getline line < data_file) > 0) print line
        close(data_file)
        next
    }
    { print }
' "$script_dir/report-template.html" > "$output_temp"
ln -- "$output_temp" "$output" || fail 'Cannot publish HTML without overwriting another file.'
rm -f -- "$output_temp"
output_temp=''
printf 'HTML report: %s\n' "$output"
if (( report_code == 2 )); then printf '%s\n' 'Report contains input-quality warnings; see the data quality section.'; fi
exit "$report_code"
