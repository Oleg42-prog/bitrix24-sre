BEGIN { FS = "\t" }

function valid_time(value, fields, at) {
    if (!match(value, /^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z$/, fields)) return 0
    if (fields[1] + 0 < 1) return 0
    at = mktime(fields[1] " " fields[2] " " fields[3] " " fields[4] " " fields[5] " " fields[6], 1)
    return strftime("%Y-%m-%dT%H:%M:%SZ", at, 1) == value
}

function observe(value) {
    if (!valid_time(value)) invalid = 1
    else if (latest == "" || value > latest) latest = value
}

{
    if (mode == "http") {
        if ((NF != 3 && NF != 4) || $2 !~ /^[0-9]{3}$/ || $3 !~ /^[0-9]+([.][0-9]+)?$/ \
            || substr($1, 1, 10) != file_day \
            || (NF == 4 && $4 != "-" && ($4 !~ /^\// || $4 ~ /[?#[:space:][:cntrl:]]/))) invalid = 1
        observe($1)
    } else if (mode == "events") {
        if ($1 != "E" || NF != 11 || $3 != source_id) invalid = 1
        observe($2)
    } else if (mode == "undated") {
        if (NF != 6 || $1 != "U" || $2 != "-" || $3 != source_id || $4 != "apache_error" || $6 != "1" \
            || $5 !~ /^(msmtp|syntax_warning|syntax_error|catdoc|libpng_warning)$/) invalid = 1
    } else if (mode == "rejected") {
        if (NF != 2 || $1 !~ /^(0|[1-9][0-9]{0,17})$/ || $2 !~ /^[a-z][a-z0-9_]{0,127}$/) invalid = 1
    } else if (mode == "records") {
        if (NF != 8 || $1 !~ /^[MIEF]$/ || $3 != source_id) invalid = 1
        observe($2)
    } else if (mode == "public" || mode == "profile") {
        if (NF != 10 || $4 != source_id || $5 != mode || $6 !~ /^(Available|Unavailable|Unknown)$/) invalid = 1
        observe($1)
        observe($2)
        observe($3)
    } else if (mode == "policy") {
        if (NF != 9 || $1 != "1" || $2 != source_id) invalid = 1
        observe($7)
        observe($8)
        observe($9)
    } else if (mode == "status") {
        if ($1 == "S") {
            if (NF != 11) invalid = 1
            observe($2)
        } else if ($1 == "D") {
            if ($5 + 0) invalid = 1
        } else invalid = 1
    } else if (mode == "operations") {
        if ($1 == "R") {
            if (NF != 13 || $10 == "incomplete" || $6 == "-") invalid = 1
            if ($4 != "-") observe($4)
            observe($5)
            if ($6 != "-") observe($6)
        } else if ($1 == "H") {
            if (NF != 7) invalid = 1
            observe($3)
            observe($4)
        } else if ($1 == "D") {
            if ($3 + 0 || $4 + 0) invalid = 1
        } else invalid = 1
    } else invalid = 1
}

END {
    if (mode != "operations" && mode != "status" && expected_count + 0 >= 0 && NR != expected_count) invalid = 1
    if ((mode == "operations" || mode == "status") && NR == 0) invalid = 1
    if (invalid) exit 1
    if (mode == "http" && expected_count + 0 < 0) printf "%.0f\t%s\n", NR, (latest == "" ? "-" : latest)
    else print (latest == "" ? "-" : latest)
}
