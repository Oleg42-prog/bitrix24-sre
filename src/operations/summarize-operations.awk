BEGIN { FS = "\t" }

function epoch(value, fields) {
    split(value, fields, /[-T:Z]/)
    return mktime(fields[1] " " fields[2] " " fields[3] " " fields[4] " " fields[5] " " fields[6], 1)
}

function expected_slots(interval, phase, first) {
    first = start_epoch - (start_epoch - phase) % interval
    if (first < start_epoch) first += interval
    return first >= end_epoch ? 0 : int((end_epoch - 1 - first) / interval) + 1
}

function freshness(time, threshold, damaged, age) {
    if (damaged || time == "") return "Unknown"
    age = end_epoch - epoch(time)
    if (age < 0) return "Unknown"
    return age > threshold ? "Stale" : "Fresh"
}

function metric(summary, name, fields, count, item, pair) {
    count = split(summary, fields, ";")
    for (item = 1; item <= count; item++) {
        split(fields[item], pair, "=")
        if (pair[1] == name) return pair[2]
    }
    return "N/A"
}

$1 == "P" {
    jobs[$2] = 1
    intervals[$2] = $3
    budgets[$2] = $4
    phases[$2] = $5
    next
}

$1 == "D" {
    malformed[$2] += $3
    conflicts[$2] += $4
    duplicates[$2] += $5
    malformed_total += $3
    conflicts_total += $4
    duplicates_total += $5
    next
}

$1 == "H" {
    if ($4 > end_utc) next
    if (heartbeat_last == "" || $4 >= heartbeat_last) {
        heartbeat_last = $4
        native_state = $5
        native_mtime = $6
        native_timer = $7
    }
    if ($3 >= start_utc && $3 < end_utc) {
        heartbeat_records++
        heartbeat_slots[$3] = 1
        if (epoch($4) - epoch($3) >= 60) heartbeat_late++
    }
    next
}

$1 == "R" {
    job = $2
    if ($5 > end_utc) next
    started = $5
    finished = $6
    code = $9
    outcome = $10
    reason = $11
    elapsed = $12
    summary = $13
    if (finished != "-" && finished > end_utc) {
        finished = "-"
        code = "-"
        outcome = "incomplete"
        reason = "not_finished_at_end"
        elapsed = "-"
        summary = "-"
    }
    identity = started "|" $3
    if (!(job in latest_identity) || identity > latest_identity[job]) {
        latest_identity[job] = identity
        last_start[job] = started
        last_plan[job] = $4
        last_outcome[job] = outcome
        last_reason[job] = reason
        last_code[job] = code
        last_finish[job] = finished
        last_elapsed[job] = elapsed
        last_budget[job] = $8
    }
    if (finished != "-" && (outcome == "ok" || outcome == "warning")) {
        if (!(job in completed) || finished "|" $3 > completed_identity[job]) {
            completed[job] = finished
            completed_identity[job] = finished "|" $3
            completed_summary[job] = summary
        }
    }
    if (finished != "-" && outcome == "ok" && (!(job in zero_exit) || finished > zero_exit[job])) zero_exit[job] = finished
    if ($4 != "-" && $4 >= start_utc && $4 < end_utc) {
        slots[job][$4] = 1
        delay = epoch(started) - epoch($4)
        if (delay > max_delay[job]) max_delay[job] = delay
        if (delay >= intervals[job]) late[job]++
    }
    if (started >= start_utc && started < end_utc) {
        attempts[job]++
        outcomes[job][outcome]++
    }
}

END {
    print "Operations report (UTC)"
    print "Role: " role
    print "Period: [" start_utc ", " end_utc ")"
    print "Timer activation is not inspected. Missing slots mean missing records, not proven portal downtime."
    print "Local history cannot prove availability during host/disk failure; observation coverage remains Unknown."
    heartbeat_job = role "-heartbeat"
    heartbeat_threshold = 2 * 60 + 15 + 5
    printf "\nHeartbeat: last=%s freshness=%s\n", heartbeat_last == "" ? "N/A" : heartbeat_last, \
        freshness(heartbeat_last, heartbeat_threshold, malformed[heartbeat_job] + conflicts[heartbeat_job])
    if (heartbeat_last != "") printf "  age_s=%.0f; stale_after_s=%.0f\n", end_epoch - epoch(heartbeat_last), heartbeat_threshold
    expected = expected_slots(60, 50)
    recorded = length(heartbeat_slots)
    printf "  planned slots: expected=%.0f recorded=%.0f missing=%.0f; records=%.0f late_records=%.0f\n", \
        expected, recorded, expected - recorded, heartbeat_records, heartbeat_late
    if (heartbeat_last != "") {
        printf "\nNative sysstat (metadata observed by heartbeat at %s):\n", heartbeat_last
        printf "  history=%s timer=%s file_mtime_utc=%s\n", native_state, native_timer, native_mtime
        if (native_state == "observed") {
            native_age = epoch(heartbeat_last) - epoch(native_mtime)
            printf "  file_age_at_observation_s=%.0f; target_interval_s=10; mtime_freshness=%s\n", \
                native_age, native_age < 0 ? "Unknown" : (native_age > 30 ? "Stale" : "Fresh")
        }
    } else print "\nNative sysstat: N/A; no saved heartbeat observation."
    print "Native file mtime is not a measurement timestamp or proof of continuous collection. Native jobs remain outside this wrapper."

    count = asorti(jobs, order)
    for (item = 1; item <= count; item++) {
        job = order[item]
        expected = expected_slots(intervals[job], phases[job])
        recorded = job in slots ? length(slots[job]) : 0
        threshold = 2 * intervals[job] + budgets[job] + 5
        damaged = malformed[job] + conflicts[job] + (last_reason[job] == "clock_change")
        printf "\n[%s] interval_s=%.0f phase_s=%.0f budget_s=%.0f\n", job, intervals[job], phases[job], budgets[job]
        if (!(job in last_start)) {
            print "Last attempt: N/A; schedule activation and collector state are Unknown."
        } else {
            printf "Last attempt: started=%s planned=%s outcome=%s reason=%s exit_code=%s\n", \
                last_start[job], last_plan[job], last_outcome[job], last_reason[job], last_code[job]
            printf "  finished=%s elapsed_s=%s\n", last_finish[job], last_elapsed[job]
            if (last_outcome[job] == "incomplete") {
                age = end_epoch - epoch(last_start[job])
                printf "  incomplete_age_s=%.0f state=%s; process liveness is not inspected\n", \
                    age, (age > last_budget[job] + 5 ? "overdue_or_interrupted" : "running_or_interrupted")
            }
        }
        printf "Last completed (exit 0/2): %s; last zero exit: %s\n", \
            job in completed ? completed[job] : "N/A", job in zero_exit ? zero_exit[job] : "N/A"
        completed_time = job in completed ? completed[job] : ""
        printf "Completion freshness: %s; stale_after_s=%.0f", freshness(completed_time, threshold, damaged), threshold
        if (completed_time != "") printf "; age_s=%.0f", end_epoch - epoch(completed_time)
        printf "\n"
        printf "Period attempts: %.0f; ok=%.0f warning=%.0f locked=%.0f timeout=%.0f failed=%.0f interrupted=%.0f incomplete=%.0f\n", \
            attempts[job], outcomes[job]["ok"], outcomes[job]["warning"], outcomes[job]["locked"], \
            outcomes[job]["timeout"], outcomes[job]["failed"], outcomes[job]["interrupted"], outcomes[job]["incomplete"]
        printf "Planned slots: expected=%.0f recorded=%.0f missing=%.0f; starts_after_slot_end=%.0f max_start_delay_s=%.0f\n", \
            expected, recorded, expected - recorded, late[job], max_delay[job]
        if (job in completed_summary) {
            printf "Latest completed counters: %s\n", completed_summary[job]
            remaining = metric(completed_summary[job], "remaining")
            if (metric(completed_summary[job], "archive_bootstrap") == "1") {
                printf "Archive bootstrap: queued archives remaining=%s; unread decoded bytes in last archive=%s; live input not reached yet.\n", \
                    metric(completed_summary[job], "archive_files_remaining"), metric(completed_summary[job], "archive_remaining_bytes")
            }
            limit = metric(completed_summary[job], "batch_limit_reached")
            if (remaining != "N/A") printf "Unread source bytes: %s; backlog=%s\n", remaining, (remaining + 0 > 0 ? "yes" : "not_detected_at_read")
            if (limit == "1") print "Journal batch limit reached: more entries may remain; backlog size is Unknown."
        }
    }
    printf "\nInput quality (all retained history): malformed_rows=%.0f conflicting_runs=%.0f duplicate_rows_skipped=%.0f\n", \
        malformed_total, conflicts_total, duplicates_total
    print "Completion freshness tracks collector runs, not the timestamp of the last error event."
    print "Exit 2 has collector-specific meaning: saved warnings, failed probes/reads or unparsed rows; it is not a portal-health verdict."
    print "Counters and timestamps are allowlisted; raw stdout/stderr and command arguments are not retained."
    if (malformed_total || conflicts_total) exit 2
}
