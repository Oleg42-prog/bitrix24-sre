BEGIN {
    count = split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", names, " ")

    for (item = 1; item <= count; item++) {
        months[names[item]] = item
    }

    last_timestamp = "-"
}

function calendar_time(year, month, day, hour, minute, second, utc, value, specification) {
    if (year < 1 || year > 9999 || month < 1 || month > 12 || day < 1 || day > 31 \
        || hour > 23 || minute > 59 || second > 59) {
        return ""
    }

    specification = sprintf("%04d %02d %02d %02d %02d %02d", year, month, day, hour, minute, second)
    value = mktime(specification, utc)

    if (strftime("%Y %m %d %H %M %S", value, utc) != specification) {
        return ""
    }

    return value
}

function timestamp(value, fields, epoch, offset, result) {
    if (!match(value, /^([0-9]{4})[-\/]([0-9]{2})[-\/]([0-9]{2})[T ]([0-9]{2}):([0-9]{2}):([0-9]{2})([.][0-9]+)?(Z|[+-][0-9]{2}:?[0-9]{2})?$/, fields)) {
        return ""
    }

    epoch = calendar_time(fields[1] + 0, fields[2] + 0, fields[3] + 0, \
        fields[4] + 0, fields[5] + 0, fields[6] + 0, fields[8] != "")

    if (epoch == "") {
        return ""
    }

    if (fields[8] != "" && fields[8] != "Z") {
        gsub(/:/, "", fields[8])

        if (substr(fields[8], 2, 2) + 0 > 23 || substr(fields[8], 4, 2) + 0 > 59) {
            return ""
        }

        offset = (substr(fields[8], 2, 2) * 60 + substr(fields[8], 4, 2)) * 60
        epoch += substr(fields[8], 1, 1) == "-" ? offset : -offset
    }

    result = strftime("%Y-%m-%dT%H:%M:%SZ", epoch, 1)
    return result ~ /^[0-9]{4}-/ ? result : ""
}

function opcache_header(line, fields) {
    return kind == "apache_error" \
        && match(line, /^[A-Za-z]{3} ([A-Za-z]{3}) +([0-9]{1,2}) ([0-9]{2}):([0-9]{2}):([0-9]{2}) ([0-9]{4}) \([0-9]+\): (Fatal Error|Error|Warning|Message|Debug)([[:space:]]|$)/, fields)
}

function header_time(line, fields, value, zone, epoch) {
    if (match(line, /^([0-9]{4}[-\/][0-9]{2}[-\/][0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]+)?(Z|[+-][0-9]{2}:?[0-9]{2})?)([[:space:]]|$)/, fields)) {
        return timestamp(fields[1])
    }

    if (match(line, /^\[[A-Za-z]{3} ([A-Za-z]{3}) +([0-9]{1,2}) ([0-9]{2}):([0-9]{2}):([0-9]{2})([.][0-9]+)? ([0-9]{4})\]/, fields)) {
        epoch = calendar_time(fields[7] + 0, months[fields[1]] + 0, fields[2] + 0, \
            fields[3] + 0, fields[4] + 0, fields[5] + 0, 0)
        return epoch == "" ? "" : strftime("%Y-%m-%dT%H:%M:%SZ", epoch, 1)
    }

    if (opcache_header(line, fields)) {
        epoch = calendar_time(fields[6] + 0, months[fields[1]] + 0, fields[2] + 0, \
            fields[3] + 0, fields[4] + 0, fields[5] + 0, 0)
        return epoch == "" ? "" : strftime("%Y-%m-%dT%H:%M:%SZ", epoch, 1)
    }

    if (match(line, /^\[([0-9]{2})-([A-Za-z]{3})-([0-9]{4}) ([0-9]{2}):([0-9]{2}):([0-9]{2})( ([A-Za-z0-9_+\/:.-]+))?\]/, fields)) {
        zone = fields[8]
        value = sprintf("%04d-%02d-%02dT%s:%s:%s", fields[3], months[fields[2]], fields[1], fields[4], fields[5], fields[6])

        if (zone == "UTC" || zone == "GMT" || zone == "Z") {
            return timestamp(value "Z")
        }

        if (zone ~ /^[+-][0-9]{2}:?[0-9]{2}$/) {
            return timestamp(value zone)
        }

        return zone == "" || zone == source_timezone ? timestamp(value) : ""
    }

    return ""
}

function safe_level(line, fields, value) {
    if (opcache_header(line, fields)) {
        value = fields[7]
        if (value == "Fatal Error") return "error"
        if (value == "Warning") return "warn"
        if (value == "Message") return "info"
        return tolower(value)
    }

    if (match(line, /\[([a-z_]+:)?(emerg|alert|crit|error|warn|warning|notice|info|debug|System|ERROR|Warning|Note)\]/, fields)) {
        value = tolower(fields[2])

        if (value == "warning") {
            value = "warn"
        } else if (value == "system" || value == "note") {
            value = "info"
        }

        return value
    }

    if (line ~ /PHP (Fatal|Parse) error|UNCAUGHT_EXCEPTION|FATAL_ERROR/) {
        return "error"
    }

    if (line ~ /PHP Warning/) {
        return "warn"
    }

    if (line ~ /PHP (Notice|Deprecated)/) {
        return "notice"
    }

    return "unknown"
}

function nginx_message(line, result, position, char, quote, escaped) {
    for (position = 1; position <= length(line); position++) {
        char = substr(line, position, 1)

        if (quote != "") {
            if (escaped) escaped = 0
            else if (char == "\\") escaped = 1
            else if (char == quote) {
                quote = ""
                result = result "\""
            }
        } else if (char == "\"" || char == "'") {
            quote = char
            result = result "\""
        } else if (char == "," && substr(line, position) ~ /^, (client|server|request|subrequest|upstream|host|referrer):/) {
            break
        } else {
            result = result char
        }
    }

    return tolower(result)
}

function nginx_category(line, lower, upstream) {
    sub(/^[0-9]{4}[-\/][0-9]{2}[-\/][0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]+)?(Z|[+-][0-9]{2}:?[0-9]{2})?[[:space:]]+/, "", line)
    sub(/^\[(emerg|alert|crit|error|warn|warning|notice|info|debug)\][[:space:]]*/, "", line)
    sub(/^[0-9]+#[0-9]+:[[:space:]]*/, "", line)
    sub(/^\*[0-9]+[[:space:]]+/, "", line)
    lower = tolower(line)

    if (lower ~ /^no "ssl_certificate" is defined for /) return "tls_certificate_error"
    if (lower ~ /^fastcgi sent in stderr: /) {
        if (lower ~ /^fastcgi sent in stderr: "(php message:[[:space:]]*)?php fatal error:/) return "php_fatal"
        if (lower ~ /^fastcgi sent in stderr: "(php message:[[:space:]]*)?php parse error:/) return "php_parse"
        if (lower ~ /^fastcgi sent in stderr: "(php message:[[:space:]]*)?php warning:/) return "php_warning"
        if (lower ~ /^fastcgi sent in stderr: "(php message:[[:space:]]*)?php deprecated:/) return "php_deprecated"
        if (lower ~ /^fastcgi sent in stderr: "(php message:[[:space:]]*)?php notice:/) return "php_notice"
        if (lower ~ /^fastcgi sent in stderr: "primary script unknown([";[:space:]]|$)/) return "fastcgi_script_not_found"
        return "fastcgi_stderr"
    }

    lower = nginx_message(line)
    upstream = lower ~ /(^|[[:space:]])upstream([[:space:]:,]|$)/

    if (lower ~ /worker_connections are not enough/) return "worker_limit"
    if (lower ~ /too many open files|worker_connections exceed open file resource limit/) return "file_descriptor_limit"
    if (lower ~ /no space left on device|disk quota exceeded/) return "disk_full"
    if (lower ~ /cannot allocate memory|^could not allocate |^ngx_slab_alloc\(\) failed|^malloc\(\) failed/) return "memory_allocation_failed"
    if (lower ~ /^bind\(\) .* failed/) return "listen_bind_failed"
    if (lower ~ /^(limiting requests|delaying request|limiting connections), dry run([,[:space:]]|$)/) return "rate_limit_dry_run"
    if (lower ~ /^limiting requests([,[:space:]]|$)/) return "request_rate_limited"
    if (lower ~ /^delaying request([,[:space:]]|$)/) return "request_rate_delayed"
    if (lower ~ /^limiting connections([,[:space:]]|$)/) return "connection_rate_limited"
    if (lower ~ /^an upstream response is buffered to a temporary file/) return "upstream_response_buffered"
    if (lower ~ /^a client request body is buffered to a temporary file/) return "client_body_buffered"

    if (upstream && lower ~ /(^|[[:space:]])(ssl|tls)([[:space:]:]|$)|(^|[[:space:]])ssl_[a-z0-9_]+\(\)/) return "upstream_tls_error"
    if (lower ~ /ssl handshak/ && lower ~ /timed out/) return "tls_handshake_timeout"
    if (lower ~ /^cannot load certificate|^ssl_ctx_use_(certificate|privatekey)|^client ssl certificate verify error|^client sent no required ssl certificate/) return "tls_certificate_error"
    if (lower ~ /^ssl_do_handshake\(\) failed|^peer closed connection in ssl handshake|^ssl handshak.*failed/) return "tls_handshake_failed"
    if (lower ~ /^client (prematurely )?closed connection/) return "client_connection_closed"

    if (upstream) {
        if (lower ~ /timed out/) {
            if (lower ~ /while connecting to upstream/) return "upstream_connect_timeout"
            if (lower ~ /while reading response header from upstream/) return "upstream_header_timeout"
            if (lower ~ /while sending (request|to upstream)/) return "upstream_send_timeout"
            if (lower ~ /while reading (upstream|response body from upstream)/) return "upstream_read_timeout"
            return "upstream_timeout"
        }
        if (lower ~ /connection refused/) return "upstream_connection_refused"
        if (lower ~ /connection reset by peer/) return "upstream_connection_reset"
        if (lower ~ /^upstream prematurely closed connection|^upstream closed connection/) return "upstream_connection_closed"
        if (lower ~ /^no live upstreams|^upstream server temporarily disabled/) return "upstream_unavailable"
        if (lower ~ /^upstream sent too big header/) return "upstream_header_too_large"
        if (lower ~ /^upstream sent (invalid|no valid|duplicate|more data than specified)/) return "upstream_invalid_response"
        if (lower ~ /^connect\(\) .*failed|^connect\(\) failed/) return "upstream_connect_failed"
    }

    if (lower ~ /^client intended to send too large (body|chunked body)|^client sent too large (body|request body)/) return "client_body_too_large"
    if (lower ~ /^client sent too (large|long) header/) return "client_header_too_large"
    if (lower ~ /^client sent too long (uri|request line)/) return "client_uri_too_long"
    if (lower ~ /^client sent (invalid|no |http\/|plain http|too many header)/) return "client_invalid_request"
    if (lower ~ /^client timed out/) return "client_timeout"
    if (lower ~ /connection reset by peer|broken pipe/ && lower ~ /while (reading client|reading request|sending to client|keepalive)/) return "client_connection_closed"
    if (lower ~ /^directory index of .* is forbidden/) return "directory_index_forbidden"
    if (lower ~ /^access forbidden by rule/) return "access_forbidden"
    if (lower ~ /^(open|openat|stat|lstat)\(\) .*failed \([0-9]+: no such file or directory\)/ \
        || lower ~ /^"" is not found \([0-9]+: no such file or directory\)/) return "file_not_found"
    if (lower ~ /^(open|openat|stat|lstat|mkdir|unlink|rename)\(\) .*failed \([0-9]+: permission denied\)/) return "file_permission_denied"
    if (lower ~ /^rewrite or internal redirection cycle/) return "rewrite_cycle"
    if (lower ~ /^user "" was not found|^user "": password mismatch|^no user\/password was provided for basic authentication|^auth request unexpected status:/) return "auth_failure"
    if (lower ~ /^no resolver defined to resolve | could not be resolved \(|^host not found in upstream/) return "resolver_error"
    if (lower ~ /^unknown directive |^invalid number of arguments |^unexpected (""|end of file).* in |^"" directive (is not allowed here|is duplicate)|^invalid value .*directive/) return "configuration_error"
    if (lower ~ /^reconfiguring([[:space:]]|$)|^signal 1 \(sighup\) received.*reconfiguring/) return "configuration_reload"
    if (lower ~ /^start worker process(es| [0-9]+)|^nginx\/[0-9]|^using the .* event method/) return "startup"
    if (lower ~ /^gracefully shutting down|^exiting$|^exit$|^signal (3|15) .*received.*(exiting|shutting down)/) return "shutdown"
    if (lower ~ /^(worker |master |cache manager |cache loader )?process [0-9]+ exited on signal (4|6|7|8|11)([^0-9]|$)/) return "crash"
    if (lower ~ /^connect\(\) failed .*connection refused/) return "connection_refused"
    if (lower ~ /^(recv|readv|send|sendfile|writev)\(\) failed .*connection reset by peer/) return "connection_closed"
    if (lower ~ /^ssl(_[a-z0-9_]+\(\))? .*failed|^ssl_read\(\) failed|^ssl_write\(\) failed/) return "tls"
    return "other"
}

function category(line, lower) {
    if (kind == "nginx_error") return nginx_category(line)
    lower = tolower(line)

    if (lower ~ /uncaught_exception/) return "uncaught_exception"
    if (lower ~ /php fatal error|fatal_error|allowed memory size.*exhausted/) return "php_fatal"
    if (lower ~ /php parse error/) return "php_parse"
    if (lower ~ /php warning/) return "php_warning"
    if (lower ~ /php deprecated/) return "php_deprecated"
    if (lower ~ /php notice/) return "php_notice"
    if (lower ~ /maxrequestworkers|server reached.*workers|worker_connections are not enough/) return "worker_limit"
    if (lower ~ /too many connections/) return "connection_limit"
    if (lower ~ /timed out|timeout/) return "timeout"
    if (lower ~ /connection refused/) return "connection_refused"
    if (lower ~ /prematurely closed|connection reset by peer/) return "connection_closed"
    if (lower ~ /permission denied/) return "permission_denied"
    if (lower ~ /deadlock/) return "deadlock"
    if (lower ~ /crash|assertion|signal 11|segmentation fault/) return "crash"
    if (lower ~ /ready for connections|resuming normal operations/) return "startup"
    if (lower ~ /shutdown|shutting down/) return "shutdown"
    if (lower ~ /ssl|tls/) return "tls"
    return "other"
}

function undated_category(line) {
    if (line ~ /^msmtp:[[:space:]]+/) return "msmtp"
    if (line ~ /^Syntax Warning:[[:space:]]+/) return "syntax_warning"
    if (line ~ /^Syntax Error:[[:space:]]+/) return "syntax_error"
    if (line ~ /^This file looks like ZIP archive or Office 2007 or later file\.[[:space:]]*$/ \
        || line ~ /^Not supported by catdoc[[:space:]]*$/) return "catdoc"
    if (line ~ /^libpng warning:[[:space:]]+/) return "libpng_warning"
    return ""
}

function close_output(path) {
    if (close(path) != 0) {
        io_failed = 1
        print "Cannot flush application log output." > "/dev/stderr"
        exit 1
    }
}

function integer(value) {
    return value ~ /^[0-9]{1,20}$/ && (length(value) < 20 || "x" value <= "x18446744073709551615")
}

function reject(reason, at) {
    rejected++
    printf "%.0f\t%s\n", at, reason >> (output_dir "/rejected.tsv")
}

function record_undated(name, at) {
    undated++
    printf "%.0f\t%s\t%s\t%s\n", at, source_id, kind, name >> (output_dir "/undated.tsv")
}

function emit(time, level, name, duration, lock_time, examined, sent, code) {
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", \
        time, source_id, kind, level, name, duration, lock_time, examined, sent, code \
        >> (output_dir "/events.tsv")
    accepted++
    last_timestamp = time
}

function mark_safe(bytes, lines) {
    safe_consumed = bytes
    safe_records = lines
    safe_accepted = accepted
    safe_rejected = rejected
    safe_ignored = ignored
    safe_undated = undated
    safe_last = last_timestamp
}

function slow_line(line, at, length_bytes, fields, time) {
    if (line ~ /^# Time:/) {
        if (pending) {
            reject("incomplete_slow_header", pending_at)
            ignored--
            mark_safe(consumed - length_bytes, records - 1)
        }

        pending = 0
        time = line
        sub(/^# Time:[[:space:]]*/, "", time)
        slow_time = timestamp(time)

        if (slow_time == "") {
            reject("invalid_slow_timestamp", at)
        } else {
            pending = 1
            pending_at = at
            ignored++
        }
    } else if (line ~ /^# Query_time:/) {
        if (!pending) {
            reject("slow_header_without_time", at)
        } else if (!match(line, /^# Query_time: ([0-9]+([.][0-9]+)?) +Lock_time: ([0-9]+([.][0-9]+)?) +Rows_sent: ([0-9]+) +Rows_examined: ([0-9]+)([[:space:]]|$)/, fields)) {
            reject("invalid_slow_measurements", at)
        } else if (fields[1] + 0 > 1000000000000 || fields[3] + 0 > 1000000000000 \
            || !integer(fields[5]) || !integer(fields[6])) {
            reject("invalid_slow_measurements", at)
        } else {
            emit(slow_time, "info", "slow_query", fields[1], fields[3], fields[6], fields[5], "-")
        }

        pending = 0
    } else {
        ignored++
    }

    if (!pending) {
        mark_safe(consumed, records)
    }
}

function consume(line, at, length_bytes, time, level, code, fields, undated_name) {
    at = start_offset + consumed
    length_bytes = length(line) + 1
    consumed += length_bytes
    records++
    sub(/\r$/, "", line)

    if (kind == "mysql_slow") {
        slow_line(line, at, length_bytes)
        return
    }

    time = header_time(line)

    if (time == "") {
        undated_name = kind == "apache_error" ? undated_category(line) : ""

        if (undated_name != "") {
            record_undated(undated_name, at)
        } else if (line ~ /^[[:space:]]*$/ || line ~ /^[[:space:]]*(#[0-9]+|Stack trace:|PHP Stack trace:|thrown in |--+)/ \
            || (kind == "bitrix_exception" && line !~ /^[0-9]{4}-/) \
            || (kind == "mysql_error" \
                && (line ~ /^[[:space:]]*Mutex at 0x[[:xdigit:]]+, Mutex [[:alnum:]_]+ created [^[:space:]]+:[0-9]+, locked by [0-9]+([[:space:]]|$)/ \
                    || line ~ /^InnoDB: ###### Starts InnoDB Monitor for [0-9]+ secs to print diagnostic info:[[:space:]]*$/ \
                    || line ~ /^InnoDB: Pending preads [0-9]+, pwrites [0-9]+[[:space:]]*$/ \
                    || line ~ /^InnoDB: ###### Diagnostic info printed to the standard error stream[[:space:]]*$/ \
                    || line ~ /^={3,}[[:space:]]*$/ \
                    || line ~ /^Per second averages calculated from the last [0-9]+ seconds[[:space:]]*$/ \
                    || line ~ /^(BACKGROUND THREAD|SEMAPHORES)[[:space:]]*$/ \
                    || line ~ /^srv_master_thread loops: [0-9]+ srv_active, [0-9]+ srv_shutdown, [0-9]+ srv_idle[[:space:]]*$/ \
                    || line ~ /^srv_master_thread log flush and writes: [0-9]+[[:space:]]*$/ \
                    || line ~ /^OS WAIT ARRAY INFO: reservation count [0-9]+[[:space:]]*$/))) {
            ignored++
        } else {
            reject("unparsed_or_undated_line", at)
        }
    } else if (line ~ /PHP[[:space:]]+([0-9]+\.|Stack trace:)|Stack trace:/) {
        ignored++
    } else {
        level = safe_level(line)
        code = "-"

        if (match(line, /\[(MY-[0-9]{6})\]/, fields) || match(line, /(^|[[:space:]])(AH[0-9]{5}):/, fields)) {
            code = fields[1] ~ /^MY-/ ? fields[1] : fields[2]
        }

        emit(time, level, category(line), "-", "-", "-", "-", code)
    }

    mark_safe(consumed, records)
}

{
    if (have_previous) {
        consume(previous)
    }

    previous = $0
    have_previous = 1
}

END {
    if (io_failed) {
        exit 1
    }

    if (have_previous && last_complete) {
        consume(previous)
    }

    if (safe_accepted > 0) {
        close_output(output_dir "/events.tsv")
    }

    if (safe_rejected > 0) {
        close_output(output_dir "/rejected.tsv")
    }

    if (safe_undated > 0) {
        close_output(output_dir "/undated.tsv")
    }

    printf "%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%s", \
        safe_consumed, safe_records, safe_accepted, safe_rejected, safe_ignored, \
        (safe_last == "" ? "-" : safe_last) > (output_dir "/stats.tsv")
    if (safe_undated > 0) printf "\t%.0f", safe_undated > (output_dir "/stats.tsv")
    printf "\n" > (output_dir "/stats.tsv")
    close_output(output_dir "/stats.tsv")
}
