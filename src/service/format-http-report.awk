BEGIN {
    FS = "\t"
    quantiles[1] = 50
    quantiles[2] = 95
    quantiles[3] = 99
    names[1] = "Successful (2xx/3xx)"
    names[2] = "Unsuccessful (4xx/5xx)"
    names[3] = "Unclassified statuses"
}

FILENAME == ARGV[1] {
    total = $1 + 0
    counts[1] = $2 + 0
    counts[2] = $3 + 0
    counts[3] = $4 + 0
    malformed = $5 + 0
    first_timestamp = $6
    last_timestamp = $7
    successful_and_fast = $8 + 0

    for (group = 1; group <= 3; group++) {
        for (item = 1; item <= 3; item++) {
            q = quantiles[item]
            ranks[group, q] = int((counts[group] * q + 99) / 100)
        }
    }

    next
}

FILENAME == ARGV[2] {
    status_order[++status_count] = $1
    status_counts[$1] = $2 + 0
    next
}

{
    group = $1 + 0
    seen[group]++

    for (item = 1; item <= 3; item++) {
        q = quantiles[item]

        if (seen[group] == ranks[group, q]) {
            percentiles[group, q] = $2
        }
    }
}

function percentile(group, q) {
    return counts[group] == 0 ? "N/A" : percentiles[group, q]
}

END {
    for (group = 1; group <= 3; group++) {
        if (seen[group] + 0 != counts[group]) {
            print "Latency counts do not match the report totals." > "/dev/stderr"
            exit 1
        }
    }

    print "HTTP report (UTC)"
    print "Period: [" start_utc ", " end_utc ")"
    printf "Period length: %.0f seconds\n", period_seconds
    printf "Snapshot: %.0f committed batches; %.0f selected daily files\n", batch_count, selected_files
    print "First matching request: " (first_timestamp == "-" ? "N/A" : first_timestamp)
    print "Last matching request:  " (last_timestamp == "-" ? "N/A" : last_timestamp)
    printf "\nStored requests: %.0f\n", total

    if (total > 0) {
        printf "RPS (stored requests / full period): %.6g\n", total / period_seconds
        printf "HTTP success (SLI-02, 2xx/3xx / all stored): %.4f%%\n", counts[1] / total * 100
    } else {
        print "RPS: N/A"
        print "HTTP success (SLI-02): N/A"
    }

    if (threshold == "") {
        print "Successful and timely (SLI-03): N/A (no threshold configured; use --threshold SECONDS)"
    } else {
        print "SLI-03 threshold: " threshold " seconds (inclusive)"
        if (total > 0) {
            printf "Successful and timely (SLI-03, 2xx/3xx and t <= threshold / all stored): %.4f%% (%.0f / %.0f)\n", \
                successful_and_fast / total * 100, successful_and_fast, total
        } else {
            print "Successful and timely (SLI-03): N/A"
        }
    }

    print "\nHTTP statuses:"

    if (status_count == 0) {
        print "  N/A"
    }

    for (item = 1; item <= status_count; item++) {
        status = status_order[item]
        printf "  %s  %12.0f  %9.4f%%\n", status, status_counts[status], status_counts[status] / total * 100
    }

    print "\nLatency in seconds (SLI-04; nearest-rank, ceil(q * N / 100)):"
    printf "  %-24s %12s %12s %12s %12s\n", "Group", "Requests", "p50", "p95", "p99"

    for (group = 1; group <= 3; group++) {
        if (group == 3 && counts[group] == 0) {
            continue
        }

        printf "  %-24s %12.0f %12s %12s %12s\n", names[group], counts[group], \
            percentile(group, 50), percentile(group, 95), percentile(group, 99)
    }

    print "\nData quality:"
    printf "  Malformed stored rows in selected daily files: %.0f\n", malformed
    printf "  Collector rejects across all available batches: %.0f (not attributable to this period)\n", collector_rejected
    printf "  Recorded possible gaps across all history: %.0f\n", recorded_gaps
    print "  Observation coverage: Unknown. Counts and RPS describe saved data only."
    print "  Requests missing from the source log or not yet collected are not represented."

    if (counts[3] > 0) {
        print "  Statuses outside 2xx-5xx are shown separately and are not counted as successful."
        print "  Their final SLI classification policy is not yet agreed."
    }

    if (malformed > 0) {
        print "  WARNING: malformed stored rows were excluded; the report is incomplete."
        exit 2
    }
}
