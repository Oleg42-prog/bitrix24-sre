BEGIN {
    FS = OFS = "\t"
    split("nginx_error apache_error php_error bitrix_exception mysql_error mysql_slow", list, " ")
    for (item in list) log_kinds[list[item]] = 1
    split("emerg alert crit error warn notice info debug unknown", list, " ")
    for (item in list) levels[list[item]] = 1
    split("uncaught_exception php_fatal php_parse php_warning php_deprecated php_notice worker_limit connection_limit timeout connection_refused connection_closed permission_denied deadlock crash startup shutdown tls other slow_query", list, " ")
    for (item in list) categories[list[item]] = 1
    split("upstream_connect_timeout upstream_header_timeout upstream_read_timeout upstream_send_timeout upstream_timeout upstream_connection_refused upstream_connection_reset upstream_connection_closed upstream_connect_failed upstream_unavailable upstream_invalid_response upstream_header_too_large upstream_response_buffered upstream_tls_error client_body_buffered client_body_too_large client_header_too_large client_uri_too_long client_invalid_request client_timeout client_connection_closed request_rate_limited request_rate_delayed connection_rate_limited rate_limit_dry_run access_forbidden directory_index_forbidden file_not_found file_permission_denied rewrite_cycle auth_failure file_descriptor_limit disk_full memory_allocation_failed resolver_error tls_handshake_timeout tls_handshake_failed tls_certificate_error fastcgi_stderr fastcgi_script_not_found listen_bind_failed configuration_error configuration_reload", list, " ")
    for (item in list) nginx_categories[list[item]] = 1
    split("msmtp syntax_warning syntax_error catdoc libpng_warning", list, " ")
    for (item in list) undated_categories[list[item]] = 1
}

function valid_time(value, fields, epoch) {
    if (!match(value, /^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z$/, fields)) return 0
    if (fields[1] + 0 < 1) return 0
    epoch = mktime(fields[1] " " fields[2] " " fields[3] " " fields[4] " " fields[5] " " fields[6], 1)
    return strftime("%Y-%m-%dT%H:%M:%SZ", epoch, 1) == value
}

function number(value) {
    return value ~ /^[0-9]+([.][0-9]+)?$/ && value + 0 <= 1000000000000
}

function integer(value) {
    return value ~ /^[0-9]{1,20}$/ && (length(value) < 20 || "x" value <= "x18446744073709551615")
}

function valid_event(item) {
    if (NF != 10 || !valid_time($1) || $2 != source_id || !($3 in log_kinds) \
        || !($4 in levels) || (!($5 in categories) && !($3 == "nginx_error" && $5 in nginx_categories)) \
        || $10 !~ /^(-|MY-[0-9]{6}|AH[0-9]{5})$/) return 0

    if ($3 == "mysql_slow") {
        if ($5 != "slow_query" || !number($6) || !number($7) || !integer($8) || !integer($9)) return 0
    } else {
        for (item = 6; item <= 9; item++) {
            if ($item != "-") return 0
        }
    }

    return 1
}

mode == "events" {
    if (valid_event()) {
        print "E", $0
    } else {
        malformed++
    }
    next
}

mode == "undated" {
    if (NF != 4 || !integer($1) || $2 != source_id || $3 != "apache_error" \
        || !($4 in undated_categories) || (have_offset && $1 + 0 <= last_offset)) {
        malformed++
    } else {
        print "U", "-", source_id, $3, $4, 1
        last_offset = $1 + 0
        have_offset = 1
    }
    next
}

mode == "status" && NR == 1 {
    time = $1
    id = $2
    kind = $3
    outcome = $4
    reason = $5
    code = $6
    elapsed = $7

    if (NF != 7 || !valid_time(time) || id != source_id || kind !~ /^(nginx|apache|mysql)$/ \
        || outcome !~ /^(ok|error)$/ || code !~ /^[0-9]+$/ || !number(elapsed)) malformed = 1
    if (outcome == "ok" && (reason != "none" || code + 0 != 0)) malformed = 1
    if (outcome == "error" && reason !~ /^(transport_error|http_error|invalid_response|response_too_large|mysql_error)$/) malformed = 1

    if (kind == "nginx") {
        count = split("active_connections accepted_connections handled_connections requests reading writing waiting", names, " ")
    } else if (kind == "apache") {
        count = split("busy_workers idle_workers uptime requests total_kbytes max_workers", names, " ")
    } else {
        count = split("uptime threads_connected threads_running questions queries connections aborted_connects aborted_clients connection_errors_max_connections slow_queries innodb_row_lock_current_waits innodb_row_lock_waits innodb_row_lock_time bytes_received bytes_sent max_connections server_uuid", names, " ")
    }

    for (item = 1; item <= count; item++) allowed[names[item]] = 1
    next
}

mode == "status" {
    if (NF != 2 || !($1 in allowed) || $1 in metrics) {
        malformed = 1
        next
    }

    if ($1 == "server_uuid") {
        if ($2 !~ /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/) malformed = 1
    } else if (!integer($2)) malformed = 1
    if ($1 == "max_workers" && $2 + 0 == 0) malformed = 1
    metrics[$1] = $2
}

END {
    if (mode == "events" || mode == "undated") {
        if (NR != expected_count) {
            print "Application " (mode == "events" ? "event" : "undated message") " count does not match batch metadata." > "/dev/stderr"
            exit 1
        }
    } else {
        if (NR == 0) malformed = 1

        if (outcome == "ok") {
            if (kind == "nginx" && length(metrics) != 7) malformed = 1
            if (kind == "nginx" && metrics["handled_connections"] + 0 > metrics["accepted_connections"] + 0) malformed = 1
            if (kind == "apache" && (!("uptime" in metrics) || !("busy_workers" in metrics) || !("idle_workers" in metrics))) malformed = 1
            if (kind == "mysql" && (!("uptime" in metrics) || !("threads_connected" in metrics) || !("threads_running" in metrics) \
                || !("max_connections" in metrics) || !("server_uuid" in metrics) || metrics["max_connections"] + 0 == 0)) malformed = 1
        } else if (length(metrics) != 0) malformed = 1

        if (!malformed) {
            if (outcome == "error") {
                print "S", time, id, kind, outcome, reason, elapsed, "-", "-", sample_id, code
            } else {
                for (name in metrics) {
                    print "S", time, id, kind, outcome, reason, elapsed, name, metrics[name], sample_id, code
                }
            }
        }
    }

    if (malformed) print "D", "-", source_id, "malformed", malformed
}
