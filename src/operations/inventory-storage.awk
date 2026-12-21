BEGIN {
    RS = "\0"
    OFS = "\t"
}

function source_id(value) {
    return value ~ /^[a-z0-9][a-z0-9_-]{0,63}$/
}

function batch_name(value) {
    return value ~ /^batch-[A-Za-z0-9_-]+$/
}

function valid_unit_name(kind, value, fields, day, at) {
    if (kind == "http" || kind == "app_logs") return value ~ /^batch-[1-9][0-9]*-[0-9]+-[0-9]+-[0-9]+$/
    if (kind == "availability" || kind == "infra_events") return value ~ /^batch-[1-9][0-9]*$/
    if (kind !~ /^ops_/) return value ~ /^batch-[0-9]+-[A-Za-z0-9]{6}$/
    day = substr(value, 1, 10)
    if (!match(day, /^([0-9]{4})-([0-9]{2})-([0-9]{2})$/, fields) || fields[1] + 0 < 1) return 0
    at = mktime(fields[1] " " fields[2] " " fields[3] " 00 00 00", 1)
    return strftime("%Y-%m-%d", at, 1) == day
}

function group_name(path, parts, count) {
    count = split(path, parts, "/")
    if (parts[1] == "state" || parts[1] == "logs") return parts[1]
    if (parts[1] != "data") return "other"
    if (parts[2] == "http" || parts[2] == "availability") return "data/" parts[2]
    if (parts[2] == "application" && parts[3] ~ /^(logs|status)$/) return "data/application/" parts[3]
    if (parts[2] == "infrastructure" && parts[3] ~ /^(host|filesystems|events|sysstat)$/) return "data/infrastructure/" parts[3]
    if (parts[2] == "operations" && parts[3] ~ /^(runs|heartbeat)$/) return "data/operations/" parts[3]
    return "other"
}

function identify_unit(path, parts, count) {
    unit_kind = ""
    unit_parent = ""
    count = split(path, parts, "/")
    if (parts[1] != "data") return ""
    if (parts[2] == "http" && count >= 3 && batch_name(parts[3])) {
        unit_kind = "http"
        unit_parent = "data/http"
        return unit_parent "/" parts[3]
    }
    if (parts[2] == "availability" && count >= 4 && source_id(parts[3]) && batch_name(parts[4])) {
        unit_kind = "availability"
        unit_parent = "data/availability/" parts[3]
        return unit_parent "/" parts[4]
    }
    if (parts[2] == "application" && parts[3] ~ /^(logs|status)$/ \
        && count >= 5 && source_id(parts[4]) && batch_name(parts[5])) {
        unit_kind = parts[3] == "logs" ? "app_logs" : "app_status"
        unit_parent = "data/application/" parts[3] "/" parts[4]
        return unit_parent "/" parts[5]
    }
    if (parts[2] == "infrastructure" && parts[3] ~ /^(host|filesystems|events)$/ \
        && count >= 5 && source_id(parts[4]) && batch_name(parts[5])) {
        unit_kind = "infra_" parts[3]
        unit_parent = "data/infrastructure/" parts[3] "/" parts[4]
        return unit_parent "/" parts[5]
    }
    if (parts[2] == "operations" && parts[3] == "runs" && count == 6 \
        && parts[4] ~ /^(portal|db-main)$/ && source_id(parts[5]) \
        && parts[6] ~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}\.tsv(\.gz)?$/) {
        unit_kind = "ops_runs"
        unit_parent = "data/operations/runs/" parts[4] "/" parts[5]
        return path
    }
    if (parts[2] == "operations" && parts[3] == "heartbeat" && count == 5 \
        && parts[4] ~ /^(portal|db-main)$/ && parts[5] ~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}\.tsv(\.gz)?$/) {
        unit_kind = "ops_heartbeat"
        unit_parent = "data/operations/heartbeat/" parts[4]
        return path
    }
    return ""
}

function allowed_child(kind, name) {
    if (kind == "http") return name ~ /^(stats|checkpoint|rejected)\.tsv$/ \
        || name ~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}\.tsv(\.gz)?$/
    if (kind == "app_logs") return name ~ /^(stats|checkpoint|rejected)\.tsv$/ \
        || name ~ /^(events|undated)\.tsv(\.gz)?$/
    if (kind == "app_status") return name == "snapshot.tsv" || name ~ /^metrics\.tsv(\.gz)?$/
    if (kind == "availability") return name == "policy.tsv" || name ~ /^(public|profile)\.tsv(\.gz)?$/
    if (kind ~ /^infra_/) return name ~ /^(snapshot|stats|checkpoint)\.tsv$/ || name ~ /^records\.tsv(\.gz)?$/
    return 0
}

{
    remainder = $0
    for (item = 1; item <= 7; item++) {
        separator = index(remainder, "\t")
        if (!separator) break
        fields[item] = substr(remainder, 1, separator - 1)
        remainder = substr(remainder, separator + 1)
    }
    if (item != 8 || fields[1] !~ /^[fdl]$/ || fields[2] !~ /^[0-9]+$/ \
        || fields[3] !~ /^[0-9]+$/ || fields[4] !~ /^[0-9]+$/ || fields[5] !~ /^[0-9]+$/ \
        || fields[6] !~ /^-?[0-9]+([.][0-9]+)?$/ || fields[7] !~ /^[0-9]+$/ \
        || remainder ~ /[[:cntrl:]]/) {
        unsafe++
        next
    }
    type = fields[1]
    path = remainder
    allocated = fields[4] * 512
    apparent = fields[5] + 0
    mtime = fields[6] + 0
    if (fields[2] != root_device || type == "l" || (type == "f" && fields[7] + 0 > 1)) unsafe++
    if (type == "d" && path ~ /(^|\/)\.pending\.[^/]+$/) pending++
    if (type == "f" && path ~ /^state\/operations\/jobs\/[a-z0-9_-]+\/running\.tsv$/) running++
    group = group_name(path)
    group_allocated[group] += allocated
    group_apparent[group] += apparent
    group_entries[group]++
    total_allocated += allocated
    total_apparent += apparent
    total_entries++
    unit = identify_unit(path)
    if (unit == "") {
        protected_entries++
        next
    }
    kinds[unit] = unit_kind
    parents[unit] = unit_parent
    if (!valid_unit_name(unit_kind, substr(unit, length(unit_parent) + 2))) bad[unit] = 1
    unit_allocated[unit] += allocated
    unit_apparent[unit] += apparent
    if (!(unit in newest) || mtime > newest[unit]) newest[unit] = mtime
    if (unit_kind ~ /^ops_/) {
        if (type != "f") bad[unit] = 1
        plain = path
        sub(/\.gz$/, "", plain)
        if (plain in variants && variants[plain] != path) {
            bad[unit] = 1
            bad[variants[plain]] = 1
        }
        variants[plain] = path
    } else if (path == unit) {
        if (type != "d") bad[unit] = 1
    } else {
        name = substr(path, length(unit) + 2)
        if (type != "f" || index(name, "/") || !allowed_child(unit_kind, name)) bad[unit] = 1
        plain = path
        sub(/\.gz$/, "", plain)
        if (plain in variants && variants[plain] != path) bad[unit] = 1
        variants[plain] = path
    }
}

END {
    printf "S\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\n", \
        unsafe, pending, running, protected_entries, total_allocated, total_apparent, total_entries
    count = asorti(group_allocated, order)
    for (item = 1; item <= count; item++) {
        group = order[item]
        printf "G\t%s\t%.0f\t%.0f\t%.0f\n", group, group_allocated[group], group_apparent[group], group_entries[group]
    }
    for (unit in kinds) {
        parent = parents[unit]
        if (bad[unit]) continue
        if (!(parent in latest) || newest[unit] > latest[parent]) latest[parent] = newest[unit]
    }
    count = asorti(kinds, order)
    for (item = 1; item <= count; item++) {
        unit = order[item]
        printf "U\t%s\t%s\t%.6f\t%.0f\t%.0f\t%d\t%d\n", \
            kinds[unit], unit, newest[unit], unit_allocated[unit], unit_apparent[unit], \
            ((parents[unit] in latest) && newest[unit] == latest[parents[unit]]), bad[unit] + 0
    }
}
