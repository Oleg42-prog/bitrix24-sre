function integer(value, unsigned) {
    unsigned = value
    sub(/^-/, "", unsigned)
    return unsigned ~ /^[0-9]{1,20}$/ && (length(unsigned) < 20 || "x" unsigned <= "x18446744073709551615")
}

NR == 2 {
    if (NF != 6) { invalid = 1; next }
    split("space_total_bytes space_used_bytes space_available_bytes inodes_total inodes_used inodes_free", names, " ")

    for (item = 1; item <= 6; item++) {
        if ($item == "-" && item >= 4) continue
        if (!integer($item) || (item != 3 && $item + 0 < 0)) invalid = 1
        values[names[item]] = $item
    }

    if ($1 + 0 < $2 + 0 || $3 + 0 > $1 + 0) invalid = 1
    if ($4 != "-" && ($5 + 0 > $4 + 0 || $6 + 0 > $4 + 0)) invalid = 1
    if (($4 == "-" || $5 == "-" || $6 == "-") && !($4 == "-" && $5 == "-" && $6 == "-")) invalid = 1
}

END {
    if (NR != 2 || invalid) exit 1
    for (name in values) printf "M\t%s\t%s\tfilesystem\t%s\t%s\t%s\t0\n", timestamp, source_id, entity, name, values[name]
    if (values["space_total_bytes"] + 0 > 0) printf "M\t%s\t%s\tfilesystem\t%s\tspace_available_pct\t%.6f\t0\n", \
        timestamp, source_id, entity, values["space_available_bytes"] / values["space_total_bytes"] * 100
    if (values["inodes_total"] + 0 > 0) printf "M\t%s\t%s\tfilesystem\t%s\tinodes_free_pct\t%.6f\t0\n", \
        timestamp, source_id, entity, values["inodes_free"] / values["inodes_total"] * 100
}
