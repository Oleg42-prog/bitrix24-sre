BEGIN {
    FS = "\t"
    count = split("Uptime Threads_connected Threads_running Questions Queries Connections Aborted_connects Aborted_clients Connection_errors_max_connections Slow_queries Innodb_row_lock_current_waits Innodb_row_lock_waits Innodb_row_lock_time Bytes_received Bytes_sent max_connections server_uuid", names, " ")

    for (item = 1; item <= count; item++) {
        allowed[tolower(names[item])] = 1
    }
}

{
    name = tolower($1)

    if (NF != 2 || !(name in allowed) || name in values) {
        invalid = 1
        next
    }

    if (name == "server_uuid") {
        if ($2 !~ /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/) {
            invalid = 1
        }
    } else if ($2 !~ /^[0-9]{1,20}$/ || (length($2) == 20 && "x" $2 > "x18446744073709551615")) {
        invalid = 1
    }

    values[name] = $2
}

END {
    if (invalid || !("uptime" in values) || !("threads_connected" in values) \
        || !("threads_running" in values) || !("max_connections" in values) || !("server_uuid" in values) \
        || values["max_connections"] + 0 == 0) {
        exit 1
    }

    count = asorti(values, order)

    for (item = 1; item <= count; item++) {
        name = order[item]
        print name "\t" values[name]
    }
}
