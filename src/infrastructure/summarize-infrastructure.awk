BEGIN {
    FS = "\t"
    step = period_seconds <= 3600 ? 60 : (period_seconds <= 86400 ? 3600 : 86400)
}

function epoch(value, fields) {
    split(value, fields, /[-T:Z]/)
    return mktime(fields[1] " " fields[2] " " fields[3] " " fields[4] " " fields[5] " " fields[6], 1)
}

function bucket(time) {
    return sprintf("%020.0f", int((epoch(time) - start_epoch) / step) * step + start_epoch)
}

function timeline_metric(area, entity, name) {
    if (area == "cpu") return entity == "all" && name ~ /^(usr_pct|sys_pct|idle_pct|iowait_pct|steal_pct)$/
    if (area == "memory") return name == "available_kib"
    if (area == "queue") return name ~ /^(runnable|blocked|load1)$/
    if (area == "filesystem") return name ~ /^(space_available_pct|inodes_free_pct)$/
    if (area == "swap") return name ~ /^(used_kib|in_pages_per_s|out_pages_per_s)$/
    if (area == "disk") return name ~ /^(iops|await_ms|queue|util_pct)$/
    if (area == "network") return name ~ /^(rx_kib_per_s|tx_kib_per_s|rx_errors_per_s|tx_errors_per_s|rx_drops_per_s|tx_drops_per_s)$/
    return 0
}

function finish_group(name, value, itv, metric, now, weight, timeline_key, key, rate) {
    if (current_group == "") return
    key = group_source SUBSEP group_area SUBSEP group_entity
    now = epoch(group_time)

    for (name in values) {
        value = values[name] + 0
        itv = intervals[name] + 0
        metric = key SUBSEP name
        rate = itv > 0
        if (rate && now - itv < start_epoch) { boundary_rows++; continue }
        if (rate && metric in interval_end && now - itv < interval_end[metric]) { overlapping_rows++; continue }
        if (rate) interval_end[metric] = now
        sources[group_source] = 1
        areas[group_source][group_area] = 1
        numeric_groups[key] = 1
        metric_names[key][name] = 1
        if (!(metric in counts) || value < minimum[metric]) minimum[metric] = value
        if (!(metric in counts) || value > maximum[metric]) maximum[metric] = value
        counts[metric]++
        latest[metric] = values[name]
        latest_time[metric] = group_time
        if (itv > largest_interval[metric]) largest_interval[metric] = itv
        if (itv > 30) coarse_rows++

        if (rate) {
            observed[metric] += itv
            weight = itv
            if (group_area == "disk" && name ~ /^(await_ms|request_kib)$/) {
                weight = "iops" in values ? values["iops"] * itv : 0
                io_weighted[metric] = 1
            }
            weights[metric] += weight
            sums[metric] += value * weight
        }

        if (timeline_metric(group_area, group_entity, name)) {
            timeline_key = bucket(group_time) SUBSEP key SUBSEP name
            if (!(timeline_key in timeline_count) || value < timeline_min[timeline_key]) timeline_min[timeline_key] = value
            if (!(timeline_key in timeline_count) || value > timeline_max[timeline_key]) timeline_max[timeline_key] = value
            timeline_count[timeline_key]++
        }
    }
    delete values
    delete intervals
}

$1 == "Q" {
    quality[$3 SUBSEP $4] = $0
    sources[$3] = 1
    next
}

$1 == "D" { malformed += $7; next }

$2 >= end_utc { next }

($1 == "M" || $1 == "I") && $4 ~ /^(host|inventory_disk)$/ {
    key = $3 SUBSEP $4 SUBSEP $5 SUBSEP $6
    inventory[key] = $7
    inventory_time[key] = $2
    sources[$3] = 1
    next
}

$2 < start_utc { next }

{
    if ($1 ~ /^(E|B)$/ && $0 == previous_event) { duplicates++; next }
    if ($1 ~ /^(E|B)$/) previous_event = $0
    identity = $2 SUBSEP $3 SUBSEP $4 SUBSEP $5
    if (identity != current_group) {
        finish_group()
        current_group = identity
        group_time = $2
        group_source = $3
        group_area = $4
        group_entity = $5
        delete texts
    }
    sources[$3] = 1

    if ($1 == "M") {
        if ($6 in values) {
            if (values[$6] != $7 || intervals[$6] != $8) {
                conflict = 1
                print "Conflicting infrastructure measurements at the same timestamp; refusing ambiguous input." > "/dev/stderr"
                exit 1
            }
            duplicates++
            next
        }
        values[$6] = $7
        intervals[$6] = $8
    } else if ($1 == "I") {
        if ($6 in texts && texts[$6] != $7) {
            conflict = 1
            print "Conflicting infrastructure descriptions at the same timestamp." > "/dev/stderr"
            exit 1
        }
        texts[$6] = $7
        descriptions[$3 SUBSEP $4 SUBSEP $5][$6] = $7
    } else if ($1 == "F") {
        failures[$3 SUBSEP $4 SUBSEP $5][$6]++
    } else if ($1 == "E" || $1 == "B") {
        events[$3][$6]++
        event_timeline[bucket($2) SUBSEP $3 SUBSEP $6]++
    } else if ($1 == "S") {
        key = $3 SUBSEP $4
        snapshot_count[key]++
        if ($5 == "partial") partial_count[key]++
        snapshot_last[key] = $2
    }
}

END {
    if (conflict) exit 1
    finish_group()
    print "Infrastructure report (UTC)"
    print "Period: [" start_utc ", " end_utc ")"
    print "Coverage: Unknown; missing observations are not zero or healthy measurements."
    print "Names and descriptive values are URI-encoded."
    print "\nInventory (latest saved before END; may predate the period):"
    count = asorti(inventory, order)
    if (count == 0) print "N/A"
    for (item = 1; item <= count; item++) {
        key = order[item]
        split(key, parts, SUBSEP)
        printf "  %s / %s / %s / %s = %s (at %s)\n", parts[1], parts[2], parts[3], parts[4], inventory[key], inventory_time[key]
    }

    print "\nMeasurements (last / min / max; interval means only where applicable):"
    count = asorti(numeric_groups, order)
    if (count == 0) print "N/A"
    for (item = 1; item <= count; item++) {
        key = order[item]
        split(key, parts, SUBSEP)
        printf "\n[%s / %s / %s]\n", parts[1], parts[2], parts[3]
        if (key in descriptions) {
            number = asorti(descriptions[key], name_order)
            for (index_number = 1; index_number <= number; index_number++) printf "  %s: %s\n", name_order[index_number], descriptions[key][name_order[index_number]]
        }
        number = asorti(metric_names[key], name_order)
        for (index_number = 1; index_number <= number; index_number++) {
            name = name_order[index_number]
            metric = key SUBSEP name
            printf "  %-26s %s / %.6g / %.6g; samples=%.0f; last=%s", name, latest[metric], minimum[metric], maximum[metric], counts[metric], latest_time[metric]
            if (observed[metric] > 0) {
                printf "; mean=%s; weight=%s; observed_s=%.0f; largest_interval_s=%.0f", \
                    (weights[metric] > 0 ? sprintf("%.6g", sums[metric] / weights[metric]) : "N/A"), \
                    (io_weighted[metric] ? "IOs" : "seconds"), observed[metric], largest_interval[metric]
            }
            print ""
        }
    }

    print "\nMissing sysstat metric groups in the selected period (not reported as zero):"
    source_count = asorti(sources, source_order)
    split("cpu queue memory swap disk network", required, " ")
    for (item = 1; item <= source_count; item++) {
        source = source_order[item]
        printf "  %s:", source
        found = 0
        for (index_number = 1; index_number <= 6; index_number++) {
            if (!(source in areas) || !(required[index_number] in areas[source])) { printf " %s=N/A", required[index_number]; found++ }
        }
        if (!found) printf " none"
        print ""
    }
    if (source_count == 0) print "N/A"

    print "\nCollection snapshots:"
    count = asorti(snapshot_count, order)
    if (count == 0) print "N/A"
    for (item = 1; item <= count; item++) {
        key = order[item]
        split(key, parts, SUBSEP)
        printf "  %s / %s: count=%.0f partial=%.0f last=%s\n", parts[1], parts[2], snapshot_count[key], partial_count[key], snapshot_last[key]
    }
    count = asorti(failures, order)
    for (item = 1; item <= count; item++) {
        key = order[item]
        split(key, parts, SUBSEP)
        number = asorti(failures[key], name_order)
        for (index_number = 1; index_number <= number; index_number++) printf "  read_failure %s / %s / %s: %s=%.0f\n", \
            parts[1], parts[2], parts[3], name_order[index_number], failures[key][name_order[index_number]]
    }

    print "\nOS event messages (not unique incidents):"
    count = asorti(events, order)
    if (count == 0) print "N/A"
    for (item = 1; item <= count; item++) {
        source = order[item]
        number = asorti(events[source], name_order)
        for (index_number = 1; index_number <= number; index_number++) printf "  %s / %s: %.0f\n", source, name_order[index_number], events[source][name_order[index_number]]
    }

    printf "\nTimeline (bucket_s=%.0f; min/max of included measurements, no gap interpolation):\n", step
    count = asorti(timeline_count, order)
    if (count == 0) print "N/A"
    for (item = 1; item <= count; item++) {
        key = order[item]
        split(key, parts, SUBSEP)
        printf "%s | %s | %s | %s | %s | n=%.0f | min=%.6g max=%.6g\n", strftime("%Y-%m-%dT%H:%M:%SZ", parts[1] + 0, 1), \
            parts[2], parts[3], parts[4], parts[5], timeline_count[key], timeline_min[key], timeline_max[key]
    }
    count = asorti(event_timeline, order)
    for (item = 1; item <= count; item++) {
        key = order[item]
        split(key, parts, SUBSEP)
        printf "%s | %s | event | %s | count=%.0f\n", strftime("%Y-%m-%dT%H:%M:%SZ", parts[1] + 0, 1), parts[2], parts[3], event_timeline[key]
    }

    print "\nInput quality (all retained/read history, not limited to the selected period):"
    count = asorti(quality, order)
    if (count == 0) print "N/A"
    for (item = 1; item <= count; item++) {
        split(quality[order[item]], fields, "\t")
        if (fields[4] == "events") printf "  %s journal: read=%s ignored=%s rejected_payloads=%s cursor_gap_detections=%s batches=%s\n", fields[3], fields[5], fields[6], fields[7], fields[8], fields[9]
        else printf "  %s sysstat: files=%s compressed_skipped=%s identical_files_skipped=%s\n", fields[3], fields[5], fields[6], fields[7]
    }
    printf "Malformed rows excluded: %.0f; exact duplicate observations skipped: %.0f\n", malformed, duplicates
    printf "Rate rows crossing START excluded: %.0f; overlapping rate rows excluded: %.0f; interval rows >30s: %.0f\n", boundary_rows, overlapping_rows, coarse_rows
    print "\nLimits: local history cannot prove availability during a server/disk failure; no external check or collector heartbeat."
    print "boot_observed is the first retained observation of a boot, not the boot time; sysstat restarts are separate evidence."
    print "Native rates come from sysstat; no raw counter differences are computed across reboot boundaries."
    print "CPU iowait is not disk utilization; Load Average is not CPU percent; disk util_pct is not a universal saturation threshold."
    print "Memory cache alone does not show pressure; network counters do not cover the entire user path."
    print "Host inventory does not establish hypervisor/container quotas. Gauge samples do not imply continuous coverage."
    if (malformed > 0 || overlapping_rows > 0) exit 2
}
