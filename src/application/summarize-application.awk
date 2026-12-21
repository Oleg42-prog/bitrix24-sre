BEGIN {
    FS = "\t"
    step = period_seconds <= 3600 ? 60 : (period_seconds <= 86400 ? 3600 : 86400)
    count = split("accepted_connections handled_connections requests total_kbytes questions queries connections aborted_connects aborted_clients connection_errors_max_connections slow_queries innodb_row_lock_waits innodb_row_lock_time bytes_received bytes_sent", list, " ")
    for (item = 1; item <= count; item++) counters[list[item]] = 1
}

function epoch(value, fields) {
    split(value, fields, /[-T:Z]/)
    return mktime(fields[1] " " fields[2] " " fields[3] " " fields[4] " " fields[5] " " fields[6], 1)
}

function bucket(time, source, kind, at, key) {
    at = int((epoch(time) - start_epoch) / step) * step + start_epoch
    key = sprintf("%020.0f", at) SUBSEP source SUBSEP kind
    timeline[key] = 1
    return key
}

function gauge(key, name, value, metric) {
    metric = key SUBSEP name
    if (!(metric in gauge_count) || value < minimum[metric]) minimum[metric] = value
    if (!(metric in gauge_count) || value > maximum[metric]) maximum[metric] = value
    gauge_count[metric]++
    latest[metric] = value
    gauge_names[key][name] = 1
}

function finish_sample(key, now, dt, name, metric, delta, reset, timeline_key) {
    if (sample == "") return
    key = sample_source SUBSEP sample_kind
    sources[key] = 1
    status_count[key]++
    last_status[key] = sample_time
    timeline_key = bucket(sample_time, sample_source, sample_kind)

    if (sample_outcome != "ok") {
        status_errors[key]++
        reasons[key][sample_reason "_code_" sample_code]++
        timeline_error[timeline_key]++
        previous_valid[key] = 0
        delete values
        return
    }

    status_ok[key]++
    last_ok[key] = sample_time
    timeline_ok[timeline_key]++
    now = epoch(sample_time)
    dt = now - previous_time[key]
    reset = 0

    if (previous_valid[key]) {
        if (dt > max_interval[key]) max_interval[key] = dt
        if (dt <= 0) clock_conflicts[key]++
        if ("server_uuid" in values && values["server_uuid"] != previous[key]["server_uuid"]) reset = 1
        if ("uptime" in values && values["uptime"] + 0 < previous[key]["uptime"] + dt - 2) reset = 1

        for (name in values) {
            if (name in counters && name in previous[key] && values[name] + 0 < previous[key][name] + 0) reset = 1
        }

        if (reset) resets[key]++
        if (dt > 90) long_intervals[key]++
    }

    for (name in values) {
        if (name == "server_uuid") continue

        if (!(name in counters)) {
            gauge(key, name, values[name] + 0)
            continue
        }

        counter_names[key][name] = 1
        metric = key SUBSEP name
        counter_last[metric] = values[name]

        if (previous_valid[key] && !reset && dt > 0 && dt <= 90 && name in previous[key]) {
            delta = values[name] - previous[key][name]
            counter_delta[metric] += delta
            counter_seconds[metric] += dt
            if (!(metric in rate_max) || delta / dt > rate_max[metric]) rate_max[metric] = delta / dt
        }
    }

    if (sample_kind == "mysql") gauge(key, "connections_pct", values["threads_connected"] / values["max_connections"] * 100)
    if (sample_kind == "apache" && "max_workers" in values) gauge(key, "workers_busy_pct", values["busy_workers"] / values["max_workers"] * 100)
    delete previous[key]
    for (name in values) previous[key][name] = values[name]
    previous_valid[key] = 1
    previous_time[key] = now
    delete values
}

$1 == "Q" {
    quality_sources[$3] = 1
    rejected[$3] += $5
    ignored[$3] += $6
    batches[$3] += $7
    gaps[$3] += $8
    undated_metadata[$3] += $9
    next
}

$1 == "U" {
    undated_sources[$3] = 1
    undated_counts[$3][$5] += $6
    undated_total[$3] += $6
    next
}

$1 == "D" {
    malformed[$3] += $5
    malformed_total += $5
    next
}

$2 < start_utc || $2 >= end_utc { next }

$1 == "E" {
    finish_sample()
    sample = ""
    key = $3 SUBSEP $4
    sources[key] = 1
    events[key]++
    last_event[key] = $2
    event_categories[key][$6]++
    event_levels[key][$5]++
    if ($11 != "-") event_codes[key][$11]++
    timeline_key = bucket($2, $3, $4)
    timeline_events[timeline_key]++

    if ($4 == "mysql_slow") {
        slow_count[key]++
        slow_sum[key] += $7
        if ($7 + 0 > slow_max[key]) slow_max[key] = $7 + 0
        slow_lock[key] += $8
        slow_examined[key] += $9
        slow_sent[key] += $10
    }
    next
}

$1 == "S" {
    identity = $3 SUBSEP $4 SUBSEP $10

    if (sample != identity) {
        finish_sample()
        sample = identity
        sample_time = $2
        sample_source = $3
        sample_kind = $4
        sample_outcome = $5
        sample_reason = $6
        sample_code = $11
    }

    if ($8 != "-") values[$8] = $9
}

END {
    finish_sample()
    print "Application report (UTC)"
    print "Period: [" start_utc ", " end_utc ")"
    print "Observation coverage: Unknown; missing samples are not successful observations."
    count = asorti(sources, order)

    if (count == 0) print "\nNo saved application observations in this period."

    for (item = 1; item <= count; item++) {
        key = order[item]
        split(key, parts, SUBSEP)
        printf "\n[%s / %s]\n", parts[1], parts[2]

        if (key in events) {
            printf "Events: %.0f; last event: %s\n", events[key], last_event[key]
            category_count = asorti(event_categories[key], category_order)
            for (index_number = 1; index_number <= category_count; index_number++) {
                name = category_order[index_number]
                printf "  category %-24s %.0f\n", name, event_categories[key][name]
            }
            level_count = asorti(event_levels[key], level_order)
            for (index_number = 1; index_number <= level_count; index_number++) {
                name = level_order[index_number]
                printf "  level    %-24s %.0f\n", name, event_levels[key][name]
            }

            if (key in event_codes) {
                code_count = asorti(event_codes[key], code_order)
                for (index_number = 1; index_number <= code_count; index_number++) {
                    name = code_order[index_number]
                    printf "  code     %-24s %.0f\n", name, event_codes[key][name]
                }
            }

            if (slow_count[key] > 0) {
                printf "Slow queries only: count=%.0f mean_s=%.6g max_s=%.6g lock_sum_s=%.6g rows_examined=%.0f rows_sent=%.0f\n", \
                    slow_count[key], slow_sum[key] / slow_count[key], slow_max[key], slow_lock[key], slow_examined[key], slow_sent[key]
            }
        }

        if (key in status_count) {
            printf "Snapshots: %.0f ok, %.0f read failures; last snapshot: %s\n", status_ok[key], status_errors[key], last_status[key]
            print "Last successful snapshot: " (key in last_ok ? last_ok[key] : "N/A")
            printf "Detected resets: %.0f; intervals >90s: %.0f; nonpositive intervals: %.0f; largest interval_s: %.0f\n", \
                resets[key], long_intervals[key], clock_conflicts[key], max_interval[key]

            if (key in reasons) {
                reason_count = asorti(reasons[key], reason_order)
                for (index_number = 1; index_number <= reason_count; index_number++) {
                    name = reason_order[index_number]
                    printf "  read failure %-24s %.0f\n", name, reasons[key][name]
                }
            }

            if (key in gauge_names) {
                print "  Gauges (last / min / max of saved successful snapshots):"
                metric_count = asorti(gauge_names[key], metric_order)
                for (index_number = 1; index_number <= metric_count; index_number++) {
                    name = metric_order[index_number]
                    metric = key SUBSEP name
                    printf "    %-32s %.6g / %.6g / %.6g\n", name, latest[metric], minimum[metric], maximum[metric]
                }
            }

            if (key in counter_names) {
                print "  Counters (last; delta / observed seconds / weighted rate per second / peak interval rate):"
                metric_count = asorti(counter_names[key], metric_order)
                for (index_number = 1; index_number <= metric_count; index_number++) {
                    name = metric_order[index_number]
                    metric = key SUBSEP name
                    printf "    %-32s %s; ", name, counter_last[metric]
                    if (counter_seconds[metric] > 0) {
                        printf "%.6g / %.0f / %.6g / %.6g\n", counter_delta[metric], counter_seconds[metric], \
                            counter_delta[metric] / counter_seconds[metric], rate_max[metric]
                    } else print "N/A"
                }
            }
        }
    }

    printf "\nTimeline (bucket_s=%.0f; saved observations only):\n", step
    print "UTC bucket | source | kind | events | ok snapshots | failed reads"
    count = asorti(timeline, order)
    if (count == 0) print "N/A"
    for (item = 1; item <= count; item++) {
        key = order[item]
        split(key, parts, SUBSEP)
        printf "%s | %s | %s | %.0f | %.0f | %.0f\n", strftime("%Y-%m-%dT%H:%M:%SZ", parts[1] + 0, 1), \
            parts[2], parts[3], timeline_events[key], timeline_ok[key], timeline_error[key]
    }

    print "\nLog collection quality (all retained history, NOT limited to the report period):"
    count = asorti(quality_sources, order)
    if (count == 0) print "N/A"
    for (item = 1; item <= count; item++) {
        source = order[item]
        printf "  %s: batches=%.0f rejected_lines=%.0f ignored_body_or_blank_lines=%.0f possible_gaps=%.0f undated_lines=%.0f\n", \
            source, batches[source], rejected[source], ignored[source], gaps[source], undated_metadata[source]
    }

    print "\nMessages without timestamps (all retained history, NOT limited to the report period):"
    print "Counts are log lines, not unique failures; no event time, timeline bucket or SLI is inferred."
    count = asorti(undated_sources, order)
    if (count == 0) print "N/A"
    for (item = 1; item <= count; item++) {
        source = order[item]
        printf "  %s / apache_error: lines=%.0f\n", source, undated_total[source]
        category_count = asorti(undated_counts[source], category_order)
        for (index_number = 1; index_number <= category_count; index_number++) {
            name = category_order[index_number]
            printf "    family %-24s %.0f\n", name, undated_counts[source][name]
        }
    }

    count = asorti(malformed, order)
    for (item = 1; item <= count; item++) printf "Malformed saved records excluded, all retained history (%s): %.0f\n", order[item], malformed[order[item]]
    print "\nLimitations: read failures do not prove portal downtime; gauges do not cover gaps."
    print "Rates exclude failures, detected resets, nonpositive intervals and intervals >90 seconds."
    print "Nginx has no uptime marker: some restarts cannot be detected from counters alone."
    print "Apache capacity is supplied explicitly as max_workers; otherwise Unknown. Busy + Idle is not the limit."
    print "Nginx Waiting counts idle keep-alive connections, not a request queue."
    print "PHP-FPM status and slow stacks are not available for this Apache PHP-module installation."
    print "Log freshness is Unknown: the last event is not the last successful collector run."
    print "Slow log is a selected subset, not SQL-wide latency; no SQL/messages/stacks are retained."
    print "Counter units: total_kbytes=KiB; innodb_row_lock_time=ms; bytes_received/bytes_sent=bytes."
    print "MySQL Questions and Queries are separate counters and include monitoring overhead."
    if (malformed_total > 0) exit 2
}
