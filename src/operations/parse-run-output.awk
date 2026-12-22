BEGIN {
    split("read accepted events rejected ignored undated remaining rows batch_limit_reached incomplete_tail pending_record archive_bootstrap archive_files_remaining archive_remaining_bytes", names, " ")
    for (item in names) allowed[names[item]] = 1
}

function valid_time(value, fields, epoch) {
    if (!match(value, /^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z$/, fields)) return 0
    if (fields[1] + 0 < 1) return 0
    epoch = mktime(fields[1] " " fields[2] " " fields[3] " " fields[4] " " fields[5] " " fields[6], 1)
    return strftime("%Y-%m-%dT%H:%M:%SZ", epoch, 1) == value
}

{
    for (item = 1; item <= NF; item++) {
        separator = index($item, "=")
        if (!separator) continue
        name = substr($item, 1, separator - 1)
        value = substr($item, separator + 1)
        if (!(name in allowed) && name != "last_timestamp") continue
        if (name == "last_timestamp" && value == "-") continue
        if ((name == "last_timestamp" && !valid_time(value)) \
            || (name in allowed && value !~ /^(0|[1-9][0-9]{0,14})$/)) {
            invalid = 1
            continue
        }
        if (name in values && values[name] != value) invalid = 1
        values[name] = value
    }
}

END {
    if (invalid) exit 1
    count = asorti(values, order)
    if (count == 0) {
        print "-"
    } else {
        for (item = 1; item <= count; item++) {
            name = order[item]
            printf "%s%s=%s", item == 1 ? "" : ";", name, values[name]
        }
        printf "\n"
    }
}
