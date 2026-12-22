#!/usr/bin/env bash

archives_options() {
    archives_option_count=0
    archives_requested=0
    archives_auto_requested=0
    archives_limit_requested=''
    archives_limit=2147483648
    archives_explicit=()
    archives_count=0
    archives_work_dir=''
    archives_payload=''
    archives_helper_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

    while (( $# > 0 )); do
        case "$1" in
            --include-archives)
                archives_requested=1
                archives_auto_requested=1
                shift
                archives_option_count=$(( archives_option_count + 1 ))
                ;;
            --archive)
                (( $# >= 2 )) || fail '--archive requires a file path.'
                archives_requested=1
                archives_explicit+=("$2")
                shift 2
                archives_option_count=$(( archives_option_count + 2 ))
                ;;
            --archive-max-bytes)
                (( $# >= 2 )) || fail '--archive-max-bytes requires a decoded byte limit.'
                archives_limit_requested=$2
                [[ "$2" =~ ^[1-9][0-9]{0,9}$ ]] && (( $2 <= 4294967296 )) \
                    || fail 'Archive decoded limit must be 1..4294967296 bytes.'
                archives_limit=$2
                shift 2
                archives_option_count=$(( archives_option_count + 2 ))
                ;;
            --)
                archives_option_count=$(( archives_option_count + 1 ))
                break
                ;;
            *) break ;;
        esac
    done
    if (( archives_auto_requested && ${#archives_explicit[@]} > 0 )); then
        fail 'Choose either automatic archive discovery or explicit --archive paths.'
    fi
}

archives_help() {
    printf '%s\n' \
        'Optional prefix: --include-archives [--archive-max-bytes N]' \
        'Or repeat --archive PATH in explicit oldest-to-newest order before positional arguments.' \
        'Archive bootstrap requires a new collector checkpoint; existing histories are never reset.' \
        'Automatic discovery accepts LOG.N[.gz] (descending N) or LOG-YYYYMMDD[.gz] (ascending date).' \
        'Mixed/unknown rotation names and duplicate rotation slots are refused; use explicit paths for other naming.' \
        'The initial archive list is persisted; later ordinary runs resume it without repeating the options.' \
        'Only sealed plain/gzip files beside LOG_PATH are accepted. Gzip input is never extracted to disk.' \
        'MAX_BYTES limits each decoded portion. Gzip is decoded from its beginning on every archive portion.' \
        'The per-archive decoded limit defaults to 2147483648 bytes; explicit maximum is 4294967296.' \
        'Missing/recompressed/changed pending inputs stop bootstrap rather than silently skip history.' \
        'This does not automatically add archives to an already running legacy source or reconstruct lost rotations.'
}

archives_cleanup() {
    archives_payload=''
    if [[ -n "${archives_work_dir:-}" ]]; then
        rm -f -- "$archives_work_dir/info.tsv" "$archives_work_dir/order.tsv"
        rmdir -- "$archives_work_dir"
        archives_work_dir=''
    fi
}

archives_signature() {
    stat -Lc $'%d\t%i\t%s\t%y\t%z' -- "$1"
}

archives_validate_path() {
    local original=$1 directory
    [[ "$original" != *$'\t'* && "$original" != *$'\n'* && "$original" != *$'\r'* \
        && ! -L "$original" && -f "$original" && -r "$original" ]] || fail 'Invalid archive file.'
    archives_valid_path=$(readlink -e -- "$original") || fail 'Cannot resolve archive file.'
    directory=$(dirname -- "$archives_valid_path")
    [[ "$directory" == "$(dirname -- "$source_path")" && "$archives_valid_path" != "$source_path" ]] \
        || fail 'Archives must be distinct files beside the current source.'
    case "$archives_valid_path" in
        *.gz) archives_valid_codec=gzip ;;
        *.xz|*.bz2|*.zst|*.zip) fail 'Only plain and gzip archives are supported.' ;;
        *) archives_valid_codec=plain ;;
    esac
}

archives_initialize() {
    local candidate suffix family='' key codec normalized date_text identity size mtime ctime index=0
    local header saved_path extra saved_index saved_device saved_inode saved_codec saved_size saved_mtime saved_ctime saved_file
    local -a files=() paths=()
    local -A identities=() slots=()
    archives_manifest="$state_dir/archives.tsv"

    if [[ ! -f "$archives_manifest" ]]; then
        if (( ! archives_requested )); then
            [[ -z "$archives_limit_requested" ]] || fail '--archive-max-bytes requires archive bootstrap.'
            return
        fi
        [[ ! -e "$checkpoint_path" ]] || fail 'Archive bootstrap requires a new source checkpoint; no existing history was changed.'
        shopt -s nullglob
        files=("$data_dir"/batch-*)
        (( ${#files[@]} == 0 )) || fail 'Archive bootstrap requires empty data for this source.'
        for tool in gzip base64 gawk head sort; do
            command -v "$tool" >/dev/null || fail "Archive tool is missing: $tool"
        done
        archives_work_dir=$(mktemp -d "${TMPDIR:-/tmp}/b24-archives.XXXXXX")
        if (( ${#archives_explicit[@]} > 0 )); then
            paths=("${archives_explicit[@]}")
        else
            : > "$archives_work_dir/order.tsv"
            for candidate in "$source_path"*; do
                [[ "$candidate" != "$source_path" ]] || continue
                [[ -f "$candidate" && ! -L "$candidate" ]] || fail 'Unsafe archive candidate.'
                suffix=${candidate#"$source_path"}
                suffix=${suffix%.gz}
                if [[ "$suffix" =~ ^\.(0|[1-9][0-9]{0,8})$ ]]; then
                    [[ -z "$family" || "$family" == numeric ]] || fail 'Mixed rotation naming; provide explicit --archive paths.'
                    family=numeric
                    key=${BASH_REMATCH[1]}
                    key=$(( 1000000000 - key ))
                elif [[ "$suffix" =~ ^-([0-9]{4})([0-9]{2})([0-9]{2})$ ]]; then
                    [[ -z "$family" || "$family" == dated ]] || fail 'Mixed rotation naming; provide explicit --archive paths.'
                    family=dated
                    date_text="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}"
                    normalized=$(date -u -d "$date_text" '+%Y-%m-%d' 2>/dev/null) || fail 'Invalid archive date.'
                    [[ "$normalized" == "$date_text" ]] || fail 'Invalid archive date.'
                    key=${suffix#-}
                else
                    fail 'Unknown rotation name; provide explicit --archive paths.'
                fi
                [[ -z "${slots[$key]:-}" ]] || fail 'Plain/gzip copies or duplicate rotation slots are ambiguous.'
                slots[$key]=1
                archives_validate_path "$candidate"
                printf '%s\t%s\n' "$key" "$archives_valid_path" >> "$archives_work_dir/order.tsv"
            done
            sort -n -k1,1 "$archives_work_dir/order.tsv" -o "$archives_work_dir/order.tsv"
            while IFS=$'\t' read -r key candidate; do paths+=("$candidate"); done < "$archives_work_dir/order.tsv"
        fi
        (( ${#paths[@]} <= 512 )) || fail 'At most 512 archive inputs may be queued.'
        state_temp=$(mktemp "$state_dir/.archives.XXXXXX")
        printf 'archives-v1\t%s\t%s\t%s\t%s\n' "$current_device" "$current_inode" "$archives_limit" "$source_path" > "$state_temp"
        for candidate in "${paths[@]}"; do
            archives_validate_path "$candidate"
            identity=$(stat -Lc '%d:%i' -- "$archives_valid_path")
            [[ "$identity" != "$current_device:$current_inode" && -z "${identities[$identity]:-}" ]] \
                || fail 'Archive inputs contain the same physical source more than once.'
            identities[$identity]=1
            IFS=$'\t' read -r saved_device saved_inode size mtime ctime < <(archives_signature "$archives_valid_path")
            index=$(( index + 1 ))
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$index" "$saved_device" "$saved_inode" "$archives_valid_codec" "$size" "$mtime" "$archives_valid_path" >> "$state_temp"
        done
        mv -f -- "$state_temp" "$archives_manifest"
        state_temp=''
        archives_cleanup
    fi

    exec {archives_list_fd}<"$archives_manifest"
    IFS=$'\t' read -r header archives_live_device archives_live_inode archives_limit saved_path extra <&"$archives_list_fd" \
        || fail 'Invalid archive manifest header.'
    [[ "$header" == archives-v1 && "$archives_live_device" =~ ^[0-9]+$ && "$archives_live_inode" =~ ^[0-9]+$ \
        && "$archives_limit" =~ ^[1-9][0-9]{0,9}$ && "$saved_path" == "$source_path" && -z "$extra" ]] \
        && (( archives_limit <= 4294967296 )) || fail 'Invalid archive manifest header.'
    archives_paths=()
    archives_devices=()
    archives_inodes=()
    archives_codecs=()
    archives_sizes=()
    archives_mtimes=()
    while IFS=$'\t' read -r saved_index saved_device saved_inode saved_codec saved_size saved_mtime saved_file extra <&"$archives_list_fd"; do
        archives_count=$(( archives_count + 1 ))
        [[ "$saved_index" == "$archives_count" && "$saved_device" =~ ^[0-9]+$ && "$saved_inode" =~ ^[0-9]+$ \
            && "$saved_size" =~ ^[0-9]+$ && "$saved_codec" =~ ^(plain|gzip)$ && "$saved_file" == /* \
            && -n "$saved_mtime" && -z "$extra" ]] && (( archives_count <= 512 )) || fail 'Invalid archive manifest record.'
        [[ "${saved_file%/*}" == "${source_path%/*}" && "$saved_file" != "$source_path" ]] \
            || fail 'Archive manifest points outside the source directory.'
        archives_paths[$archives_count]=$saved_file
        archives_devices[$archives_count]=$saved_device
        archives_inodes[$archives_count]=$saved_inode
        archives_codecs[$archives_count]=$saved_codec
        archives_sizes[$archives_count]=$saved_size
        archives_mtimes[$archives_count]=$saved_mtime
    done
    exec {archives_list_fd}<&-
    if (( ${#archives_explicit[@]} > 0 )); then
        (( ${#archives_explicit[@]} == archives_count )) || fail 'The archive input list is already fixed for this source.'
        for (( index=1; index<=archives_count; index++ )); do
            [[ $(readlink -m -- "${archives_explicit[$(( index - 1 ))]}") == "${archives_paths[$index]}" ]] \
                || fail 'The archive input list is already fixed for this source.'
        done
    fi
    if [[ -n "$archives_limit_requested" && "$archives_limit_requested" != "$archives_limit" ]]; then
        state_temp=$(mktemp "$state_dir/.archives.XXXXXX")
        gawk -v limit="$archives_limit_requested" 'BEGIN { FS=OFS="\t" } NR==1 { $4=limit } { print }' \
            "$archives_manifest" > "$state_temp"
        mv -f -- "$state_temp" "$archives_manifest"
        state_temp=''
        archives_limit=$archives_limit_requested
    fi
}

archives_initial_source() {
    if (( archives_count > 0 )); then
        device=${archives_devices[1]}
        inode=${archives_inodes[1]}
    elif [[ -f "$archives_manifest" ]]; then
        device=$archives_live_device
        inode=$archives_live_inode
    fi
}

archives_known_source() {
    local index
    for (( index=1; index<=archives_count && index<generation; index++ )); do
        if [[ "$1 $2" == "${archives_devices[$index]} ${archives_inodes[$index]}" ]]; then return 0; fi
    done
    return 1
}

archives_payload_range() {
    printf '%s' "$archives_payload" | base64 -d \
        | gawk -v mode=slice -v range_start="$1" -v range_end="$(( $1 + $2 ))" \
            -f "$archives_helper_dir/archive-window.awk"
}

archives_anchor() {
    local digest
    digest=$(archives_payload_range "$1" "$2" | sha256sum) || return 1
    printf '%s' "${digest%% *}"
}

archives_prepare() {
    local candidate identity actual_device actual_inode actual_size actual_mtime actual_ctime extra prefix length last_byte
    archives_active=0
    while (( generation <= archives_count )); do
        for tool in gzip base64 gawk head; do command -v "$tool" >/dev/null || fail "Archive tool is missing: $tool"; done
        [[ "$device $inode" == "${archives_devices[$generation]} ${archives_inodes[$generation]}" ]] \
            || fail 'Archive checkpoint does not match the persisted input list.'
        candidate=${archives_paths[$generation]}
        archives_input_fd=''
        shopt -s nullglob
        for candidate in "$candidate" "$(dirname -- "$source_path")/"*; do
            [[ -f "$candidate" && ! -L "$candidate" ]] || continue
            identity=$(stat -Lc '%d %i' -- "$candidate") || continue
            [[ "$identity" == "$device $inode" ]] || continue
            exec {archives_candidate_fd}<"$candidate"
            if [[ $(stat -Lc '%d %i' -- "/proc/$$/fd/$archives_candidate_fd") == "$device $inode" ]]; then
                archives_input_fd=$archives_candidate_fd
                break
            fi
            exec {archives_candidate_fd}<&-
        done
        [[ -n "$archives_input_fd" ]] || fail 'A pending archive is missing or was recompressed; bootstrap stopped.'
        archives_input_path="/proc/$$/fd/$archives_input_fd"
        archives_before=$(archives_signature "$archives_input_path")
        IFS=$'\t' read -r actual_device actual_inode actual_size actual_mtime actual_ctime <<< "$archives_before"
        [[ "$actual_size" == "${archives_sizes[$generation]}" && "$actual_mtime" == "${archives_mtimes[$generation]}" ]] \
            || fail 'A queued archive changed; no data was committed.'
        prefix=$(( offset < 256 ? offset : 256 ))
        archives_prefix=$prefix
        archives_work_dir=$(mktemp -d "${TMPDIR:-/tmp}/b24-archives.XXXXXX")
        if [[ "${archives_codecs[$generation]}" == gzip ]]; then
            archives_payload=$(gzip -cd -- "$archives_input_path" \
                | head -c "$(( archives_limit + 1 ))" \
                | gawk -v mode=inspect -v decoded_limit="$archives_limit" \
                    -v range_start="$(( offset - prefix ))" -v range_end="$(( offset + max_bytes ))" \
                    -v metadata_file="$archives_work_dir/info.tsv" -f "$archives_helper_dir/archive-window.awk" \
                | base64 -w0) || fail 'Archive decompression, integrity check or decoded byte limit failed.'
            IFS=$'\t' read -r archives_decoded_size archives_payload_size last_complete extra < "$archives_work_dir/info.tsv"
            [[ "$archives_decoded_size" =~ ^[0-9]+$ && "$archives_payload_size" =~ ^[0-9]+$ \
                && "$last_complete" =~ ^[01]$ && -z "$extra" ]] || fail 'Invalid archive decode metadata.'
            (( offset <= archives_decoded_size )) || fail 'Archive is shorter than its decoded checkpoint.'
            read_bytes=$(( archives_decoded_size - offset < max_bytes ? archives_decoded_size - offset : max_bytes ))
            (( archives_payload_size == prefix + read_bytes )) || fail 'Incomplete archive window.'
        else
            archives_decoded_size=$actual_size
            (( offset <= archives_decoded_size )) || fail 'Archive is shorter than its checkpoint.'
            read_bytes=$(( archives_decoded_size - offset < max_bytes ? archives_decoded_size - offset : max_bytes ))
            archives_payload=$(dd if="$archives_input_path" bs=65536 iflag=skip_bytes,count_bytes \
                skip="$(( offset - prefix ))" count="$(( prefix + read_bytes ))" status=none | base64 -w0)
            last_complete=0
            if (( read_bytes > 0 )); then
                last_byte=$(dd if="$archives_input_path" bs=1 skip="$(( offset + read_bytes - 1 ))" count=1 status=none | od -An -tu1)
                [[ "$last_byte" =~ ^[[:space:]]*10[[:space:]]*$ ]] && last_complete=1
            fi
        fi
        [[ $(archives_signature "$archives_input_path") == "$archives_before" ]] || fail 'Archive changed during decoding.'
        if (( offset > 0 )); then
            [[ $(archives_anchor 0 "$prefix") == "$anchor" ]] || fail 'Archive checkpoint fingerprint mismatch.'
        fi
        if (( offset < archives_decoded_size )); then
            archives_active=1
            return
        fi
        exec {archives_input_fd}<&-
        archives_cleanup
        generation=$(( generation + 1 ))
        if (( generation <= archives_count )); then
            device=${archives_devices[$generation]}
            inode=${archives_inodes[$generation]}
        else
            device=$archives_live_device
            inode=$archives_live_inode
        fi
        offset=0
        anchor='-'
        save_checkpoint
    done
}

archives_collect() {
    local mode=$1 consumed records accepted rejected ignored=0 last_timestamp undated=0 extra new_offset anchor_length pending
    staging_dir=$(mktemp -d "$data_dir/.pending.XXXXXX")
    archives_payload_range "$archives_prefix" "$read_bytes" | archives_parse
    if [[ "$mode" == http ]]; then
        IFS=$'\t' read -r consumed records accepted rejected last_timestamp extra < "$staging_dir/stats.tsv"
    else
        IFS=$'\t' read -r consumed records accepted rejected ignored last_timestamp undated extra < "$staging_dir/stats.tsv"
        undated=${undated:-0}
    fi
    for value in "$consumed" "$records" "$accepted" "$rejected" "$ignored" "$undated"; do
        [[ "$value" =~ ^(0|[1-9][0-9]{0,14})$ ]] || fail 'Invalid archive parser counters.'
    done
    [[ -z "$extra" ]] && (( records == accepted + rejected + ignored + undated && consumed <= read_bytes )) \
        || fail 'Inconsistent archive parser counters.'
    (( consumed > 0 )) || fail 'No complete archive record fits; increase MAX_BYTES or inspect an incomplete archive tail.'
    new_offset=$(( offset + consumed ))
    if (( new_offset < archives_decoded_size && read_bytes == archives_decoded_size - offset )); then
        fail 'Archive ends in an incomplete record; nothing from this portion was committed.'
    fi
    [[ $(archives_signature "$archives_input_path") == "$archives_before" ]] || fail 'Archive changed while parsing; nothing was committed.'
    anchor_length=$(( new_offset < 256 ? new_offset : 256 ))
    anchor=$(archives_anchor "$(( archives_prefix + consumed - anchor_length ))" "$anchor_length")
    printf '%s\t%s\t%s\t%s\t%s\n' "$generation" "$device" "$inode" "$new_offset" "$anchor" > "$staging_dir/checkpoint.tsv"
    mv -T -- "$staging_dir" "$data_dir/$(batch_name)"
    staging_dir=''
    offset=$new_offset
    save_checkpoint
    pending=$(( archives_count - generation + (offset < archives_decoded_size ? 1 : 0) ))
    printf 'read=%s ' "$records"
    if [[ "$mode" == http ]]; then printf 'accepted=%s ' "$accepted"; else printf 'events=%s ignored=%s undated=%s ' "$accepted" "$ignored" "$undated"; fi
    printf 'rejected=%s archive_bootstrap=1 archive_files_remaining=%s archive_remaining_bytes=%s last_timestamp=%s\n' \
        "$rejected" "$pending" "$(( archives_decoded_size - offset ))" "$last_timestamp"
    if (( rejected > 0 )); then return 2; fi
}
