BEGIN {
    FS = OFS = "\t"
}

function epoch(value, fields, normalized, result) {
    if (!match(value, /^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z$/, fields) || fields[1] + 0 < 1) return ""
    result = mktime(fields[1] " " fields[2] " " fields[3] " " fields[4] " " fields[5] " " fields[6], 1)
    normalized = strftime("%Y-%m-%dT%H:%M:%SZ", result, 1)
    return normalized == value ? result : ""
}

{
    if (NR != 1) { malformed = 1; next }
    actual = epoch($2)
    finished = epoch($3)
    state = $6
    reason = $7
    finished_text = $3
    if (NF != 10 || $1 != planned || $4 != source_id || $5 != probe || actual == "" || finished == "" \
        || state !~ /^(Available|Unavailable|Unknown)$/ \
        || reason !~ /^(ok|transport_error|http_mismatch|body_mismatch|redirect_mismatch|invalid_response|api_error|auth_error|user_mismatch|late_run|late_finish|collector_error|response_too_large|clock_error)$/ \
        || $8 !~ /^[0-9]{3}$/ || $9 !~ /^[0-9]{1,3}$/ || $9 + 0 > 255 \
        || $10 !~ /^[0-9]+([.][0-9]+)?$/ || $10 + 0 > 3600) malformed = 1
    if (state == "Available" && (reason != "ok" || $9 + 0 != 0 || $8 + 0 < 200 || $8 + 0 >= 400 || (probe == "profile" && $8 != "200"))) malformed = 1
    if (state != "Available" && reason == "ok") malformed = 1
    if (probe == "profile" && reason == "auth_error" && state != auth_state) malformed = 1

    if (actual < epoch(collector_started) || finished < actual || epoch(collector_started) < epoch(planned)) {
        state = "Unknown"
        reason = "clock_error"
    } else if (epoch(collector_started) - epoch(planned) > max_delay) {
        state = "Unknown"
        reason = "late_run"
    } else if (finished >= epoch(planned) + 60) {
        state = "Unknown"
        reason = "late_finish"
    }
}

END {
    if (NR != 1 || malformed) {
        print "R", planned, source_id, probe, "Unknown", "malformed_record", collector_started
        print "D", "-", source_id, probe, "1"
    } else {
        print "R", planned, source_id, probe, state, reason, finished_text
    }
}
