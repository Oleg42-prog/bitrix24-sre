BEGIN {
    RS = "\n"
    ORS = ""
}

{
    text = $0 RT
    size = length(text)
    if (mode == "inspect" && position + size > decoded_limit) {
        failed = 1
        print "Archive exceeds the decoded byte limit.\n" > "/dev/stderr"
        exit 1
    }
    from = position > range_start ? position : range_start
    to = position + size < range_end ? position + size : range_end
    if (to > from) {
        part = substr(text, from - position + 1, to - from)
        printf "%s", part
        emitted += length(part)
        last_newline = substr(part, length(part), 1) == "\n" ? 1 : 0
    }
    position += size
}

END {
    if (failed) exit 1
    if (mode == "inspect") {
        printf "%.0f\t%.0f\t%d\n", position, emitted, last_newline > metadata_file
        if (close(metadata_file) != 0) exit 1
    }
}
