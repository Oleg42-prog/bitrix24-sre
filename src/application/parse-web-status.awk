function integer(value) {
    return value ~ /^[0-9]{1,20}$/ && (length(value) < 20 || "x" value <= "x18446744073709551615")
}

function add(name, value) {
    if (name in values || !integer(value)) {
        invalid = 1
    }

    values[name] = value
}

{
    sub(/\r$/, "")

    if (kind == "nginx") {
        if ($0 ~ /^Active connections: [0-9]+[[:space:]]*$/) {
            add("active_connections", $3)
        } else if ($0 ~ /^server accepts handled requests[[:space:]]*$/) {
            header++
        } else if ($0 ~ /^[[:space:]]*[0-9]+ +[0-9]+ +[0-9]+[[:space:]]*$/) {
            add("accepted_connections", $1)
            add("handled_connections", $2)
            add("requests", $3)
        } else if ($0 ~ /^Reading: [0-9]+ Writing: [0-9]+ Waiting: [0-9]+[[:space:]]*$/) {
            add("reading", $2)
            add("writing", $4)
            add("waiting", $6)
        } else if ($0 !~ /^[[:space:]]*$/) {
            invalid = 1
        }
    } else if (match($0, /^(Uptime|ServerUptimeSeconds):[[:space:]]*([0-9]+)[[:space:]]*$/, fields)) {
        if (fields[1] in uptime_fields || !integer(fields[2]) \
            || ("uptime" in values && values["uptime"] != fields[2])) invalid = 1
        uptime_fields[fields[1]] = 1
        values["uptime"] = fields[2]
    } else if (match($0, /^(BusyWorkers|IdleWorkers|Total Accesses|Total kBytes):[[:space:]]*([0-9]+)[[:space:]]*$/, fields)) {
        names["BusyWorkers"] = "busy_workers"
        names["IdleWorkers"] = "idle_workers"
        names["Total Accesses"] = "requests"
        names["Total kBytes"] = "total_kbytes"
        add(names[fields[1]], fields[2])
    }
}

END {
    if (kind == "nginx") {
        if (header != 1 || length(values) != 7 || values["handled_connections"] + 0 > values["accepted_connections"] + 0) {
            invalid = 1
        }
    } else if (!("busy_workers" in values) || !("idle_workers" in values) || !("uptime" in values)) {
        invalid = 1
    }

    if (invalid) {
        exit 1
    }

    if (kind == "apache" && max_workers != "") values["max_workers"] = max_workers

    count = asorti(values, order)

    for (item = 1; item <= count; item++) {
        name = order[item]
        print name "\t" values[name]
    }
}
