#!/usr/bin/env bash
set +x
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/common.sh"
source "$script_dir/../infrastructure/log-archives.sh"
archives_options "$@"
shift "$archives_option_count"

usage() {
    printf '%s\n' \
        'Usage: bash collect-log.sh KIND SOURCE_ID LOG_PATH STORAGE_PATH SOURCE_TIMEZONE [MAX_BYTES]' \
        'KIND: nginx_error, apache_error, php_error, bitrix_exception, mysql_error, mysql_slow.' \
        'SOURCE_TIMEZONE: UTC or an installed IANA zone, for timestamps without a UTC offset.' \
        'MAX_BYTES defaults to 8388608, maximum 67108864. Requires GNU awk.' \
        'Only timestamps, categories, numeric codes and slow-query measurements are saved.' \
        'Messages, stack traces, SQL, hostnames and paths from records are not copied.' \
        'Ordinary mode follows an uncompressed renamed log; archive bootstrap is explicitly enabled.' \
        'Truncation/rewrite records a possible gap; identical rewritten prefixes may be undetectable.' \
        'Stack/body lines are counted as ignored; no timestamp is guessed for undated messages.' \
        'Recognized external Apache messages without dates are counted separately as undated.' \
        'A slow-query header split across batches waits until its measurements are complete.' \
        'Exit: 0 success, 2 unparsed lines, 75 lock held; other errors stop collection.'
    archives_help
}

if (( $# == 1 )) && [[ "$1" == '--help' ]]; then
    usage
    exit 0
fi

if (( $# < 5 || $# > 6 )); then
    usage >&2
    exit 1
fi

kind=$1
source_id=$2
source_timezone=$5
max_bytes=${6:-8388608}
case "$kind" in
    nginx_error|apache_error|php_error|bitrix_exception|mysql_error|mysql_slow) ;;
    *) fail 'Unsupported log kind.' ;;
esac
validate_source_id "$source_id"
[[ "$source_timezone" == UTC || ( "$source_timezone" =~ ^[A-Za-z_]+(/[A-Za-z0-9_+-]+)+$ \
    && -f "/usr/share/zoneinfo/$source_timezone" ) ]] || fail 'Invalid or unavailable SOURCE_TIMEZONE.'
[[ "$max_bytes" =~ ^[1-9][0-9]{0,8}$ ]] || fail 'MAX_BYTES must be a positive integer.'
(( max_bytes <= 67108864 )) || fail 'MAX_BYTES must not exceed 67108864.'
command -v gawk >/dev/null || fail 'GNU awk is required.'
source_path=$(readlink -f -- "$3")
[[ -f "$source_path" && -r "$source_path" ]] || fail 'The source must be a readable regular file.'
[[ "$source_path" != *.gz ]] || fail 'Compressed source logs are not supported.'
mkdir -p -- "$4"
storage_path=$(cd -- "$4" && pwd -P)
data_dir="$storage_path/data/application/logs/$source_id"
state_dir="$storage_path/state/application/logs/$source_id"
mkdir -p -- "$data_dir" "$state_dir"
exec {lock_fd}>"$state_dir/lock"
flock -n "$lock_fd" || exit 75
staging_dir=''
state_temp=''

cleanup() {
    archives_cleanup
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
bind_source "$(printf '%s\t%s\t%s' "$kind" "$source_path" "$source_timezone")"
checkpoint_path="$state_dir/checkpoint.tsv"

load_checkpoint() {
    local extra=''

    IFS=$'\t' read -r generation device inode offset anchor extra < "$1"
    [[ "$generation" =~ ^[1-9][0-9]*$ && "$device" =~ ^[0-9]+$ && "$inode" =~ ^[0-9]+$ ]] \
        || fail 'Invalid checkpoint source.'
    [[ "$offset" =~ ^[0-9]+$ && -z "$extra" ]] || fail 'Invalid checkpoint offset.'
    [[ "$anchor" == '-' || "$anchor" =~ ^[0-9a-f]{64}$ ]] || fail 'Invalid checkpoint fingerprint.'
    [[ ( "$offset" == 0 && "$anchor" == '-' ) || ( "$offset" != 0 && "$anchor" != '-' ) ]] \
        || fail 'Inconsistent checkpoint fingerprint.'
}

save_checkpoint() {
    state_temp=$(mktemp "$state_dir/.checkpoint.XXXXXX")
    printf '%s\t%s\t%s\t%s\t%s\n' \
        "$generation" "$device" "$inode" "$offset" "$anchor" > "$state_temp"
    mv -f -- "$state_temp" "$checkpoint_path"
    state_temp=''
}

batch_name() {
    printf 'batch-%s-%s-%s-%s' "$generation" "$device" "$inode" "$offset"
}

exec {current_fd}<"$source_path"
current_fd_path="/proc/$$/fd/$current_fd"
read -r current_device current_inode current_size < <(stat -Lc '%d %i %s' -- "$current_fd_path")
archives_initialize

if [[ -f "$checkpoint_path" ]]; then
    load_checkpoint "$checkpoint_path"
else
    shopt -s nullglob
    existing_batches=("$data_dir"/batch-*)
    (( ${#existing_batches[@]} == 0 )) || fail 'Checkpoint is missing but committed batches exist.'
    generation=1
    device=$current_device
    inode=$current_inode
    archives_initial_source
    offset=0
    anchor='-'
    save_checkpoint
fi

while [[ -d "$data_dir/$(batch_name)" ]]; do
    previous_generation=$generation
    previous_device=$device
    previous_inode=$inode
    previous_offset=$offset
    load_checkpoint "$data_dir/$(batch_name)/checkpoint.tsv"
    [[ "$generation $device $inode" == "$previous_generation $previous_device $previous_inode" ]] \
        || fail 'Committed batch does not match its source.'
    (( offset > previous_offset )) || fail 'Committed batch does not advance its checkpoint.'
    save_checkpoint
done

archives_parse() {
    TZ="$source_timezone" gawk \
        -v kind="$kind" \
        -v source_id="$source_id" \
        -v source_timezone="$source_timezone" \
        -v output_dir="$staging_dir" \
        -v start_offset="$offset" \
        -v last_complete="$last_complete" \
        -f "$script_dir/parse-log.awk"
}

archives_prepare
if (( archives_active )); then
    archives_collect application
    exit 0
fi

input_fd=$current_fd
source_dir=$(dirname -- "$source_path")

if [[ "$device $inode" != "$current_device $current_inode" ]]; then
    input_fd=''
    shopt -s nullglob

    for candidate in "$source_dir"/*; do
        [[ -f "$candidate" ]] || continue
        candidate_identity=$(stat -Lc '%d %i' -- "$candidate") || continue
        [[ "$candidate_identity" == "$device $inode" ]] || continue
        exec {candidate_fd}<"$candidate"
        candidate_identity=$(stat -Lc '%d %i' -- "/proc/$$/fd/$candidate_fd")

        if [[ "$candidate_identity" == "$device $inode" ]]; then
            input_fd=$candidate_fd
            break
        fi

        exec {candidate_fd}<&-
    done

    [[ -n "$input_fd" ]] || fail 'Previous source is missing or compressed; collection stopped to avoid hiding a gap.'
fi

input_fd_path="/proc/$$/fd/$input_fd"
source_size=$(stat -Lc '%s' -- "$input_fd_path")

fingerprint() {
    local digest

    digest=$(dd if="$input_fd_path" bs=65536 iflag=skip_bytes,count_bytes \
        skip="$1" count="$2" status=none | sha256sum) || return 1
    printf '%s' "${digest%% *}"
}

source_changed=0

if (( source_size < offset )); then
    source_changed=1
elif (( offset > 0 )); then
    anchor_length=$(( offset < 256 ? offset : 256 ))
    actual_anchor=$(fingerprint "$(( offset - anchor_length ))" "$anchor_length")
    [[ "$actual_anchor" == "$anchor" ]] || source_changed=1
fi

if (( source_changed )); then
    printf '%s\ttruncated_or_rewritten\t%s\t%s\t%s\t%s\n' \
        "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$generation" "$device" "$inode" "$offset" >> "$state_dir/gaps.tsv"
    printf '%s\n' 'Source was truncated or rewritten; a possible gap was recorded.' >&2
    generation=$(( generation + 1 ))
    offset=0
    anchor='-'
    save_checkpoint
fi

if (( offset == source_size )) && [[ "$input_fd" != "$current_fd" ]]; then
    previous_mtime=$(stat -Lc '%Y' -- "$input_fd_path")
    source_name=$(basename -- "$source_path")
    shopt -s nullglob

    for candidate in "$source_dir/$source_name"*; do
        [[ -f "$candidate" ]] || continue
        read -r candidate_device candidate_inode candidate_mtime < <(stat -Lc '%d %i %Y' -- "$candidate")
        [[ "$candidate_device $candidate_inode" != "$device $inode" ]] || continue
        [[ "$candidate_device $candidate_inode" != "$current_device $current_inode" ]] || continue
        if archives_known_source "$candidate_device" "$candidate_inode"; then continue; fi
        (( candidate_mtime < previous_mtime )) || fail 'Additional rotations may contain unread records; collection stopped.'
    done

    generation=$(( generation + 1 ))
    device=$current_device
    inode=$current_inode
    offset=0
    anchor='-'
    input_fd=$current_fd
    input_fd_path=$current_fd_path
    source_size=$(stat -Lc '%s' -- "$input_fd_path")
    save_checkpoint
fi

available_bytes=$(( source_size - offset ))

if (( available_bytes == 0 )); then
    printf 'read=0 events=0 rejected=0 ignored=0 remaining=0\n'
    exit 0
fi

read_bytes=$(( available_bytes < max_bytes ? available_bytes : max_bytes ))
batch_path="$data_dir/$(batch_name)"
staging_dir=$(mktemp -d "$data_dir/.pending.XXXXXX")
hash_before=$(fingerprint "$offset" "$read_bytes")
last_byte=$(dd if="$input_fd_path" bs=1 skip="$(( offset + read_bytes - 1 ))" count=1 status=none | od -An -tu1)
last_complete=0
[[ "$last_byte" =~ ^[[:space:]]*10[[:space:]]*$ ]] && last_complete=1

dd if="$input_fd_path" bs=65536 iflag=skip_bytes,count_bytes skip="$offset" count="$read_bytes" status=none \
    | TZ="$source_timezone" gawk \
        -v kind="$kind" \
        -v source_id="$source_id" \
        -v source_timezone="$source_timezone" \
        -v output_dir="$staging_dir" \
        -v start_offset="$offset" \
        -v last_complete="$last_complete" \
        -f "$script_dir/parse-log.awk"

hash_after=$(fingerprint "$offset" "$read_bytes")
[[ "$hash_before" == "$hash_after" ]] || fail 'Source changed during reading; nothing was committed.'
IFS=$'\t' read -r consumed records accepted rejected ignored last_timestamp undated extra < "$staging_dir/stats.tsv"
undated=${undated:-0}
[[ "$undated" =~ ^(0|[1-9][0-9]{0,14})$ && -z "$extra" ]] || fail 'Invalid undated message count.'
(( records == accepted + rejected + ignored + undated )) || fail 'Inconsistent log parser counters.'

if (( consumed == 0 )); then
    (( read_bytes < max_bytes )) || fail 'No complete record fits in MAX_BYTES; checkpoint was not advanced.'
    printf 'read=0 events=0 rejected=0 ignored=0 remaining=%s pending_record=1\n' "$available_bytes"
    exit 0
fi

offset=$(( offset + consumed ))
anchor_length=$(( offset < 256 ? offset : 256 ))
anchor=$(fingerprint "$(( offset - anchor_length ))" "$anchor_length")
printf '%s\t%s\t%s\t%s\t%s\n' "$generation" "$device" "$inode" "$offset" "$anchor" \
    > "$staging_dir/checkpoint.tsv"
mv -T -- "$staging_dir" "$batch_path"
staging_dir=''
save_checkpoint
remaining_size=$(stat -Lc '%s' -- "$input_fd_path")
remaining=$(( remaining_size > offset ? remaining_size - offset : 0 ))

if [[ "$input_fd" != "$current_fd" ]]; then
    current_size=$(stat -Lc '%s' -- "$current_fd_path")
    remaining=$(( remaining + current_size ))
fi

printf 'read=%s events=%s rejected=%s ignored=%s' "$records" "$accepted" "$rejected" "$ignored"
if (( undated > 0 )); then printf ' undated=%s' "$undated"; fi
printf ' remaining=%s last_timestamp=%s\n' "$remaining" "$last_timestamp"
(( rejected == 0 )) || exit 2
