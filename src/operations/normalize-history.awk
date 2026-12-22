BEGIN {
    FS = OFS = "\t"
    split("read accepted events rejected ignored undated remaining rows batch_limit_reached incomplete_tail pending_record archive_bootstrap archive_files_remaining archive_remaining_bytes", names, " ")
    for (item in names) numeric_metrics[names[item]] = 1
}

function integer(value) {
    return value ~ /^(0|[1-9][0-9]{0,14})$/
}

function number(value) {
    return value ~ /^[0-9]+([.][0-9]+)?$/ && value + 0 <= 1000000000000
}

function epoch(value, fields) {
    split(value, fields, /[-T:Z]/)
    return mktime(fields[1] " " fields[2] " " fields[3] " " fields[4] " " fields[5] " " fields[6], 1)
}

function valid_time(value, fields, at) {
    if (!match(value, /^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z$/, fields)) return 0
    if (fields[1] + 0 < 1) return 0
    at = epoch(value)
    return strftime("%Y-%m-%dT%H:%M:%SZ", at, 1) == value
}

function valid_summary(value, fields, count, item, pair, seen) {
    if (value == "-") return 1
    count = split(value, fields, ";")
    for (item = 1; item <= count; item++) {
        if (split(fields[item], pair, "=") != 2 || (pair[1] in seen)) return 0
        seen[pair[1]] = 1
        if (pair[1] == "last_timestamp") {
            if (!valid_time(pair[2])) return 0
        } else if (pair[1] == "collector_exit") {
            if (!integer(pair[2]) || pair[2] + 0 > 255) return 0
        } else if (!(pair[1] in numeric_metrics) || !integer(pair[2])) return 0
    }
    return 1
}

function valid_run() {
    if (NF != 14 || $1 != "run-v1" || $3 != job_id \
        || $4 !~ /^[0-9]{1,20}-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/ \
        || !valid_time($6) || substr($6, 1, 10) != file_day \
        || !integer($8) || $8 + 0 != interval || !integer($9) || $9 + 0 != budget) return 0
    if ($5 != "-" && (!valid_time($5) || (epoch($5) - phase) % interval != 0)) return 0
    if ($2 == "start") return $7 == "-" && $10 == "-" && $11 == "started" && $12 == "-" && $13 == "-" && $14 == "-"
    if ($2 != "finish" || !valid_time($7) || !integer($10) || $10 + 0 > 255 \
        || !number($13) || !valid_summary($14)) return 0
    if ($7 < $6 && $12 != "clock_change") return 0
    if ($11 == "ok") return $10 + 0 == 0 && $12 == "none"
    if ($11 == "warning") return $10 + 0 == 2 && $12 == "collector_warning"
    if ($11 == "locked") return $10 + 0 == 75 && $12 ~ /^(wrapper_lock|collector_lock)$/
    if ($11 == "timeout") return $10 + 0 == 124 && $12 == "time_limit"
    if ($11 == "interrupted") return ($10 + 0 == 130 || $10 + 0 == 143) && $12 == "signal"
    if ($11 == "failed") return $10 + 0 != 0 \
        && $12 ~ /^(collector_exit|output_capture_failure|output_limit|output_parse_failure|plan_unavailable|plan_future|wrapper_exit|clock_change)$/
    return 0
}

function emit_run(fields, item) {
    printf "R"
    for (item = 3; item <= 14; item++) printf "\t%s", fields[item]
    printf "\n"
}

mode == "heartbeat" {
    if (NF != 7 || $1 != "heartbeat-v1" || $2 != role || !valid_time($3) || !valid_time($4) \
        || substr($4, 1, 10) != file_day || (epoch($3) - phase) % interval != 0 || $4 < $3 \
        || $5 !~ /^(unregistered|unreadable|empty|observed)$/ \
        || $7 !~ /^(active|inactive|failed|activating|deactivating|reloading|unknown)$/ \
        || ($5 == "observed" ? !valid_time($6) : $6 != "-")) {
        malformed++
    } else {
        print "H", $2, $3, $4, $5, $6, $7
    }
    next
}

mode == "runs" {
    if (!valid_run()) {
        malformed++
        next
    }
    id = $4
    if ($2 == "start") {
        if (id in starts) {
            if (starts[id] == $0) duplicates++
            else conflicted[id] = 1
        } else starts[id] = $0
    } else {
        if (id in finishes) {
            if (finishes[id] == $0) duplicates++
            else conflicted[id] = 1
        } else finishes[id] = $0
    }
}

END {
    if (mode == "runs") {
        for (id in finishes) if (!(id in starts)) malformed++
        for (id in starts) {
            if (id in conflicted) {
                conflicts++
                continue
            }
            split(starts[id], start_fields, FS)
            if (id in finishes) {
                split(finishes[id], fields, FS)
                if (fields[3] != start_fields[3] || fields[4] != start_fields[4] || fields[5] != start_fields[5] \
                    || fields[6] != start_fields[6] || fields[8] != start_fields[8] || fields[9] != start_fields[9]) {
                    conflicts++
                    continue
                }
                emit_run(fields)
            } else {
                start_fields[11] = "incomplete"
                start_fields[12] = "missing_finish"
                emit_run(start_fields)
            }
        }
    }
    if (malformed || conflicts || duplicates) print "D", job_id, malformed + 0, conflicts + 0, duplicates + 0
}
