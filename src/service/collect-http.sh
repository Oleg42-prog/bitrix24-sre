#!/usr/bin/env bash
set +x
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/../infrastructure/log-archives.sh"
archives_options "$@"
shift "$archives_option_count"
if (( $# == 1 )) && [[ "$1" == --help ]]; then
    printf '%s\n' 'Usage: bash collect-http.sh [ARCHIVE_OPTIONS] LOG_PATH STORAGE_PATH [MAX_BYTES]'
    archives_help
    exit 0
fi

if (( $# < 2 || $# > 3 )); then
    fail "Usage: bash collect-http.sh LOG_PATH STORAGE_PATH [MAX_BYTES]"
fi

max_bytes=${3:-8388608}
[[ "$max_bytes" =~ ^[1-9][0-9]{0,8}$ ]] || fail "MAX_BYTES must be a positive integer."
(( max_bytes <= 67108864 )) || fail "MAX_BYTES must not exceed 67108864."

parser_path="$script_dir/parse-http.awk"
[[ -r "$parser_path" ]] || fail "Cannot read parse-http.awk."

source_path=$(readlink -f -- "$1")
[[ -f "$source_path" && -r "$source_path" ]] || fail "The source must be a readable regular file."
[[ "$source_path" != *.gz ]] || fail 'LOG_PATH must be the uncompressed current log; use archive options for gzip inputs.'

mkdir -p -- "$2"
storage_path=$(cd -- "$2" && pwd -P)
data_dir="$storage_path/data/http"
state_dir="$storage_path/state/http"
mkdir -p -- "$data_dir" "$state_dir"

exec {lock_fd}>"$state_dir/lock"
if ! flock -n "$lock_fd"; then
    printf '%s\n' "Another HTTP collector is running." >&2
    exit 75
fi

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

if [[ -f "$state_dir/source" ]]; then
    IFS= read -r saved_source < "$state_dir/source"
    [[ "$saved_source" == "$source_path" ]] || fail "This storage belongs to another source."
else
    state_temp=$(mktemp "$state_dir/.source.XXXXXX")
    printf '%s\n' "$source_path" > "$state_temp"
    mv -f -- "$state_temp" "$state_dir/source"
    state_temp=''
fi

checkpoint_path="$state_dir/checkpoint.tsv"

load_checkpoint() {
    local extra=''

    IFS=$'\t' read -r generation device inode offset anchor extra < "$1"
    [[ "$generation" =~ ^[1-9][0-9]*$ ]] || fail "Invalid checkpoint generation."
    [[ "$device" =~ ^[0-9]+$ && "$inode" =~ ^[0-9]+$ ]] || fail "Invalid checkpoint source."
    [[ "$offset" =~ ^[0-9]+$ && -z "$extra" ]] || fail "Invalid checkpoint offset."
    [[ "$anchor" == '-' || "$anchor" =~ ^[0-9a-f]{64}$ ]] || fail "Invalid checkpoint fingerprint."
    [[ "$offset" != 0 || "$anchor" == '-' ]] || fail "Invalid initial checkpoint."
    [[ "$offset" == 0 || "$anchor" != '-' ]] || fail "Missing checkpoint fingerprint."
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
    (( ${#existing_batches[@]} == 0 )) || fail "Checkpoint is missing but collected batches exist."

    generation=1
    device=$current_device
    inode=$current_inode
    archives_initial_source
    offset=0
    anchor='-'
    save_checkpoint
fi

while [[ -d "$data_dir/$(batch_name)" ]]; do
    committed_path="$data_dir/$(batch_name)/checkpoint.tsv"
    previous_generation=$generation
    previous_device=$device
    previous_inode=$inode
    previous_offset=$offset
    load_checkpoint "$committed_path"

    [[ "$generation" == "$previous_generation" && "$device" == "$previous_device" && "$inode" == "$previous_inode" ]] \
        || fail "Committed batch does not match its source."
    (( offset > previous_offset )) || fail "Committed batch does not advance the checkpoint."
    save_checkpoint
done

archives_parse() {
    gawk \
        -v output_dir="$staging_dir" \
        -v start_offset="$offset" \
        -v last_complete="$last_complete" \
        -f "$parser_path"
}

archives_prepare
if (( archives_active )); then
    archives_collect http
    exit 0
fi

input_fd=$current_fd

if [[ "$device" != "$current_device" || "$inode" != "$current_inode" ]]; then
    input_fd=''
    source_dir=$(dirname -- "$source_path")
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

    [[ -n "$input_fd" ]] || fail "Previous source is missing, moved outside its directory, or compressed. Collection stopped to avoid hiding a gap."
fi

input_fd_path="/proc/$$/fd/$input_fd"
source_size=$(stat -Lc '%s' -- "$input_fd_path")

fingerprint() {
    local digest

    digest=$(dd \
        if="$input_fd_path" \
        bs=65536 \
        iflag=skip_bytes,count_bytes \
        skip="$1" \
        count="$2" \
        status=none | sha256sum) || return 1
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
        "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$generation" "$device" "$inode" "$offset" \
        >> "$state_dir/gaps.tsv"
    printf '%s\n' "Source was truncated or rewritten; a possible data gap was recorded." >&2

    generation=$(( generation + 1 ))
    offset=0
    anchor='-'
    save_checkpoint
fi

if (( offset == source_size )) && [[ "$input_fd" != "$current_fd" ]]; then
    previous_mtime=$(stat -Lc '%Y' -- "$input_fd_path")
    source_name=$(basename -- "$source_path")

    for candidate in "$source_dir/$source_name"*; do
        [[ -f "$candidate" ]] || continue
        read -r candidate_device candidate_inode candidate_mtime < <(stat -Lc '%d %i %Y' -- "$candidate")
        [[ "$candidate_device $candidate_inode" != "$device $inode" ]] || continue
        [[ "$candidate_device $candidate_inode" != "$current_device $current_inode" ]] || continue
        if archives_known_source "$candidate_device" "$candidate_inode"; then continue; fi

        (( candidate_mtime < previous_mtime )) \
            || fail "Additional rotated sources may contain unread records. Collection stopped instead of skipping them."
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
    printf 'read=0 accepted=0 rejected=0 remaining=0\n'
    exit 0
fi

read_bytes=$(( available_bytes < max_bytes ? available_bytes : max_bytes ))
batch_path="$data_dir/$(batch_name)"
staging_dir=$(mktemp -d "$data_dir/.pending.XXXXXX")
hash_before=$(fingerprint "$offset" "$read_bytes")
last_byte=$(dd \
    if="$input_fd_path" \
    bs=1 \
    skip="$(( offset + read_bytes - 1 ))" \
    count=1 \
    status=none | od -An -tu1)
last_complete=0
[[ "$last_byte" =~ ^[[:space:]]*10[[:space:]]*$ ]] && last_complete=1

dd \
    if="$input_fd_path" \
    bs=65536 \
    iflag=skip_bytes,count_bytes \
    skip="$offset" \
    count="$read_bytes" \
    status=none | awk \
        -v output_dir="$staging_dir" \
        -v start_offset="$offset" \
        -v last_complete="$last_complete" \
        -f "$parser_path"

hash_after=$(fingerprint "$offset" "$read_bytes")
[[ "$hash_before" == "$hash_after" ]] || fail "Source changed during reading; the batch was not committed."

IFS=$'\t' read -r consumed records accepted rejected last_timestamp < "$staging_dir/stats.tsv"

if (( consumed == 0 )); then
    (( read_bytes < max_bytes )) || fail "No complete record fits in MAX_BYTES; the checkpoint was not advanced."
    printf 'read=0 accepted=0 rejected=0 remaining=%s incomplete_tail=1\n' "$available_bytes"
    exit 0
fi

offset=$(( offset + consumed ))
anchor_length=$(( offset < 256 ? offset : 256 ))
anchor=$(fingerprint "$(( offset - anchor_length ))" "$anchor_length")
printf '%s\t%s\t%s\t%s\t%s\n' \
    "$generation" "$device" "$inode" "$offset" "$anchor" > "$staging_dir/checkpoint.tsv"
mv -T -- "$staging_dir" "$batch_path"
staging_dir=''
save_checkpoint

remaining_size=$(stat -Lc '%s' -- "$input_fd_path")
remaining=$(( remaining_size > offset ? remaining_size - offset : 0 ))

if [[ "$input_fd" != "$current_fd" ]]; then
    current_size=$(stat -Lc '%s' -- "$current_fd_path")
    remaining=$(( remaining + current_size ))
fi

printf 'read=%s accepted=%s rejected=%s remaining=%s last_timestamp=%s\n' \
    "$records" "$accepted" "$rejected" "$remaining" "$last_timestamp"

if (( rejected > 0 )); then
    printf '%s\n' "Malformed records were counted in the batch; rejected.tsv contains offsets and reasons, without source text." >&2
    exit 2
fi
