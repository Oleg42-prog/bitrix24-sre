#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/common.sh"

usage() {
    printf '%s\n' \
        'Usage: bash collect-events.sh SOURCE_ID STORAGE_PATH START_UTC [MAX_ENTRIES]' \
        'START_UTC (YYYY-MM-DDTHH:MM:SSZ) is the initial history boundary; repeat the same value.' \
        'Reads the system journal: kernel messages OR PID 1. MAX_ENTRIES defaults to 1000 (max 10000).' \
        'An 8 MiB input cap and 15-second command timeout bound each read; lower MAX_ENTRIES if needed.' \
        'Saves categories, time, boot ID, priority and cursor, never raw messages or process details.' \
        'Recognizes OOM, device/filesystem errors, kernel faults and shutdown messages.' \
        'boot_observed marks the first observed entry of a boot, not its actual start time.' \
        'A missing saved cursor records a possible gap and stops; no automatic rewind or silent skipping.' \
        'Exit: 0 success, 2 unsupported message payloads counted, 75 lock held. Requires jq, gawk and journalctl.'
}

if (( $# == 1 )) && [[ "$1" == --help ]]; then usage; exit 0; fi
if (( $# < 3 || $# > 4 )); then usage >&2; exit 1; fi
validate_timestamp "$3"
initial_since=$3
max_entries=${4:-1000}
[[ "$max_entries" =~ ^[1-9][0-9]{0,4}$ ]] && (( max_entries <= 10000 )) || fail 'MAX_ENTRIES must be between 1 and 10000.'
for tool in jq gawk journalctl; do command -v "$tool" >/dev/null || fail 'A required journal tool is missing.'; done
init_storage events "$1" "$2"
bind_source "$(printf 'events-v1\t%s\t%s' "$machine_id" "$initial_since")"
checkpoint_path="$state_dir/checkpoint.tsv"

load_checkpoint() {
    local extra=''

    IFS=$'\t' read -r sequence cursor boot last_time extra < "$1"
    [[ "$sequence" =~ ^(0|[1-9][0-9]{0,14})$ && -z "$extra" ]] || fail 'Invalid journal checkpoint sequence.'

    if [[ "$sequence" == 0 ]]; then
        [[ "$cursor $boot $last_time" == '- - -' ]] || fail 'Invalid initial journal checkpoint.'
    else
        [[ "$cursor" =~ ^[A-Za-z0-9_=\;:.-]{1,2048}$ && "$boot" =~ ^[0-9a-f]{32}$ ]] || fail 'Invalid journal checkpoint cursor.'
        validate_timestamp "$last_time"
    fi
}

save_checkpoint() {
    state_temp=$(mktemp "$state_dir/.checkpoint.XXXXXX")
    printf '%s\t%s\t%s\t%s\n' "$sequence" "$cursor" "$boot" "$last_time" > "$state_temp"
    mv -f -- "$state_temp" "$checkpoint_path"
    state_temp=''
}

if [[ -f "$checkpoint_path" ]]; then
    load_checkpoint "$checkpoint_path"
else
    shopt -s nullglob
    existing=("$data_dir"/batch-*)
    (( ${#existing[@]} == 0 )) || fail 'Checkpoint is missing but journal batches exist.'
    sequence=0
    cursor='-'
    boot='-'
    last_time='-'
    save_checkpoint
fi

while [[ -d "$data_dir/batch-$(( sequence + 1 ))" ]]; do
    previous_sequence=$sequence
    previous_cursor=$cursor
    load_checkpoint "$data_dir/batch-$(( sequence + 1 ))/checkpoint.tsv"
    (( sequence == previous_sequence + 1 )) && [[ "$cursor" != "$previous_cursor" ]] || fail 'Invalid committed journal checkpoint.'
    save_checkpoint
done

start_snapshot
journal_args=(--system --quiet --no-pager --all --output=json \
    --output-fields=__CURSOR,__REALTIME_TIMESTAMP,_BOOT_ID,PRIORITY,MESSAGE,_TRANSPORT,_PID)
if [[ "$cursor" == '-' ]]; then
    journal_since=$(date -u -d "$initial_since" '+%Y-%m-%d %H:%M:%S UTC')
    journal_args+=(--since="$journal_since" --lines="$max_entries")
else
    journal_args+=(--cursor="$cursor" --lines="$(( max_entries + 1 ))")
fi
set +e
timeout --kill-after=2s 15s journalctl "${journal_args[@]}" '_TRANSPORT=kernel' + '_PID=1' 2>/dev/null \
    | head -c 8388609 > "$work_dir/journal.jsonl"
pipeline_status=("${PIPESTATUS[@]}")
set -e
(( $(stat -Lc '%s' -- "$work_dir/journal.jsonl") <= 8388608 )) || fail 'Journal response exceeds 8 MiB; lower MAX_ENTRIES. Nothing was committed.'
(( pipeline_status[0] == 0 && pipeline_status[1] == 0 )) || fail 'Cannot read the system journal; checkpoint was not advanced.'

if [[ "$cursor" != '-' ]]; then
    head -n 1 "$work_dir/journal.jsonl" > "$work_dir/first.json"
    if ! jq -e --arg cursor "$cursor" '.__CURSOR == $cursor' "$work_dir/first.json" >/dev/null 2>&1 \
        || [[ ! -s "$work_dir/first.json" ]]; then
        printf '%s\tcursor_unavailable\n' "$timestamp" >> "$state_dir/gaps.tsv"
        fail 'Saved cursor is unavailable; a possible gap was recorded. Collection stopped without advancing.'
    fi
    tail -n +2 "$work_dir/journal.jsonl" > "$work_dir/new.jsonl"
else
    cp -- "$work_dir/journal.jsonl" "$work_dir/new.jsonl"
fi

if [[ ! -s "$work_dir/new.jsonl" ]]; then
    printf 'read=0 events=0 ignored=0 rejected=0\n'
    exit 0
fi

jq -r -f "$script_dir/normalize-journal.jq" "$work_dir/new.jsonl" > "$work_dir/safe.tsv" 2>/dev/null \
    || fail 'Invalid journal JSON/metadata; checkpoint was not advanced.'
gawk -v source_id="$source_id" -v previous_cursor="$cursor" -v previous_boot="$boot" \
    -v output_dir="$staging_dir" -f "$script_dir/parse-journal.awk" "$work_dir/safe.tsv" \
    > "$staging_dir/records.tsv"
IFS=$'\t' read -r entries categorized ignored rejected events boot_changes < "$staging_dir/stats.tsv"
(( entries > 0 && entries <= max_entries )) || fail 'Unexpected journal entry count.'
IFS=$'\t' read -r cursor boot last_time < "$staging_dir/position.tsv"
validate_timestamp "$last_time"
sequence=$(( sequence + 1 ))
printf '%s\t%s\t%s\t%s\n' "$sequence" "$cursor" "$boot" "$last_time" > "$staging_dir/checkpoint.tsv"
rm -f -- "$staging_dir/position.tsv"
if (( rejected > 0 )); then outcome=partial; reason=unsupported_payloads; result_code=2; fi
batch_target="$data_dir/batch-$sequence"
publish_snapshot
save_checkpoint
printf 'read=%s events=%s ignored=%s rejected=%s batch_limit_reached=%s\n' \
    "$entries" "$events" "$ignored" "$rejected" "$(( entries == max_entries ))"
(( rejected == 0 )) || exit 2
