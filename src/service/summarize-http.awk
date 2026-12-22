BEGIN {
    FS = "\t"
}

function valid_timestamp(value, year, month, day, days) {
    if (value !~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$/) {
        return 0
    }

    year = substr(value, 1, 4) + 0
    month = substr(value, 6, 2) + 0
    day = substr(value, 9, 2) + 0

    if (year < 1 || month < 1 || month > 12) {
        return 0
    }

    if (month == 2) {
        days = 28 + (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0))
    } else {
        days = month == 4 || month == 6 || month == 9 || month == 11 ? 30 : 31
    }

    return day >= 1 && day <= days && substr(value, 12, 2) + 0 <= 23 \
        && substr(value, 15, 2) + 0 <= 59 && substr(value, 18, 2) + 0 <= 59
}

function close_output(path) {
    if (close(path) != 0) {
        print "Cannot flush HTTP report temporary data." > "/dev/stderr"
        exit 1
    }
}

{
    if ((NF != 3 && NF != 4) || !valid_timestamp($1) || $2 !~ /^[0-9]{3}$/ || $3 !~ /^[0-9]+([.][0-9]+)?$/ \
        || (NF == 4 && $4 != "-" && ($4 !~ /^\// || $4 ~ /[?#[:space:][:cntrl:]]/))) {
        malformed++
        next
    }

    if ($1 < start_utc || $1 >= end_utc) {
        next
    }

    total++
    statuses[$2]++

    if (first_timestamp == "" || $1 < first_timestamp) {
        first_timestamp = $1
    }

    if (last_timestamp == "" || $1 > last_timestamp) {
        last_timestamp = $1
    }

    if ($2 + 0 >= 200 && $2 + 0 < 400) {
        group = 1
        if (threshold != "" && $3 + 0 <= threshold + 0) {
            successful_and_fast++
        }
    } else if ($2 + 0 >= 400 && $2 + 0 < 600) {
        group = 2
    } else {
        group = 3
    }

    counts[group]++
    print group "\t" $3
}

END {
    printf "%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%s\t%s\t%.0f\n", \
        total, counts[1], counts[2], counts[3], malformed, \
        (first_timestamp == "" ? "-" : first_timestamp), \
        (last_timestamp == "" ? "-" : last_timestamp), successful_and_fast > (output_dir "/totals.tsv")
    close_output(output_dir "/totals.tsv")

    for (status in statuses) {
        printf "%s\t%.0f\n", status, statuses[status] > (output_dir "/statuses.tsv")
    }

    if (total > 0) {
        close_output(output_dir "/statuses.tsv")
    }
}
