def utc_time:
    if type != "object" then error("invalid UTC timestamp object")
    elif .utc != 1 and .utc != true then error("non-UTC timestamp")
    elif .date == "" then
        .time
        | if type == "string" and test("^[0-9]{1,12}$") then tonumber
          elif type == "number" then .
          else error("invalid UTC epoch timestamp") end
        | if . < 0 or . > 253402300799 or . != floor then error("invalid UTC epoch range")
          else gmtime | strftime("%Y-%m-%dT%H:%M:%SZ") end
    elif (.date | type) == "string" and (.time | type) == "string" then
        if (.date | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) and (.time | test("^[0-9]{2}:[0-9]{2}:[0-9]{2}$")) then
            (.date + "T" + .time + "Z") as $time
            | if ($time | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime | strftime("%Y-%m-%dT%H:%M:%SZ")) == $time
              then $time else error("invalid UTC calendar date") end
        else error("invalid UTC date/time format") end
    else error("invalid UTC timestamp fields") end;

def entity:
    if type != "string" or length == 0 or length > 1024 then error("invalid entity") else @uri end;

def metrics($map; $area; $entity; $time; $interval):
    . as $values | $map | to_entries[] | .key as $key | .value as $name
    | if $values | has($key) then
        $values[$key] as $value
        | if ($value | type) != "number" or $value < 0 or $value > 18446744073709551615
          then error("invalid metric")
          else ["M", $time, $source_id, $area, $entity, $name, ($value | tostring), ($interval | tostring)] end
      else empty end;

if (.sysstat.hosts | type) != "array" or (.sysstat.hosts | length) != 1 then error("expected one sysstat host") else .sysstat.hosts[0] end
| if (.statistics | type) != "array" then error("missing statistics") else . end
| (
    (.statistics[] | select(. != {})
     | . as $sample | (.timestamp | utc_time) as $time | .timestamp.interval as $interval
     | if ($interval | type) != "number" or $interval < 0 or $interval > 31536000 then error("invalid interval") else . end
     | (
        (."cpu-load"[]?
         | (.cpu | if type == "number" then tostring else . end
            | if type == "string" and test("^(all|[0-9]+)$") then . else error("invalid CPU identity") end) as $cpu
         | metrics({usr:"usr_pct", user:"usr_pct", nice:"nice_pct", sys:"sys_pct", system:"sys_pct", iowait:"iowait_pct", steal:"steal_pct", irq:"irq_pct", soft:"soft_pct", guest:"guest_pct", gnice:"gnice_pct", idle:"idle_pct"}; "cpu"; $cpu; $time; $interval)),
        ((.queue // {}) | metrics({"runq-sz":"runnable", "blocked":"blocked", "ldavg-1":"load1", "ldavg-5":"load5", "ldavg-15":"load15"}; "queue"; "system"; $time; 0)),
        ((.memory // {}) | metrics({memfree:"free_kib", avail:"available_kib", memused:"used_kib", "memused-percent":"used_pct", buffers:"buffers_kib", cached:"cached_kib", dirty:"dirty_kib"}; "memory"; "system"; $time; 0)),
        ((.memory // {}) | metrics({swpfree:"free_kib", swpused:"used_kib", "swpused-percent":"used_pct", swpcad:"cached_kib"}; "swap"; "system"; $time; 0)),
        ((."swap-pages" // {}) | metrics({pswpin:"in_pages_per_s", pswpout:"out_pages_per_s"}; "swap"; "system"; $time; $interval)),
        (.disk[]?
         | (."disk-device" | entity) as $disk
         | metrics({tps:"iops", rkB:"read_kib_per_s", wkB:"write_kib_per_s", dkB:"discard_kib_per_s", "areq-sz":"request_kib", "aqu-sz":"queue", await:"await_ms", "util-percent":"util_pct"}; "disk"; $disk; $time; $interval)),
        (.network."net-dev"[]?
         | (.iface | entity) as $iface
         | metrics({rxpck:"rx_packets_per_s", txpck:"tx_packets_per_s", rxkB:"rx_kib_per_s", txkB:"tx_kib_per_s", "ifutil-percent":"util_pct"}; "network"; $iface; $time; $interval)),
        (.network."net-edev"[]?
         | (.iface | entity) as $iface
         | metrics({rxerr:"rx_errors_per_s", txerr:"tx_errors_per_s", coll:"collisions_per_s", rxdrop:"rx_drops_per_s", txdrop:"tx_drops_per_s", txcarr:"tx_carrier_per_s", rxfram:"rx_frame_per_s", rxfifo:"rx_fifo_per_s", txfifo:"tx_fifo_per_s"}; "network"; $iface; $time; $interval))
     )),
    (.restarts[]? | .boot | utc_time | ["B", ., $source_id, "system", "-", "sysstat_restart", "-", "-"])
  ) | @tsv
