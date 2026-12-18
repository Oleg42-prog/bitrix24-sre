BEGIN {
    FS = "\t"
    boot = previous_boot
    cursor = previous_cursor
    last_time = "-"
}

{
    if (NF != 6 || $1 == previous_cursor || $1 in seen) {
        invalid = 1
        exit 1
    }

    seen[$1] = 1
    entries++
    cursor = $1
    last_time = $3

    if ($2 != boot) {
        printf "E\t%s\t%s\tsystem\t%s\tboot_observed\t%s\t%s\n", $3, source_id, $2, $4, $1
        events++
        boot_changes++
        boot = $2
    }

    if ($6 == "1") {
        rejected++
    } else if ($5 == "-") {
        ignored++
    } else {
        categorized++
        printf "E\t%s\t%s\tsystem\t%s\t%s\t%s\t%s\n", $3, source_id, $2, $5, $4, $1
        events++
    }
}

END {
    if (invalid) exit 1
    printf "%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\n", entries, categorized, ignored, rejected, events, boot_changes > (output_dir "/stats.tsv")
    if (close(output_dir "/stats.tsv") != 0) exit 1
    printf "%s\t%s\t%s\n", cursor, boot, last_time > (output_dir "/position.tsv")
    if (close(output_dir "/position.tsv") != 0) exit 1
}
