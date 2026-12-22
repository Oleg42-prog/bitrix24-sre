function leap_year(year) {
    return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
}

function month_days(year, month) {
    if (month == 2) {
        return 28 + leap_year(year)
    }

    return month == 4 || month == 6 || month == 9 || month == 11 ? 30 : 31
}

function utc_time(value, year, month, day, hour, minute, second, zone_hour, zone_minute, zone, seconds) {
    if (value !~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(Z|[+-][0-9]{2}:[0-9]{2})$/) {
        return ""
    }

    year = substr(value, 1, 4) + 0
    month = substr(value, 6, 2) + 0
    day = substr(value, 9, 2) + 0
    hour = substr(value, 12, 2) + 0
    minute = substr(value, 15, 2) + 0
    second = substr(value, 18, 2) + 0
    zone_hour = substr(value, 21, 2) + 0
    zone_minute = substr(value, 24, 2) + 0

    if (year < 1 || month < 1 || month > 12 || day < 1 || day > month_days(year, month)) {
        return ""
    }

    if (hour > 23 || minute > 59 || second > 59 || zone_hour > 23 || zone_minute > 59) {
        return ""
    }

    zone = (zone_hour * 60 + zone_minute) * 60
    if (substr(value, 20, 1) == "-") {
        zone = -zone
    }

    seconds = hour * 3600 + minute * 60 + second - zone

    if (seconds < 0) {
        seconds += 86400
        day--

        if (day == 0) {
            month--

            if (month == 0) {
                year--
                month = 12
            }

            day = month_days(year, month)
        }
    } else if (seconds >= 86400) {
        seconds -= 86400
        day++

        if (day > month_days(year, month)) {
            day = 1
            month++

            if (month == 13) {
                year++
                month = 1
            }
        }
    }

    if (year < 1 || year > 9999) {
        return ""
    }

    hour = int(seconds / 3600)
    minute = int(seconds % 3600 / 60)
    second = seconds % 60

    return sprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", year, month, day, hour, minute, second)
}

function close_output(path) {
    if (close(path) != 0) {
        io_failed = 1
        print "Cannot flush HTTP collector output." > "/dev/stderr"
        exit 1
    }
}

function reject(reason, record_offset) {
    rejected++
    printf "%.0f\t%s\n", record_offset, reason >> (output_dir "/rejected.tsv")
}

function consume(line, record_offset, fields, count, field_number, value, timestamp, status, duration, time_count, status_count, duration_count, normalized, target, path, path_count) {
    record_offset = start_offset + consumed
    consumed += length(line) + 1
    records++
    sub(/\r$/, "", line)
    count = split(line, fields, /[[:space:]]+/)

    for (field_number = 1; field_number <= count; field_number++) {
        value = fields[field_number]

        if (value ~ /^time=/) {
            timestamp = substr(value, 6)
            time_count++
        } else if (value ~ /^status=/) {
            status = substr(value, 8)
            status_count++
        } else if (value ~ /^rt=/) {
            duration = substr(value, 4)
            duration_count++
        } else if (value ~ /^path=/) {
            path = substr(value, 6)
            path_count++
        }
    }

    if (time_count != 1 || status_count != 1 || duration_count != 1) {
        reject("missing_or_duplicate_fields", record_offset)
        return
    }

    normalized = utc_time(timestamp)

    if (normalized == "") {
        reject("invalid_timestamp", record_offset)
        return
    }

    if (status !~ /^[0-9]{3}$/) {
        reject("invalid_status", record_offset)
        return
    }

    if (duration !~ /^[0-9]+([.][0-9]+)?$/) {
        reject("invalid_duration", record_offset)
        return
    }

    sub(/[?#].*$/, "", path)
    if (path_count != 1 || path !~ /^\// || path ~ /[[:space:][:cntrl:]]/) path = "-"

    target = output_dir "/" substr(normalized, 1, 10) ".tsv"

    if (previous_target != "" && previous_target != target) {
        close_output(previous_target)
    }

    print normalized "\t" status "\t" duration "\t" path >> target
    previous_target = target
    last_timestamp = normalized
    accepted++
}

{
    if (have_previous) {
        consume(previous)
    }

    previous = $0
    have_previous = 1
}

END {
    if (io_failed) {
        exit 1
    }

    if (have_previous && last_complete) {
        consume(previous)
    }

    if (previous_target != "") {
        close_output(previous_target)
    }

    if (rejected > 0) {
        close_output(output_dir "/rejected.tsv")
    }

    printf "%.0f\t%.0f\t%.0f\t%.0f\t%s\n", \
        consumed, records, accepted, rejected, \
        (last_timestamp == "" ? "-" : last_timestamp) > (output_dir "/stats.tsv")
    close_output(output_dir "/stats.tsv")
}
