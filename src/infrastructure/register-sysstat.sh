#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/common.sh"

usage() {
    printf '%s\n' \
        'Usage: bash register-sysstat.sh SOURCE_ID SA_DIRECTORY STORAGE_PATH' \
        'Registers existing native sysstat history for read-only reporting; no history is copied to TSV.' \
        'The directory may contain saDD or saYYYYMMDD files. Compressed files are not read.' \
        'Does not install sysstat, run sadc/sa1, enable timers, create a second collector or set retention.' \
        'Configure the approved native collection separately (target interval: 10 seconds).' \
        'The report needs a compatible sadf supporting JSON; keep this metadata with saved data.'
}

if (( $# == 1 )) && [[ "$1" == --help ]]; then usage; exit 0; fi
if (( $# != 3 )); then usage >&2; exit 1; fi
sa_dir=$(readlink -f -- "$2")
[[ -d "$sa_dir" && -r "$sa_dir" && -x "$sa_dir" ]] || fail 'Cannot read the native sysstat directory.'
[[ "$sa_dir" != *$'\t'* && "$sa_dir" != *$'\n'* && "$sa_dir" != *$'\r'* ]] || fail 'Invalid sysstat directory path.'
init_storage sysstat "$1" "$3"
descriptor=$(printf 'sysstat-v1\t%s\t%s' "$machine_id" "$sa_dir")
bind_source "$descriptor"
if [[ -e "$data_dir/source.tsv" ]]; then
    saved=$(cat -- "$data_dir/source.tsv")
    [[ "$saved" == "$descriptor" ]] || fail 'The registered history metadata does not match its source.'
else
    state_temp=$(mktemp "$data_dir/.source.XXXXXX")
    printf '%s\n' "$descriptor" > "$state_temp"
    mv -f -- "$state_temp" "$data_dir/source.tsv"
    state_temp=''
fi
printf 'source=%s kind=sysstat status=registered collection=unchanged\n' "$source_id"
