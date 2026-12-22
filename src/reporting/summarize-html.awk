BEGIN {
    FS = OFS = "\t"
    step = period_seconds <= 21600 ? 60 : (period_seconds <= 86400 ? 300 : (period_seconds <= 604800 ? 900 : 3600))
    bucket_count = int((period_seconds + step - 1) / step)
    split("accepted_connections handled_connections requests total_kbytes questions queries connections aborted_connects aborted_clients connection_errors_max_connections slow_queries innodb_row_lock_waits innodb_row_lock_time bytes_received bytes_sent", names, " ")
    for (item in names) counter_names[names[item]] = 1
    for (item = 0; item < 32; item++) controls[sprintf("%c", item)] = sprintf("\\u%04x", item)
    if (mode != "http") read_http()
}

function quote(value, result, item, char) {
    result = "\""
    for (item = 1; item <= length(value); item++) {
        char = substr(value, item, 1)
        if (char == "\\") result = result "\\\\"
        else if (char == "\"") result = result "\\\""
        else if (char == "<") result = result "\\u003c"
        else if (char == ">") result = result "\\u003e"
        else if (char == "&") result = result "\\u0026"
        else if (char in controls) result = result controls[char]
        else result = result char
    }
    return result "\""
}

function numeric(value) {
    return sprintf("%.12g", value + 0)
}

function epoch(value, fields) {
    split(value, fields, /[-T:Z]/)
    return mktime(fields[1] " " fields[2] " " fields[3] " " fields[4] " " fields[5] " " fields[6], 1)
}

function valid_time(value, fields, at) {
    if (!match(value, /^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z$/, fields) || fields[1] + 0 < 1) return 0
    at = epoch(value)
    return strftime("%Y-%m-%dT%H:%M:%SZ", at, 1) == value
}

function bucket(at) {
    return int((at - start_epoch) / step)
}

function valid_http(count, timestamp, status, duration, path) {
    return (count == 3 || count == 4) && valid_time(timestamp) && status ~ /^[0-9]{3}$/ \
        && duration ~ /^[0-9]+([.][0-9]+)?$/ \
        && (count == 3 || path == "-" || (path ~ /^\// && path !~ /[?#[:space:][:cntrl:]]/))
}

function read_http(line, fields, count, at, group, b, key, quantile, rank, pass, path, slot) {
    for (pass = 1; pass <= 2; pass++) {
        while ((getline line < http_file) > 0) {
            count = split(line, fields, "\t")
            if (!valid_http(count, fields[1], fields[2], fields[3], fields[4])) {
                if (pass == 1) quality["http_malformed"]++
                continue
            }
            if (fields[1] < start_utc || fields[1] >= end_utc) continue
            at = epoch(fields[1])
            b = bucket(at)
            group = fields[2] ~ /^[23]/ ? "success" : (fields[2] ~ /^[45]/ ? "failure" : "other")
            path = count == 4 && fields[4] != "-" ? fields[4] : ""
            if (pass == 1) {
                http_count++
                http_status[fields[2]]++
                http_groups[group]++
                http_buckets[b]++
                http_group_buckets[group][b]++
                key = fields[2] ~ /^[2345]/ ? substr(fields[2], 1, 1) "xx" : "other"
                http_classes[key][b]++
                if (http_first == "" || fields[1] < http_first) http_first = fields[1]
                if (http_last == "" || fields[1] > http_last) http_last = fields[1]
                if (path != "") {
                    http_path_count++
                    http_paths[path]++
                    http_path_sums[path] += fields[3]
                    http_path_max[path] = fields[3] + 0
                    if (group == "failure") http_path_failures[path]++
                    slot = (http_path_count - 1) % 20
                    http_slowest[slot]["time"] = fields[1]
                    http_slowest[slot]["status"] = fields[2]
                    http_slowest[slot]["duration"] = fields[3]
                    http_slowest[slot]["path"] = path
                }
            } else {
                http_seen[group]++
                http_bucket_seen[group][b]++
                if (path != "") http_path_seen[path]++
                for (quantile = 50; quantile <= 99; quantile = quantile == 50 ? 95 : (quantile == 95 ? 99 : 100)) {
                    rank = int((http_groups[group] * quantile + 99) / 100)
                    if (http_seen[group] == rank) http_quantiles[group][quantile] = fields[3] + 0
                    rank = int((http_group_buckets[group][b] * quantile + 99) / 100)
                    if (http_bucket_seen[group][b] == rank) http_bucket_quantiles[group][quantile][b] = fields[3] + 0
                    if (path != "") {
                        rank = int((http_paths[path] * quantile + 99) / 100)
                        if (http_path_seen[path] == rank) http_path_quantiles[path][quantile] = fields[3] + 0
                    }
                }
            }
        }
        close(http_file)
    }
    for (path in http_paths) {
        if (http_paths[path] < 2) continue
        http_repeated_paths[path] = 1
        http_path_ranks["p95"][path] = http_path_quantiles[path][95]
        http_path_ranks["mean"][path] = http_path_sums[path] / http_paths[path]
        http_path_ranks["max"][path] = http_path_max[path]
        http_path_ranks["count"][path] = http_paths[path]
    }
}

function add_stat(group, name, value, at, weight, interval, metric, b, from, to, span, part_weight) {
    metric = group SUBSEP name
    metric_names[group][name] = 1
    if (!(metric in counts) || value < minima[metric]) minima[metric] = value
    if (!(metric in counts) || value > maxima[metric]) maxima[metric] = value
    counts[metric]++
    latest[metric] = value
    latest_at[metric] = at
    sums[metric] += value * weight
    weights[metric] += weight
    if (interval > 0) {
        rate_metrics[metric] = 1
        observed[metric] += interval
        if (interval > largest_interval[metric]) largest_interval[metric] = interval
        from = at - interval
        while (from < at) {
            b = bucket(from)
            to = start_epoch + (b + 1) * step
            if (to > at) to = at
            span = to - from
            part_weight = weight * span / interval
            bucket_sums[metric][b] += value * part_weight
            bucket_weights[metric][b] += part_weight
            bucket_observed[metric][b] += span
            from = to
        }
    } else {
        b = bucket(at)
        bucket_sums[metric][b] += value * weight
        bucket_weights[metric][b] += weight
    }
}

function finish_status(group, at, dt, name, reset, value, metric) {
    if (status_identity == "") return
    group = "app" SUBSEP status_source SUBSEP status_kind
    app_sources[group] = status_source
    app_kinds[group] = status_kind
    at = epoch(status_time)
    if (at >= end_epoch) { delete status_values; return }
    if (status_conflict) {
        quality["status_conflicts"]++
        previous_valid[group] = 0
        delete status_values
        return
    }
    if (status_outcome != "ok") {
        if (at >= start_epoch) app_failures[group]++
        previous_valid[group] = 0
        delete status_values
        return
    }
    dt = at - previous_time[group]
    reset = 0
    if (previous_valid[group]) {
        if ("server_uuid" in status_values && status_values["server_uuid"] != previous_values[group]["server_uuid"]) reset = 1
        if ("uptime" in status_values && status_values["uptime"] + 0 < previous_values[group]["uptime"] + dt - 2) reset = 1
        for (name in status_values) {
            if (name in counter_names && name in previous_values[group] \
                && status_values[name] + 0 < previous_values[group][name] + 0) reset = 1
        }
    }
    if (at >= start_epoch) {
        app_samples[group]++
        if (reset) app_resets[group]++
        if (previous_valid[group] && dt > 90) app_gaps[group]++
        for (name in status_values) {
            if (name == "server_uuid" || name == "uptime") continue
            value = status_values[name] + 0
            if (!(name in counter_names)) {
                add_stat(group, name, value, at, 1, 0)
            } else if (previous_valid[group] && !reset && dt > 0 && dt <= 90 \
                && previous_time[group] >= start_epoch && name in previous_values[group]) {
                value = (value - previous_values[group][name]) / dt
                add_stat(group, name "_per_s", value, at, dt, dt)
            }
        }
        if (status_kind == "mysql" && status_values["max_connections"] + 0 > 0) {
            add_stat(group, "connections_pct", status_values["threads_connected"] / status_values["max_connections"] * 100, at, 1, 0)
        }
        if (status_kind == "apache" && "max_workers" in status_values) {
            add_stat(group, "workers_busy_pct", status_values["busy_workers"] / status_values["max_workers"] * 100, at, 1, 0)
        }
    }
    delete previous_values[group]
    for (name in status_values) previous_values[group][name] = status_values[name]
    previous_time[group] = at
    previous_valid[group] = 1
    delete status_values
}

function finish_native(group, at, name, metric, value, interval, weight) {
    if (native_identity == "") return
    group = "native" SUBSEP native_area SUBSEP native_entity
    at = epoch(native_time)
    if (at < start_epoch || at >= end_epoch) { delete native_values; delete native_intervals; return }
    for (name in native_values) {
        metric = group SUBSEP name
        value = native_values[name] + 0
        interval = native_intervals[name] + 0
        if (interval > 0 && at - interval < start_epoch) { quality["native_boundary_intervals"]++; continue }
        if (interval > 0 && metric in interval_end && at - interval < interval_end[metric]) {
            quality["native_overlaps"]++
            continue
        }
        if (interval > 0) interval_end[metric] = at
        weight = interval > 0 ? interval : 1
        if (native_area == "disk" && name ~ /^(await_ms|request_kib)$/) {
            weight = "iops" in native_values ? native_values["iops"] * interval : 0
        }
        native_groups[group] = 1
        native_areas[group] = native_area
        native_entities[group] = native_entity
        add_stat(group, name, value, at, weight, interval)
    }
    delete native_values
    delete native_intervals
}

mode == "http" {
    if (!valid_http(NF, $1, $2, $3, $4)) {
        bad_http++
    } else if ($1 >= start_utc && $1 < end_utc) {
        print
    }
    next
}

$1 == "QH" { quality["http_rejected"] += $3; next }
$1 == "QG" { gap_counts[$3] += $4; next }
$1 == "QI" { quality[$3] += $4; next }
$1 == "QL" {
    log_rejected[$3] += $4
    log_undated[$3] += $5
    next
}
$1 == "D" { quality["application_malformed"] += $5; next }
$1 == "ID" { quality["infrastructure_malformed"] += $7; next }
$1 == "AD" { quality["availability_malformed"] += $5; next }
$1 == "OD" {
    quality["operations_malformed"] += $3
    quality["operations_conflicts"] += $4
    next
}
$1 == "OJ" {
    jobs[$3] = 1
    job_interval[$3] = $4
    job_budget[$3] = $5
    next
}
$1 == "OR" {
    job = $2
    started = epoch($5)
    if (started >= end_epoch) next
    jobs[job] = 1
    job_interval[job] = $7
    job_budget[job] = $8
    finished = $6 == "-" ? started : epoch($6)
    if (finished >= end_epoch) next
    if (started >= start_epoch) job_outcomes[job][$10]++
    if (!(job in job_attempt_at) || started > job_attempt_at[job] || (started == job_attempt_at[job] && $3 > job_attempt_id[job])) {
        job_attempt_at[job] = started
        job_attempt_id[job] = $3
        job_outcome[job] = $10
    }
    if ($10 ~ /^(ok|warning)$/ && (!(job in job_completion) || finished >= job_completion[job])) {
        job_completion[job] = finished
        delete job_counters[job]
        size = split($13, summary_fields, ";")
        for (item = 1; item <= size; item++) {
            if (split(summary_fields[item], pair, "=") == 2) job_counters[job][pair[1]] = pair[2]
        }
    }
    next
}
$1 == "AS" { availability_sources[$3] = 1; next }
$1 == "AR" {
    availability_sources[$3] = 1
    key = $3 SUBSEP $4 SUBSEP epoch($2)
    state = $5
    reason = $6
    if (epoch($7) > end_epoch) { state = "Unknown"; reason = "result_after_period" }
    if (key in availability_states && (availability_states[key] != state || availability_reasons[key] != reason)) {
        state = "Unknown"
        reason = "conflicting_results"
        quality["availability_conflicts"]++
    }
    availability_states[key] = state
    availability_reasons[key] = reason
    next
}
$1 == "U" {
    undated_counts[$3 SUBSEP $5] += $6
    next
}
$1 == "S" {
    identity = $2 SUBSEP $3 SUBSEP $4
    if (identity != status_identity) {
        finish_status()
        status_identity = identity
        status_time = $2
        status_source = $3
        status_kind = $4
        status_outcome = $5
        status_reason = $6
        status_conflict = 0
    }
    if ($5 != status_outcome || $6 != status_reason) status_conflict = 1
    if ($8 != "-") {
        if ($8 in status_values && status_values[$8] != $9) status_conflict = 1
        status_values[$8] = $9
    }
    next
}
$1 == "IM" && $4 == "host" && $2 < end_utc {
    inventory[$6] = $7 + 0
    inventory_at = $2
    next
}
$1 == "II" && $4 == "filesystem" && $2 < end_utc {
    descriptions[$5][$6] = $7
    next
}
$1 == "IM" {
    if ($4 !~ /^(cpu|queue|memory|swap|disk|network|filesystem)$/ || ($4 == "cpu" && $5 != "all")) next
    identity = $2 SUBSEP $3 SUBSEP $4 SUBSEP $5
    if (identity != native_identity) {
        finish_native()
        native_identity = identity
        native_time = $2
        native_area = $4
        native_entity = $5
    }
    if ($6 in native_values && (native_values[$6] != $7 || native_intervals[$6] != $8)) {
        fatal = 1
        print "Conflicting native measurements; refusing an ambiguous report." > "/dev/stderr"
        exit 1
    }
    native_values[$6] = $7
    native_intervals[$6] = $8
    next
}
$1 == "IF" && $2 >= start_utc && $2 < end_utc { quality["infrastructure_read_failures"]++; next }
$2 < start_utc || $2 >= end_utc { next }
$1 == "E" {
    key = $3 SUBSEP $4
    log_sources[key] = $3
    log_kinds[key] = $4
    log_counts[key]++
    log_categories[key][$5 SUBSEP $6]++
    b = bucket(epoch($2))
    log_buckets[key][b]++
    if ($4 == "mysql_slow") {
        slow_count[key]++
        slow_sum[key] += $7
        if ($7 + 0 > slow_max[key]) slow_max[key] = $7 + 0
        slow_lock[key] += $8
        slow_rows[key] += $9
        slow_bucket_count[key][b]++
        slow_bucket_sum[key][b] += $7
        if ($7 + 0 > slow_bucket_max[key][b]) slow_bucket_max[key][b] = $7 + 0
    }
    next
}
$1 == "IE" {
    os_events[$6]++
    next
}

function emit_metric(group, name, metric, b, comma) {
    metric = group SUBSEP name
    printf "{\"last\":%s,\"min\":%s,\"max\":%s,\"mean\":%s,\"samples\":%.0f,\"last_at\":%.0f,\"observed_s\":%.0f,\"largest_interval_s\":%.0f,\"series\":[", \
        numeric(latest[metric]), numeric(minima[metric]), numeric(maxima[metric]), \
        (weights[metric] > 0 ? numeric(sums[metric] / weights[metric]) : "null"), counts[metric], latest_at[metric], observed[metric], largest_interval[metric]
    for (b = 0; b < bucket_count; b++) {
        printf "%s%s", (b ? "," : ""), (bucket_weights[metric][b] > 0 ? numeric(bucket_sums[metric][b] / bucket_weights[metric][b]) : "null")
    }
    printf "],\"coverage\":["
    for (b = 0; b < bucket_count; b++) {
        printf "%s%s", (b ? "," : ""), (rate_metrics[metric] ? numeric(bucket_observed[metric][b]) : "null")
    }
    printf "]}"
}

function emit_metrics(group, count, order, item, name) {
    printf "{"
    count = group in metric_names ? asorti(metric_names[group], order) : 0
    for (item = 1; item <= count; item++) {
        name = order[item]
        printf "%s%s:", (item > 1 ? "," : ""), quote(name)
        emit_metric(group, name)
    }
    printf "}"
}

function emit_http(b, group, group_number, q, classes, item, count, order, duration) {
    printf "\"http\":{\"count\":%.0f,\"first\":%s,\"last\":%s,\"success_pct\":%s,\"latency\":{", \
        http_count, quote(http_first), quote(http_last), (http_count > 0 ? numeric(http_groups["success"] / http_count * 100) : "null")
    for (group_number = 1; group_number <= 2; group_number++) {
        group = group_number == 1 ? "success" : "failure"
        printf "%s%s:{\"count\":%.0f", (group_number > 1 ? "," : ""), quote(group), http_groups[group]
        for (q = 50; q <= 99; q = q == 50 ? 95 : (q == 95 ? 99 : 100)) {
            printf ",\"p%s\":%s", q, (http_groups[group] > 0 ? numeric(http_quantiles[group][q]) : "null")
        }
        printf "}"
    }
    printf "},\"statuses\":["
    count = asorti(http_status, order)
    for (item = 1; item <= count; item++) printf "%s[%s,%.0f]", (item > 1 ? "," : ""), quote(order[item]), http_status[order[item]]
    printf "],\"series\":{\"rps\":["
    for (b = 0; b < bucket_count; b++) {
        duration = b == bucket_count - 1 ? end_epoch - start_epoch - b * step : step
        printf "%s%s", (b ? "," : ""), (http_buckets[b] > 0 ? numeric(http_buckets[b] / duration) : "null")
    }
    split("2xx 3xx 4xx 5xx other", classes, " ")
    for (item = 1; item <= 5; item++) {
        printf "],%s:[", quote(classes[item])
        for (b = 0; b < bucket_count; b++) {
            duration = b == bucket_count - 1 ? end_epoch - start_epoch - b * step : step
            printf "%s%s", (b ? "," : ""), (http_buckets[b] > 0 ? numeric(http_classes[classes[item]][b] / duration) : "null")
        }
    }
    for (group_number = 1; group_number <= 2; group_number++) {
        group = group_number == 1 ? "success" : "failure"
        for (q = 50; q <= 99; q = q == 50 ? 95 : (q == 95 ? 99 : 100)) {
            printf "],%s:[", quote(group "_p" q)
            for (b = 0; b < bucket_count; b++) {
                printf "%s%s", (b ? "," : ""), (http_group_buckets[group][b] > 0 ? numeric(http_bucket_quantiles[group][q][b]) : "null")
            }
        }
    }
    printf "]}"
    emit_http_paths()
    printf "}"
}

function compare_http_paths(left, left_value, right, right_value) {
    if (left_value != right_value) return left_value > right_value ? -1 : 1
    if (http_paths[left] != http_paths[right]) return http_paths[left] > http_paths[right] ? -1 : 1
    return left < right ? -1 : (left > right ? 1 : 0)
}

function emit_http_paths(item, slot, count, rank_number, ranks, name, order, path, q) {
    printf ",\"paths\":{\"count\":%.0f,\"missing\":%.0f,\"unique\":%.0f,\"repeated\":%.0f,\"slowest\":[", \
        http_path_count, http_count - http_path_count, length(http_paths), length(http_repeated_paths)
    count = http_path_count < 20 ? http_path_count : 20
    for (item = 0; item < count; item++) {
        slot = (http_path_count - item - 1) % 20
        printf "%s{\"time\":%s,\"status\":%s,\"duration\":%s,\"path\":%s}", (item ? "," : ""), \
            quote(http_slowest[slot]["time"]), quote(http_slowest[slot]["status"]), \
            numeric(http_slowest[slot]["duration"]), quote(http_slowest[slot]["path"])
    }
    printf "],\"rankings\":{"
    split("p95 mean max count", ranks, " ")
    for (rank_number = 1; rank_number <= 4; rank_number++) {
        name = ranks[rank_number]
        count = name in http_path_ranks ? asorti(http_path_ranks[name], order, "compare_http_paths") : 0
        printf "%s%s:[", (rank_number > 1 ? "," : ""), quote(name)
        for (item = 1; item <= count && item <= 20; item++) {
            path = order[item]
            printf "%s{\"path\":%s,\"count\":%.0f,\"mean\":%s,\"max\":%s,\"failure_pct\":%s", \
                (item > 1 ? "," : ""), quote(path), http_paths[path], \
                numeric(http_path_sums[path] / http_paths[path]), numeric(http_path_max[path]), \
                numeric(http_path_failures[path] / http_paths[path] * 100)
            for (q = 50; q <= 99; q = q == 50 ? 95 : (q == 95 ? 99 : 100)) {
                printf ",\"p%s\":%s", q, numeric(http_path_quantiles[path][q])
            }
            printf "}"
        }
        printf "]"
    }
    printf "}}"
}

function emit_availability(count, order, source_number, probe_number, source, probe, slot, from, to, key, state, reason, comma, run_from, run_to, run_state, run_reason, available, unavailable, unknown, emitted) {
    printf ",\"availability\":["
    count = asorti(availability_sources, order)
    emitted = 0
    for (source_number = 1; source_number <= count; source_number++) {
        source = order[source_number]
        for (probe_number = 1; probe_number <= 2; probe_number++) {
            probe = probe_number == 1 ? "public" : "profile"
            printf "%s{\"source\":%s,\"probe\":%s,\"timeline\":[", (emitted++ ? "," : ""), quote(source), quote(probe)
            available = unavailable = unknown = comma = 0
            run_state = ""
            for (slot = int(start_epoch / 60) * 60; slot < end_epoch; slot += 60) {
                from = slot < start_epoch ? start_epoch : slot
                to = slot + 60 > end_epoch ? end_epoch : slot + 60
                key = source SUBSEP probe SUBSEP slot
                state = key in availability_states ? availability_states[key] : "Unknown"
                reason = key in availability_reasons ? availability_reasons[key] : "missing_run"
                if (state == "Available") available += to - from
                else if (state == "Unavailable") unavailable += to - from
                else unknown += to - from
                if (run_state != "" && (state != run_state || reason != run_reason)) {
                    printf "%s[%.0f,%.0f,%s,%s]", (comma++ ? "," : ""), run_from, from, quote(run_state), quote(run_reason)
                    run_state = ""
                }
                if (run_state == "") { run_from = from; run_state = state; run_reason = reason }
                run_to = to
            }
            if (run_state != "") printf "%s[%.0f,%.0f,%s,%s]", (comma++ ? "," : ""), run_from, run_to, quote(run_state), quote(run_reason)
            printf "],\"available_s\":%.0f,\"unavailable_s\":%.0f,\"unknown_s\":%.0f}", available, unavailable, unknown
        }
    }
    printf "]"
}

function emit_applications(count, order, item, key) {
    printf ",\"applications\":["
    count = asorti(app_sources, order)
    for (item = 1; item <= count; item++) {
        key = order[item]
        printf "%s{\"source\":%s,\"kind\":%s,\"samples\":%.0f,\"failures\":%.0f,\"resets\":%.0f,\"long_intervals\":%.0f,\"metrics\":", \
            (item > 1 ? "," : ""), quote(app_sources[key]), quote(app_kinds[key]), app_samples[key], app_failures[key], app_resets[key], app_gaps[key]
        emit_metrics(key)
        printf "}"
    }
    printf "]"
}

function emit_native(count, order, item, key, names, name_count, name_number, entity) {
    printf ",\"infrastructure\":["
    count = asorti(native_groups, order)
    for (item = 1; item <= count; item++) {
        key = order[item]
        entity = native_entities[key]
        printf "%s{\"area\":%s,\"entity\":%s,\"descriptions\":{", \
            (item > 1 ? "," : ""), quote(native_areas[key]), quote(entity)
        name_count = entity in descriptions ? asorti(descriptions[entity], names) : 0
        for (name_number = 1; name_number <= name_count; name_number++) {
            printf "%s%s:%s", (name_number > 1 ? "," : ""), quote(names[name_number]), quote(descriptions[entity][names[name_number]])
        }
        printf "},\"metrics\":"
        emit_metrics(key)
        printf "}"
    }
    printf "]"
}

function emit_logs(count, order, item, key, categories, category_count, category_number, fields, b) {
    printf ",\"logs\":["
    count = asorti(log_sources, order)
    for (item = 1; item <= count; item++) {
        key = order[item]
        printf "%s{\"source\":%s,\"kind\":%s,\"count\":%.0f,\"categories\":[", \
            (item > 1 ? "," : ""), quote(log_sources[key]), quote(log_kinds[key]), log_counts[key]
        category_count = asorti(log_categories[key], categories)
        for (category_number = 1; category_number <= category_count; category_number++) {
            split(categories[category_number], fields, SUBSEP)
            printf "%s[%s,%s,%.0f]", (category_number > 1 ? "," : ""), quote(fields[1]), quote(fields[2]), log_categories[key][categories[category_number]]
        }
        printf "],\"series\":["
        for (b = 0; b < bucket_count; b++) printf "%s%.0f", (b ? "," : ""), log_buckets[key][b]
        printf "]"
        if (slow_count[key] > 0) {
            printf ",\"slow\":{\"count\":%.0f,\"mean_s\":%s,\"max_s\":%s,\"lock_sum_s\":%s,\"rows_examined\":%s,\"mean_series\":[", \
                slow_count[key], numeric(slow_sum[key] / slow_count[key]), numeric(slow_max[key]), numeric(slow_lock[key]), numeric(slow_rows[key])
            for (b = 0; b < bucket_count; b++) {
                printf "%s%s", (b ? "," : ""), (slow_bucket_count[key][b] > 0 ? numeric(slow_bucket_sum[key][b] / slow_bucket_count[key][b]) : "null")
            }
            printf "],\"max_series\":["
            for (b = 0; b < bucket_count; b++) {
                printf "%s%s", (b ? "," : ""), (slow_bucket_count[key][b] > 0 ? numeric(slow_bucket_max[key][b]) : "null")
            }
            printf "]}"
        }
        printf "}"
    }
    printf "]"
}

function emit_operations(count, order, item, job, names, name_count, name_number, stale) {
    printf ",\"operations\":["
    count = asorti(jobs, order)
    for (item = 1; item <= count; item++) {
        job = order[item]
        stale = 2 * job_interval[job] + job_budget[job] + 5
        printf "%s{\"job\":%s,\"last_attempt\":%s,\"last_completion\":%s,\"last_outcome\":%s,\"stale_after_s\":%.0f,\"remaining\":%s,\"batch_limit\":%s,\"archive_bootstrap\":%s,\"archive_files_remaining\":%s,\"archive_remaining_bytes\":%s,\"outcomes\":{", \
            (item > 1 ? "," : ""), quote(job), (job in job_attempt_at ? numeric(job_attempt_at[job]) : "null"), \
            (job in job_completion ? numeric(job_completion[job]) : "null"), quote(job_outcome[job]), stale, \
            (job in job_counters && "remaining" in job_counters[job] ? numeric(job_counters[job]["remaining"]) : "null"), \
            (job in job_counters && "batch_limit_reached" in job_counters[job] ? numeric(job_counters[job]["batch_limit_reached"]) : "null"), \
            (job in job_counters && "archive_bootstrap" in job_counters[job] ? numeric(job_counters[job]["archive_bootstrap"]) : "null"), \
            (job in job_counters && "archive_files_remaining" in job_counters[job] ? numeric(job_counters[job]["archive_files_remaining"]) : "null"), \
            (job in job_counters && "archive_remaining_bytes" in job_counters[job] ? numeric(job_counters[job]["archive_remaining_bytes"]) : "null")
        name_count = job in job_outcomes ? asorti(job_outcomes[job], names) : 0
        for (name_number = 1; name_number <= name_count; name_number++) {
            printf "%s%s:%.0f", (name_number > 1 ? "," : ""), quote(names[name_number]), job_outcomes[job][names[name_number]]
        }
        printf "}}"
    }
    printf "]"
}

function emit_quality(count, order, item, key, fields, source_count, sources) {
    printf ",\"quality\":{\"counters\":{"
    count = asorti(quality, order)
    for (item = 1; item <= count; item++) printf "%s%s:%.0f", (item > 1 ? "," : ""), quote(order[item]), quality[order[item]]
    printf "},\"gaps\":{"
    count = asorti(gap_counts, order)
    for (item = 1; item <= count; item++) printf "%s%s:%.0f", (item > 1 ? "," : ""), quote(order[item]), gap_counts[order[item]]
    printf "},\"rejected_logs\":{"
    count = asorti(log_rejected, order)
    for (item = 1; item <= count; item++) printf "%s%s:%.0f", (item > 1 ? "," : ""), quote(order[item]), log_rejected[order[item]]
    printf "},\"undated\":["
    count = asorti(undated_counts, order)
    for (item = 1; item <= count; item++) {
        split(order[item], fields, SUBSEP)
        printf "%s[%s,%s,%.0f]", (item > 1 ? "," : ""), quote(fields[1]), quote(fields[2]), undated_counts[order[item]]
    }
    printf "],\"os_events\":{"
    count = asorti(os_events, order)
    for (item = 1; item <= count; item++) printf "%s%s:%.0f", (item > 1 ? "," : ""), quote(order[item]), os_events[order[item]]
    printf "}}"
}

END {
    if (mode == "http") {
        printf "QI\t-\thttp_malformed\t%.0f\n", bad_http >> quality_file
        if (close(quality_file) != 0) exit 1
        exit 0
    }
    if (fatal) exit 1
    finish_status()
    finish_native()
    printf "{\"version\":1,\"role\":%s,\"start\":%s,\"end\":%s,\"start_epoch\":%.0f,\"end_epoch\":%.0f,\"generated\":%s,\"step\":%.0f,\"buckets\":%.0f,", \
        quote(role), quote(start_utc), quote(end_utc), start_epoch, end_epoch, quote(generated), step, bucket_count
    emit_http()
    emit_availability()
    emit_applications()
    emit_native()
    emit_logs()
    emit_operations()
    emit_quality()
    printf ",\"inventory\":{\"at\":%s", quote(inventory_at)
    count = asorti(inventory, order)
    for (item = 1; item <= count; item++) printf ",%s:%s", quote(order[item]), numeric(inventory[order[item]])
    printf "}}\n"
    warnings = 0
    for (key in quality) if (key !~ /^(native_boundary_intervals|native_compressed)$/) warnings += quality[key]
    for (key in gap_counts) warnings += gap_counts[key]
    for (key in log_rejected) warnings += log_rejected[key]
    exit (warnings > 0 ? 2 : 0)
}
