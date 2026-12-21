#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/common.sh"

usage() {
    printf '%s\n' \
        'Usage: bash plan-retention.sh ROLE STORAGE_PATH' \
        'DRY RUN ONLY: inventories monitoring storage and proposes whole expired units for review.' \
        'Keeps 35 complete UTC days plus the current day; requires old filesystem mtimes AND old known observations.' \
        'Undated messages use storage age, never an invented event time. Newest-by-mtime units and inventory are retained.' \
        'State, source bindings, pending/running work, unknown layouts and native sysstat files are never candidates.' \
        'Does not delete, compress, move data, acquire collector locks, change configuration or enable timers.' \
        'No --apply mode exists. Free-space stop thresholds are not configured or enforced here.' \
        'Metadata scan: 90 seconds. Old-content audits: 128 units, 512 files and 64 MiB total decoded input.' \
        'Individual metadata records are limited to 16 KiB; uncertain or unsupported data is retained.' \
        'Candidates are advisory, not a deletion transaction or an estimate of guaranteed reclaimed blocks.' \
        'Exit: 0 plan generated, 2 unsafe/incomplete inventory or unaudited old data retained; other errors stop.'
}

if (( $# == 1 )) && [[ "$1" == --help ]]; then usage; exit 0; fi
if (( $# != 2 )); then usage >&2; exit 1; fi
role=$1
validate_role "$role"
storage_path=$(readlink -f -- "$2")
case "$storage_path" in
    /|/etc|/var|/var/lib|/var/log|/home|/root|/opt|/tmp|/var/tmp|/usr) fail 'Refusing an overly broad storage directory.' ;;
esac
[[ ! -L "$storage_path/data" && ! -L "$storage_path/state" \
    && -d "$storage_path/data" && -d "$storage_path/state" && -r "$storage_path" && -x "$storage_path" ]] \
    || fail 'Expected an existing monitoring storage directory containing data and state.'
for tool in find findmnt jq gawk df stat timeout nice head; do
    command -v "$tool" >/dev/null || fail 'A required retention planning tool is missing.'
done
now=$(date -u '+%s')
cutoff_epoch=$(( now - now % 86400 - 35 * 86400 ))
cutoff_utc=$(date -u -d "@$cutoff_epoch" '+%Y-%m-%dT%H:%M:%SZ')
cutoff_day=${cutoff_utc:0:10}
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/b24-retention-plan.XXXXXX")
trap 'rm -f -- "$work_dir/inventory.tsv" "$work_dir/stream" "$work_dir/normalized.tsv" "$work_dir/mounts.json"; rmdir -- "$work_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
[[ "$work_dir" != "$storage_path/"* ]] || fail 'TMPDIR must be outside monitoring storage.'

printf 'Retention plan (DRY RUN ONLY)\nRole: %s\nStorage: %s\nKeep: 35 complete UTC days plus the current day\nCutoff: %s\n' \
    "$role" "$storage_path" "$cutoff_utc"
printf '\nFilesystem capacity (not a cleanup decision):\n'
timeout --kill-after=1s 5s df --local --block-size=1 --output=source,target,size,used,avail -- "$storage_path"
timeout --kill-after=1s 5s df --local --output=itotal,iused,iavail -- "$storage_path"
printf 'Capacity policy: unconfigured; no stop threshold is enforced.\n'

timeout --kill-after=1s 5s findmnt --json --list --output TARGET,FSTYPE > "$work_dir/mounts.json"
mounts=$(jq -er --arg root "$storage_path" '
    .filesystems | select(type == "array")
    | select(all(.[]; (.target | type) == "string" and (.fstype | type) == "string"))
    | . as $mounts
    | [.[] | .target as $target | select($target == "/" or $target == $root or ($root | startswith($target + "/")))]
    | sort_by(.target | length) | last | .fstype as $filesystem
    | [$filesystem, ([$mounts[] | .target | select(startswith($root + "/"))] | length)] | @tsv
' "$work_dir/mounts.json") || fail 'Cannot inspect storage mount boundaries.'
IFS=$'\t' read -r filesystem nested_mounts <<< "$mounts"
case "$filesystem" in
    ext2|ext3|ext4|xfs|btrfs|f2fs|zfs|vfat|exfat|ntfs3) ;;
    *) fail 'Retention planning requires verified local storage.' ;;
esac
if [[ "$nested_mounts" != 0 ]]; then
    printf '\nPlan blocked: nested mountpoints exist inside storage; nothing is proposed.\n'
    exit 2
fi
root_device=$(stat -Lc '%d' -- "$storage_path")
if ! timeout --kill-after=5s 90s nice -n 10 find -P "$storage_path" -xdev \
    -printf '%y\t%D\t%i\t%b\t%s\t%T@\t%n\t%P\0' \
    | nice -n 10 gawk -v root_device="$root_device" -f "$script_dir/inventory-storage.awk" > "$work_dir/inventory.tsv"; then
    printf '\nPlan blocked: metadata inventory failed or timed out; partial results are not used.\n'
    exit 2
fi

uint() {
    [[ "$1" =~ ^(0|[1-9][0-9]{0,17})$ ]]
}

time_value() {
    local normalized
    [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ && "${1:0:4}" != 0000 ]] || return 1
    normalized=$(date -u -d "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) || return 1
    [[ "$normalized" == "$1" ]]
}

read_record() {
    local lines=() size
    [[ -f "$1" && -r "$1" && ! -L "$1" ]] || return 1
    size=$(stat -Lc '%s' -- "$1") || return 1
    (( size <= 16384 )) || return 1
    mapfile -t lines < "$1" || return 1
    (( ${#lines[@]} == 1 )) || return 1
    record=${lines[0]}
}

checkpoint5() {
    local extra
    IFS=$'\t' read -r cp_generation cp_device cp_inode cp_offset cp_anchor extra <<< "$1"
    uint "$cp_generation" && uint "$cp_device" && uint "$cp_inode" && uint "$cp_offset" || return 1
    (( cp_generation > 0 )) && [[ -z "$extra" ]] || return 1
    [[ ( "$cp_offset" == 0 && "$cp_anchor" == '-' ) \
        || ( "$cp_offset" != 0 && "$cp_anchor" =~ ^[0-9a-f]{64}$ ) ]]
}

incremental_guard() {
    local dir=$1 kind=$2 source=$3 base=${1##*/}
    local sg sd si so tag bg bd bi bo extra seq cursor boot stamp
    audit_reason=invalid_checkpoint
    if [[ "$kind" == http ]]; then guard_path="$storage_path/state/http/checkpoint.tsv"
    elif [[ "$kind" == app_logs ]]; then guard_path="$storage_path/state/application/logs/$source/checkpoint.tsv"
    else guard_path="$storage_path/state/infrastructure/events/$source/checkpoint.tsv"; fi
    read_record "$guard_path" || return 1
    guard_record=$record
    if [[ "$kind" == infra_events ]]; then
        IFS=$'\t' read -r seq cursor boot stamp extra <<< "$record"
        [[ "$seq" =~ ^(0|[1-9][0-9]{0,14})$ && -z "$extra" ]] || return 1
        if [[ "$seq" == 0 ]]; then
            [[ "$cursor $boot $stamp" == '- - -' ]] || return 1
        else
            [[ "$cursor" =~ ^[A-Za-z0-9_=\;:.-]{1,2048}$ && "$boot" =~ ^[0-9a-f]{32}$ ]] && time_value "$stamp" || return 1
        fi
        [[ "$base" =~ ^batch-([1-9][0-9]*)$ ]] || return 1
        bg=${BASH_REMATCH[1]}
        uint "$bg" || return 1
        if (( bg >= seq )); then audit_reason=checkpoint_or_recovery; return 1; fi
        read_record "$dir/checkpoint.tsv" || return 1
        IFS=$'\t' read -r cp_sequence cursor boot stamp extra <<< "$record"
        [[ "$cp_sequence" == "$bg" && "$cursor" =~ ^[A-Za-z0-9_=\;:.-]{1,2048}$ \
            && "$boot" =~ ^[0-9a-f]{32}$ && -z "$extra" ]] && time_value "$stamp"
        return
    fi
    checkpoint5 "$record" || return 1
    sg=$cp_generation; sd=$cp_device; si=$cp_inode; so=$cp_offset
    [[ "$base" =~ ^batch-([1-9][0-9]*)-([0-9]+)-([0-9]+)-([0-9]+)$ ]] || return 1
    bg=${BASH_REMATCH[1]}; bd=${BASH_REMATCH[2]}; bi=${BASH_REMATCH[3]}; bo=${BASH_REMATCH[4]}
    uint "$bg" && uint "$bd" && uint "$bi" && uint "$bo" || return 1
    read_record "$dir/checkpoint.tsv" && checkpoint5 "$record" || return 1
    [[ "$cp_generation $cp_device $cp_inode" == "$bg $bd $bi" ]] && (( cp_offset > bo )) || return 1
    if [[ "$record" == "$guard_record" ]] || (( bg > sg || (bg == sg && (bd != sd || bi != si || cp_offset >= so)) )); then
        audit_reason=checkpoint_or_recovery
        return 1
    fi
}

decode_file() {
    local plain=$1 file limit size pipeline_failed=0
    audit_reason=missing_or_duplicate_data
    if (( audited_files >= 512 )); then audit_reason=audit_budget; return 1; fi
    [[ ! -e "$plain" || ! -e "$plain.gz" ]] || return 1
    if [[ -f "$plain" && -r "$plain" && ! -L "$plain" ]]; then file=$plain
    elif [[ -f "$plain.gz" && -r "$plain.gz" && ! -L "$plain.gz" ]]; then file="$plain.gz"
    else return 1; fi
    limit=$(( 67108864 - audited_bytes ))
    if (( limit <= 0 )); then audit_reason=audit_budget; return 1; fi
    audited_files=$(( audited_files + 1 ))
    if [[ "$file" == *.gz ]]; then
        if ! timeout --kill-after=1s 15s gzip -cd -- "$file" 2>/dev/null | head -c "$(( limit + 1 ))" > "$work_dir/stream"; then pipeline_failed=1; fi
    else
        if ! timeout --kill-after=1s 15s cat -- "$file" | head -c "$(( limit + 1 ))" > "$work_dir/stream"; then pipeline_failed=1; fi
    fi
    size=$(stat -Lc '%s' -- "$work_dir/stream") || return 1
    audited_bytes=$(( audited_bytes + size ))
    if (( size > limit )); then audit_reason=audit_budget; return 1; fi
    audit_reason=unreadable_data
    (( pipeline_failed == 0 ))
}

audit_file() {
    local file=$1 mode=$2 expected=$3 source=$4 day=${1##*/}
    local observed input="$work_dir/stream"
    decode_file "$file" || return 1
    audit_reason=invalid_data
    if [[ "$mode" == events || "$mode" == undated ]]; then
        nice -n 10 gawk -v mode="$mode" -v source_id="$source" -v expected_count="$expected" \
            -f "$script_dir/../application/normalize-report.awk" "$work_dir/stream" > "$work_dir/normalized.tsv" || return 1
        input="$work_dir/normalized.tsv"
    elif [[ "$mode" == records ]]; then
        nice -n 10 gawk -v source_id="$source" -v expected_rows="$expected" \
            -f "$script_dir/../infrastructure/normalize-report.awk" "$work_dir/stream" > "$work_dir/normalized.tsv" || return 1
        input="$work_dir/normalized.tsv"
    fi
    observed=$(nice -n 10 gawk -v mode="$mode" -v expected_count="$expected" -v source_id="$source" \
        -v file_day="${day:0:10}" -f "$script_dir/audit-retention-time.awk" "$input") || return 1
    if [[ "$observed" != '-' && ( "$max_observation" == '-' || "$observed" > "$max_observation" ) ]]; then max_observation=$observed; fi
}

audit_unit() {
    local kind=$1 relative=$2 dir="$storage_path/$2" base=${2##*/}
    local parts=() bytes records accepted rejected ignored stamp undated extra version source saved_kind outcome reason code elapsed rows
    local entries categorized events boots file day total=0 normalized_mode job interval budget phase
    local observed file_count file_time saved_source value snapshot_record
    IFS=/ read -r -a parts <<< "$relative"
    max_observation='-'
    guard_path=''
    guard_record=''
    audit_reason=invalid_metadata
    case "$kind" in
        http|app_logs)
            if [[ "$kind" == http ]]; then source=''; else source=${parts[3]}; fi
            incremental_guard "$dir" "$kind" "$source" || return 1
            audit_reason=invalid_metadata
            read_record "$dir/stats.tsv" || return 1
            if [[ "$kind" == http ]]; then
                IFS=$'\t' read -r bytes records accepted rejected stamp extra <<< "$record"
                ignored=0; undated=0
            else
                IFS=$'\t' read -r bytes records accepted rejected ignored stamp undated extra <<< "$record"
                undated=${undated:-0}
            fi
            for value in "$bytes" "$records" "$accepted" "$rejected" "$ignored" "$undated"; do uint "$value" || return 1; done
            [[ -z "$extra" ]] && (( records == accepted + rejected + ignored + undated )) || return 1
            if [[ "$stamp" != '-' ]]; then time_value "$stamp" || return 1; max_observation=$stamp; fi
            if [[ "$kind" == http ]]; then
                for file in "$dir"/????-??-??.tsv "$dir"/????-??-??.tsv.gz; do
                    [[ "$file" != *.gz || ! -e "${file%.gz}" ]] || return 1
                    day=${file##*/}
                    decode_file "${file%.gz}" || return 1
                    audit_reason=invalid_data
                    observed=$(nice -n 10 gawk -v mode=http -v expected_count=-1 -v file_day="${day:0:10}" \
                        -f "$script_dir/audit-retention-time.awk" "$work_dir/stream") || return 1
                    IFS=$'\t' read -r file_count file_time <<< "$observed"
                    uint "$file_count" || return 1
                    total=$(( total + file_count ))
                    if [[ "$file_time" != '-' && ( "$max_observation" == '-' || "$file_time" > "$max_observation" ) ]]; then max_observation=$file_time; fi
                done
                (( total == accepted )) || return 1
            else
                if (( accepted > 0 )) || [[ -e "$dir/events.tsv" || -e "$dir/events.tsv.gz" ]]; then
                    audit_file "$dir/events.tsv" events "$accepted" "$source" || return 1
                fi
                if (( undated > 0 )) || [[ -e "$dir/undated.tsv" || -e "$dir/undated.tsv.gz" ]]; then
                    audit_file "$dir/undated.tsv" undated "$undated" "$source" || return 1
                fi
            fi
            if (( rejected > 0 )) || [[ -e "$dir/rejected.tsv" ]]; then
                audit_file "$dir/rejected.tsv" rejected "$rejected" "$source" || return 1
            fi
            ;;
        app_status|infra_filesystems|infra_events)
            source=${parts[3]}
            if [[ "$kind" == infra_events ]]; then incremental_guard "$dir" "$kind" "$source" || return 1; fi
            audit_reason=invalid_metadata
            read_record "$dir/snapshot.tsv" || return 1
            snapshot_record=$record
            if [[ "$kind" == app_status ]]; then
                IFS=$'\t' read -r stamp saved_source saved_kind outcome reason code elapsed extra <<< "$record"
                [[ "$saved_kind" =~ ^(nginx|apache|mysql)$ && "$outcome" =~ ^(ok|error)$ ]] || return 1
                [[ -f "$dir/metrics.tsv" || -f "$dir/metrics.tsv.gz" ]] || return 1
            else
                IFS=$'\t' read -r stamp saved_source saved_kind outcome reason code elapsed rows extra <<< "$record"
                [[ "$saved_kind" == "${kind#infra_}" && "$outcome" =~ ^(ok|partial)$ ]] && uint "$rows" || return 1
            fi
            [[ "$saved_source" == "$source" && -z "$extra" && "$elapsed" =~ ^[0-9]+([.][0-9]+)?$ ]] && uint "$code" && time_value "$stamp" || return 1
            if [[ "$kind" != app_status ]]; then
                [[ "$outcome $reason $code" == 'ok none 0' \
                    || ( "$outcome" == partial && "$reason" =~ ^(read_failures|unsupported_payloads)$ && "$code" == 2 ) ]] || return 1
            fi
            max_observation=$stamp
            if [[ "$kind" == app_status ]]; then
                decode_file "$dir/metrics.tsv" || return 1
                audit_reason=invalid_data
                if ! { printf '%s\n' "$snapshot_record"; cat -- "$work_dir/stream"; } \
                    | nice -n 10 gawk -v mode=status -v source_id="$source" -v sample_id=retention-audit \
                        -f "$script_dir/../application/normalize-report.awk" > "$work_dir/normalized.tsv"; then return 1; fi
                observed=$(nice -n 10 gawk -v mode=status -f "$script_dir/audit-retention-time.awk" "$work_dir/normalized.tsv") || return 1
                if [[ "$observed" != '-' && "$observed" > "$max_observation" ]]; then max_observation=$observed; fi
            else
                audit_file "$dir/records.tsv" records "$rows" "$source" || return 1
            fi
            if [[ "$kind" == infra_events ]]; then
                read_record "$dir/stats.tsv" || return 1
                IFS=$'\t' read -r entries categorized ignored rejected events boots extra <<< "$record"
                for value in "$entries" "$categorized" "$ignored" "$rejected" "$events" "$boots"; do uint "$value" || return 1; done
                [[ -z "$extra" ]] && (( entries == categorized + ignored + rejected && events == categorized + boots && events == rows )) || return 1
            fi
            ;;
        availability)
            source=${parts[2]}
            audit_file "$dir/policy.tsv" policy 1 "$source" || return 1
            audit_file "$dir/public.tsv" public 1 "$source" || return 1
            audit_file "$dir/profile.tsv" profile 1 "$source" || return 1
            ;;
        ops_runs|ops_heartbeat)
            [[ "${parts[3]}" == "$role" && "${base:0:10}" < "$cutoff_day" ]] || return 1
            normalized_mode=heartbeat
            job=heartbeat
            if [[ "$kind" == ops_runs ]]; then normalized_mode=runs; job=${parts[4]}; fi
            [[ -n "${allowed_jobs[$job]:-}" ]] || return 1
            job_settings "$role" "$job"
            decode_file "${dir%.gz}" || return 1
            audit_reason=incomplete_or_invalid_history
            nice -n 10 gawk -v mode="$normalized_mode" -v role="$role" -v job_id="$role-$job" \
                -v file_day="${base:0:10}" -v interval="$interval" -v budget="$budget" -v phase="$phase" \
                -f "$script_dir/normalize-history.awk" "$work_dir/stream" > "$work_dir/normalized.tsv" || return 1
            observed=$(nice -n 10 gawk -v mode=operations -f "$script_dir/audit-retention-time.awk" "$work_dir/normalized.tsv") || return 1
            max_observation=$observed
            ;;
        *) return 1 ;;
    esac
    if [[ -n "$guard_path" ]]; then
        audit_reason=state_changed
        read_record "$guard_path" && [[ "$record" == "$guard_record" ]] || return 1
    fi
    audit_reason=recent_observation
    [[ "$max_observation" == '-' || "$max_observation" < "$cutoff_utc" ]]
}

declare -A kept=() allowed_jobs=()
while IFS= read -r job; do allowed_jobs[$job]=1; done < <(job_names "$role")
audited_bytes=0
audited_files=0
audited_units=0
candidates=0
candidate_bytes=0
warnings=0
blocked=0
shopt -s nullglob
printf '\nAllocated/apparent byte estimates by storage group:\n'
while IFS=$'\t' read -r tag a b c d e f g; do
    case "$tag" in
        S)
            if (( a > 0 || b > 0 || c > 0 )); then
                blocked=1
                warnings=1
                printf 'Plan protected: unsafe_entries=%s pending_directories=%s running_markers=%s\n' "$a" "$b" "$c"
            fi
            printf 'Entries outside candidate units (including state and references): %s\n' "$d"
            ;;
        G) printf '  %s: allocated_bytes=%s apparent_bytes=%s entries=%s\n' "$a" "$b" "$c" "$d" ;;
        U)
            kind=$a; relative=$b; modified=$c; allocated=$d; latest=$f; bad=$g
            keep=''
            if (( blocked )); then keep=unsafe_or_unfinished_inventory
            elif [[ "$kind" == infra_host ]]; then keep=inventory
            elif (( bad )); then keep=unknown_layout; warnings=1
            elif (( latest )); then keep=latest_unit
            elif (( ${modified%.*} >= cutoff_epoch )); then keep=recent_storage_change
            elif (( audited_units >= 128 || audited_files >= 512 || audited_bytes >= 67108864 )); then keep=audit_budget; warnings=1
            else
                audited_units=$(( audited_units + 1 ))
                if audit_unit "$kind" "$relative"; then
                    changed_utc=$(date -u -d "@${modified%.*}" '+%Y-%m-%dT%H:%M:%SZ')
                    printf 'REVIEW_CANDIDATE %s allocated_bytes=%s storage_last_change_utc=%s max_observation_utc=%s\n' \
                        "$relative" "$allocated" "$changed_utc" "$max_observation"
                    candidates=$(( candidates + 1 ))
                    candidate_bytes=$(( candidate_bytes + allocated ))
                else
                    keep=$audit_reason
                    case "$keep" in checkpoint_or_recovery|recent_observation) ;; *) warnings=1 ;; esac
                fi
            fi
            if [[ -n "$keep" ]]; then kept[$keep]=$(( ${kept[$keep]:-0} + 1 )); fi
            ;;
    esac
done < "$work_dir/inventory.tsv"
printf '\nProtected units by reason:\n'
for reason in "${!kept[@]}"; do printf '  %s=%s\n' "$reason" "${kept[$reason]}"; done
printf '\nReview candidates: %s; allocated_bytes_estimate=%s; audited_units=%s; audited_files=%s; decoded_audit_bytes=%s\n' \
    "$candidates" "$candidate_bytes" "$audited_units" "$audited_files" "$audited_bytes"
printf '%s\n' \
    'No deletion, compression or state changes were performed. No apply mode exists.' \
    'Storage age is the latest filesystem mtime in a unit, not an invented timestamp for undated messages.' \
    'This advisory scan does not lock collectors; rerun and revalidate before any future cleanup implementation.' \
    'State, bindings, unknown entries, inventory and native sysstat references/files are never cleanup candidates.' \
    'Native history outside STORAGE_PATH is not included in these group byte totals.' \
    'Allocated sizes do not guarantee reclaimed space, especially with shared/reflink extents.'
if (( warnings )); then exit 2; fi
