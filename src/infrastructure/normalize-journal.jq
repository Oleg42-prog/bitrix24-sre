def category:
    if ._TRANSPORT == "kernel" then
        if .MESSAGE | test("out of memory:|oom-kill:|killed process [0-9]+|memory cgroup out of memory"; "i") then "oom"
        elif .MESSAGE | test("EXT[234]-fs.*(error|warning)|XFS.*(corrupt|error|shutdown)|BTRFS.*(error|corrupt)|remounting filesystem read-only"; "i") then "filesystem_error"
        elif .MESSAGE | test("I/O error|critical medium error|nvme.*(timeout|reset controller)|ata[0-9].*(error|failed)"; "i") then "device_error"
        elif .MESSAGE | test("kernel panic|Oops:|BUG:|general protection fault"; "i") then "kernel_fault"
        elif .MESSAGE | test("^Linux version ") then "boot_message"
        else "-" end
    elif ._PID == "1" then
        if .MESSAGE | test("shutting down|rebooting\\.|powering off|starting (reboot|power-off|halt)|reached target (reboot|power-off)"; "i") then "shutdown"
        else "-" end
    else "-" end;

if type != "object"
    or (.__CURSOR | type) != "string" or (.__CURSOR | test("^[A-Za-z0-9_=;:.-]{1,2048}$") | not)
    or (._BOOT_ID | type) != "string" or (._BOOT_ID | test("^[0-9a-f]{32}$") | not)
    or (.__REALTIME_TIMESTAMP | type) != "string" or (.__REALTIME_TIMESTAMP | test("^[0-9]{1,18}$") | not)
    or ((.__REALTIME_TIMESTAMP | tonumber) >= 253402300800000000)
then error("invalid journal metadata") else . end
| (.__REALTIME_TIMESTAMP | tonumber / 1000000 | floor | strftime("%Y-%m-%dT%H:%M:%SZ")) as $time
| (if (.PRIORITY | type) == "string" and (.PRIORITY | test("^[0-7]$")) then .PRIORITY else "-" end) as $priority
| (if (.MESSAGE | type) != "string" then "1" else "0" end) as $rejected
| (if $rejected == "0" then category else "-" end) as $category
| [.__CURSOR, ._BOOT_ID, $time, $priority, $category, $rejected] | @tsv
