BEGIN {
    RS = "\x00"
}

{ raw = raw $0 RT }

END {
    while ((boundary = index(raw, "\r\n\r\n")) > 0) {
        header = substr(raw, 1, boundary - 1)
        raw = substr(raw, boundary + 4)
        if (!match(header, /^HTTP\/[0-9.]+ +([0-9]{3})/, fields)) exit 1
        status = fields[1] + 0
        if (status >= 100 && status < 200) continue
        found = 1
        break
    }
    if (!found) exit 1
    count = split(header, lines, "\r\n")
    for (item = 2; item <= count; item++) {
        if (tolower(lines[item]) ~ /^location:/) {
            location = lines[item]
            sub(/^[^:]+:[[:space:]]*/, "", location)
            locations++
        }
    }
    printf "%s", raw > (output_dir "/body")
    if (close(output_dir "/body") != 0) exit 1
    if (locations == 1) printf "%s", location > (output_dir "/location")
    else printf "%s", "" > (output_dir "/location")
    if (close(output_dir "/location") != 0) exit 1
}
