#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export TZ=UTC
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/common.sh"

usage() {
    printf '%s\n' \
        'Usage: bash collect-host.sh SOURCE_ID STORAGE_PATH' \
        'An occasional inventory snapshot: online logical CPUs, total RAM/swap, kernel, architecture,' \
        'detected virtualization and block-device sizes/types. No serials, hostnames or process lists.' \
        'Requires gawk, jq, getconf and lsblk. Does not measure hypervisor CPU/RAM/IO quotas.' \
        'Exit: 0 saved snapshot, 2 saved read failure, 75 lock held. No periodic inventory is configured.'
}

if (( $# == 1 )) && [[ "$1" == --help ]]; then usage; exit 0; fi
if (( $# != 2 )); then usage >&2; exit 1; fi
for tool in gawk jq getconf lsblk; do command -v "$tool" >/dev/null || fail 'A required inventory tool is missing.'; done
init_storage host "$1" "$2"
bind_source "host-v1:$machine_id"
start_snapshot
cpus=$(getconf _NPROCESSORS_ONLN)
[[ "$cpus" =~ ^[1-9][0-9]{0,6}$ ]] || fail 'Invalid online CPU count.'
printf 'M\t%s\t%s\thost\tsystem\tlogical_cpus\t%s\t0\n' "$timestamp" "$source_id" "$cpus" >> "$staging_dir/records.tsv"

gawk -v t="$timestamp" -v s="$source_id" '
    $1 == "MemTotal:" || $1 == "SwapTotal:" {
        if (NF != 3 || $2 !~ /^[0-9]+$/ || $3 != "kB" || seen[$1]++) exit 1
        name = $1 == "MemTotal:" ? "memory_total_kib" : "swap_total_kib"
        printf "M\t%s\t%s\thost\tsystem\t%s\t%s\t0\n", t, s, name, $2
        found++
    }
    END { if (found != 2) exit 1 }
' /proc/meminfo >> "$staging_dir/records.tsv"

for item in kernel_release architecture; do
    if [[ "$item" == kernel_release ]]; then value=$(uname -r); else value=$(uname -m); fi
    value=$(jq -nr --arg value "$value" '$value | @uri')
    printf 'I\t%s\t%s\thost\tsystem\t%s\t%s\t-\n' "$timestamp" "$source_id" "$item" "$value" >> "$staging_dir/records.tsv"
done

virtualization=unknown
if command -v systemd-detect-virt >/dev/null; then
    code=0
    value=$(timeout --kill-after=1s 3s systemd-detect-virt 2>/dev/null) || code=$?
    if (( code == 0 || code == 1 )) && [[ "$value" =~ ^[a-z0-9_-]{1,40}$ ]]; then virtualization=$value; fi
fi
printf 'I\t%s\t%s\thost\tsystem\tvirtualization\t%s\t-\n' "$timestamp" "$source_id" "$virtualization" >> "$staging_dir/records.tsv"
code=0
timeout --kill-after=1s 5s lsblk --json --bytes --list --output NAME,TYPE,SIZE,ROTA 2>/dev/null \
    | head -c 1048577 > "$work_dir/disks.json" || code=$?

if (( code == 0 && $(stat -Lc '%s' -- "$work_dir/disks.json") <= 1048576 )) \
    && jq -r --arg t "$timestamp" --arg s "$source_id" '
        if (.blockdevices | type) != "array" then error("invalid inventory") else .blockdevices[] end
        | select(.type != "loop" and .type != "rom")
        | if (.name | type) != "string" or (.name | length) == 0
            or ((.size | tostring) | test("^[0-9]{1,20}$") | not)
            or ((.type | type) != "string") then error("invalid device") else . end
        | (.name | @uri) as $name
        | ["M", $t, $s, "inventory_disk", $name, "size_bytes", (.size | tostring), "0"],
          ["I", $t, $s, "inventory_disk", $name, "device_type", (.type | @uri), "-"],
          (if .rota == true or .rota == 1 or .rota == "1" then ["M", $t, $s, "inventory_disk", $name, "rotational", "1", "0"]
           elif .rota == false or .rota == 0 or .rota == "0" then ["M", $t, $s, "inventory_disk", $name, "rotational", "0", "0"]
           else empty end)
        | @tsv' "$work_dir/disks.json" > "$work_dir/disks.tsv"; then
    cat -- "$work_dir/disks.tsv" >> "$staging_dir/records.tsv"
else
    printf 'F\t%s\t%s\tinventory_disk\tsystem\tinventory_error\t1\t-\n' "$timestamp" "$source_id" >> "$staging_dir/records.tsv"
    outcome=partial
    reason=read_failures
    result_code=2
fi

publish_snapshot
[[ "$outcome" == ok ]] || exit 2
