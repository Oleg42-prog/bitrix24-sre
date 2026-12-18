BEGIN {
    FS = "\t"
    probes[1] = "public"
    probes[2] = "profile"
}

function epoch(value, fields) {
    split(value, fields, /[-T:Z]/)
    return mktime(fields[1] " " fields[2] " " fields[3] " " fields[4] " " fields[5] " " fields[6], 1)
}

$1 == "S" { sources[$3] = 1; next }
$1 == "P" { policies[$3] = "revision=" $4 " max_start_delay_s=" $5 " profile_auth_state=" $6; next }
$1 == "D" { malformed += $5; next }

$1 == "R" {
    key = $3 SUBSEP $4 SUBSEP epoch($2)
    state = $5
    reason = $6
    if (epoch($7) > end_epoch) { state = "Unknown"; reason = "result_after_period" }
    if (key in states) {
        if (states[key] == state && reasons[key] == reason) duplicates++
        else { states[key] = "Unknown"; reasons[key] = "conflicting_results"; conflicts++ }
    } else {
        states[key] = state
        reasons[key] = reason
    }
}

function print_run(from, to, state, reason) {
    printf "  [%s, %s) %s (%s)\n", strftime("%Y-%m-%dT%H:%M:%SZ", from, 1), strftime("%Y-%m-%dT%H:%M:%SZ", to, 1), state, reason
}

END {
    print "Availability report (SLI-01, UTC)"
    print "Period: [" start_utc ", " end_utc ")"
    count = asorti(sources, order)
    if (count == 0) print "No saved availability sources. Availability: N/A; coverage: Unknown."
    for (item = 1; item <= count; item++) {
        source = order[item]
        print "\nSource: " source
        print "Policy: " (source in policies ? policies[source] : "Unknown; no committed results in this period")
        for (probe_number = 1; probe_number <= 2; probe_number++) {
            probe = probes[probe_number]
            available = unavailable = unknown = known_slots = missing_slots = 0
            print "\n[" source " / " probe "]"
            print "Timeline (one probe approximates its planned minute; consecutive equal states/reasons are joined):"
            have_run = 0
            for (slot = first_slot; slot < end_epoch; slot += 60) {
                from = slot < start_epoch ? start_epoch : slot
                to = slot + 60 > end_epoch ? end_epoch : slot + 60
                seconds = to - from
                key = source SUBSEP probe SUBSEP slot
                if (key in states) { state = states[key]; reason = reasons[key]; known_slots++ }
                else { state = "Unknown"; reason = "missing_run"; missing_slots++ }
                if (state == "Available") available += seconds
                else if (state == "Unavailable") unavailable += seconds
                else unknown += seconds
                if (have_run && (state != run_state || reason != run_reason)) {
                    print_run(run_from, from, run_state, run_reason)
                    have_run = 0
                }
                if (!have_run) { run_from = from; run_state = state; run_reason = reason; have_run = 1 }
            }
            if (have_run) print_run(run_from, end_epoch, run_state, run_reason)
            total = available + unavailable + unknown
            observed = available + unavailable
            printf "Seconds: Available=%.0f Unavailable=%.0f Unknown=%.0f Total=%.0f\n", available, unavailable, unknown, total
            printf "Intersecting minute slots: saved=%.0f missing=%.0f\n", known_slots, missing_slots
            if (observed > 0) printf "Observed availability: %.4f%%\n", available / observed * 100
            else print "Observed availability: N/A"
            printf "Observation coverage: %.4f%%\n", observed / total * 100
            printf "Whole-period availability bounds: %.4f%% .. %.4f%%\n", available / total * 100, (available + unknown) / total * 100
        }
    }
    printf "\nData quality: malformed results=%.0f conflicting results=%.0f exact duplicates=%.0f\n", malformed, conflicts, duplicates
    print "Public and profile are not averaged. Local probes do not establish the external user path, full SSO login or CRM functionality."
    print "Missed/late runs and collector/authentication problems can be Unknown, not proof of downtime."
    print "No monthly SLO verdict: the monthly window, maintenance policy and treatment of incomplete coverage remain deployment decisions."
    if (malformed > 0 || conflicts > 0) exit 2
}
