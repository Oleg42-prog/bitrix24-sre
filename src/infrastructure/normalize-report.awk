BEGIN {
    FS = OFS = "\t"
    groups["host"] = "logical_cpus memory_total_kib swap_total_kib"
    groups["inventory_disk"] = "size_bytes rotational"
    groups["filesystem"] = "space_total_bytes space_used_bytes space_available_bytes inodes_total inodes_used inodes_free space_available_pct inodes_free_pct"
    groups["cpu"] = "usr_pct nice_pct sys_pct iowait_pct steal_pct irq_pct soft_pct guest_pct gnice_pct idle_pct"
    groups["queue"] = "runnable blocked load1 load5 load15"
    groups["memory"] = "free_kib available_kib used_kib used_pct buffers_kib cached_kib dirty_kib"
    groups["swap"] = "free_kib used_kib used_pct cached_kib in_pages_per_s out_pages_per_s"
    groups["disk"] = "iops read_kib_per_s write_kib_per_s discard_kib_per_s request_kib queue await_ms util_pct"
    groups["network"] = "rx_packets_per_s tx_packets_per_s rx_kib_per_s tx_kib_per_s util_pct rx_errors_per_s tx_errors_per_s collisions_per_s rx_drops_per_s tx_drops_per_s tx_carrier_per_s rx_frame_per_s rx_fifo_per_s tx_fifo_per_s"
    for (area in groups) {
        count = split(groups[area], names, " ")
        for (item = 1; item <= count; item++) allowed[area, names[item]] = 1
    }
}

function valid_time(value, fields, epoch) {
    if (!match(value, /^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z$/, fields) || fields[1] + 0 < 1) return 0
    epoch = mktime(fields[1] " " fields[2] " " fields[3] " " fields[4] " " fields[5] " " fields[6], 1)
    return strftime("%Y-%m-%dT%H:%M:%SZ", epoch, 1) == value
}

function encoded(value, remainder) {
    remainder = value
    gsub(/%[0-9A-F]{2}/, "", remainder)
    return length(value) > 0 && length(value) <= 4096 && value !~ /[^A-Za-z0-9_.~%+-]/ && remainder !~ /%/
}

function number(value, signed) {
    return value ~ (signed ? "^-?[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$" : "^[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$") && value + 0 <= 18446744073709551615 \
        && value + 0 >= (signed ? -18446744073709551615 : 0)
}

function valid_record(rate) {
    if (NF != 8 || !valid_time($2) || $3 != source_id) return 0

    if ($1 == "M") {
        if (!(($4, $6) in allowed) || !encoded($5) || !number($7, $4 == "filesystem" && $6 ~ /^space_available_/) \
            || $8 !~ /^[0-9]+$/ || $8 + 0 > 31536000) return 0
        rate = $4 ~ /^(cpu|disk|network)$/ || ($4 == "swap" && $6 ~ /_per_s$/)
        return rate ? $8 + 0 > 0 : $8 + 0 == 0
    }

    if ($1 == "I") {
        if (!encoded($5) || !encoded($7) || $8 != "-") return 0
        return ($4 == "host" && $6 ~ /^(kernel_release|architecture|virtualization)$/) \
            || ($4 == "filesystem" && $6 ~ /^(device|fstype)$/) || ($4 == "inventory_disk" && $6 == "device_type")
    }

    if ($1 == "E") return $4 == "system" && $5 ~ /^[0-9a-f]{32}$/ \
        && $6 ~ /^(boot_observed|boot_message|shutdown|oom|filesystem_error|device_error|kernel_fault)$/ \
        && $7 ~ /^(-|[0-7])$/ && $8 ~ /^[A-Za-z0-9_=;:.-]{1,2048}$/
    if ($1 == "B") return $4 == "system" && $5 == "-" && $6 == "sysstat_restart" && $7 == "-" && $8 == "-"
    if ($1 == "F") return $4 ~ /^(filesystem|inventory_disk)$/ && encoded($5) \
        && $6 ~ /^(mount_unavailable|disallowed_filesystem|df_error|mount_changed|invalid_df_response|inventory_error)$/ \
        && $7 ~ /^[0-9]{1,3}$/ && $8 == "-"
    return 0
}

{
    if (valid_record()) print $0
    else malformed++
}

END {
    if (expected_rows != "" && NR != expected_rows) {
        print "Infrastructure record count does not match metadata." > "/dev/stderr"
        exit 1
    }
    if (malformed) printf "D\t-\t%s\tinput\t-\tmalformed\t%.0f\t-\n", source_id, malformed
}
