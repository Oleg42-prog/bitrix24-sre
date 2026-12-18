# bitrix24-sre

Bash collectors and CLI reports for file-based Bitrix24 monitoring. Collection and reporting are separate; reports read saved history rather than querying applications. The current implementation supports manual HTTPS availability checks, HTTP log collection, application and infrastructure snapshots, plus reporting on registered native sysstat history. Scheduling, Heartbeat, automatic retention and native sysstat collection setup are not configured by these scripts.

Service indicators: SLI-01 is calculated from availability probes; SLI-02/04 from HTTP data; SLI-03 uses the same HTTP data with an explicit time threshold. **SLI-05 is not implemented:** reliable expected background operations, completion results and agreed deadlines are still needed. Error counts or a list of completed jobs do not replace its denominator.

## HTTP collector: production smoke check

Requires Linux, Bash, awk, GNU coreutils and `flock`. The input must use the Nginx `b24perf` format with `time`, `status` and `rt` fields.

1. Copy `collect-http.sh` and `parse-http.awk` from `src/service/` to `/opt/bitrix24-sre/src/service/`, preserving LF line endings. Keep scripts outside the public website directory.
2. Choose a dedicated storage directory outside the website. The example uses `/var/lib/bitrix24-sre`. Check available space and inodes first:

   ```bash
   df -h /var/lib
   df -i /var/lib
   ```

3. Run one bounded collection manually:

   ```bash
   sudo timeout --kill-after=5s 45s nice -n 10 bash \
       /opt/bitrix24-sre/src/service/collect-http.sh \
       /var/log/nginx/perfomance.log \
       /var/lib/bitrix24-sre \
       1048576
   ```

The collector only reads the source log; it does not change Nginx or restart services. It creates its output and state directories automatically. The first run starts at the beginning of the **current log file**, not at its end. The last argument limits input to 1 MiB per run; omitting it uses 8 MiB. This is an input limit, not a strict memory or I/O limit.

### Check the result

- The summary shows `read`, `accepted` and `rejected` record counts, plus unread `remaining` bytes. An unfinished final line waits for a later run.
- Request data: `/var/lib/bitrix24-sre/data/http/batch-*/YYYY-MM-DD.tsv`. Each row contains three tab-separated fields: UTC timestamp, HTTP status, request duration in seconds. URLs and original messages are not copied.
- Batch metadata: `stats.tsv`, `checkpoint.tsv` and, when needed, `rejected.tsv` containing source offsets and rejection reasons.
- Persistent state: `/var/lib/bitrix24-sre/state/http/`. Possible truncation/rewrite gaps are recorded in `gaps.tsv`.

Repeat the **same command with the same storage directory** to resume. Do not delete or edit state to retry a failed run: it prevents duplicate collection.

Exit codes: `0` = completed, `2` = malformed records counted and skipped (valid data was saved), `75` = another collector holds the lock, `124` = timeout. Investigate other nonzero results before continuing.

### Limits

- Renamed logs must remain readable in the same directory until consumed. Compressed archives are not supported. Missing previous sources or detected ambiguous rotations stop collection rather than silently skipping ahead.
- No scheduling, retention, compression or automatic disk cleanup is configured. Watch storage growth and collection backlog; assess production CPU, memory and I/O before scheduling repeated runs.

## HTTP report

Copy `report-http.sh`, `summarize-http.awk` and `format-http-report.awk` from `src/service/` to the same directory on the server, preserving LF line endings. Use the **same storage path as the collector**, not the source log path.

For the last hour:

```bash
sudo timeout --kill-after=5s 60s nice -n 10 bash \
    /opt/bitrix24-sre/src/service/report-http.sh \
    /var/lib/bitrix24-sre \
    1h
```

Supported periods: `1h`, `24h`, `7d`, `30d`. Omitting the period selects `1h`. For an exact UTC interval, replace the period with two timestamps:

```bash
sudo timeout --kill-after=5s 60s nice -n 10 bash \
    /opt/bitrix24-sre/src/service/report-http.sh \
    /var/lib/bitrix24-sre \
    2026-12-17T00:00:00Z \
    2026-12-18T00:00:00Z
```

The start is inclusive; the end is exclusive. Choose an interval containing collected data. The report prints request counts, RPS, HTTP status distribution, HTTP success rate (SLI-02), successful-and-timely rate (SLI-03 when configured), and nearest-rank p50/p95/p99 (SLI-04) in seconds separately for successful and unsuccessful requests. Empty results are shown as `N/A` where appropriate.

### SLI-03: successful and timely requests

Pass `--threshold SECONDS` **before the storage argument**. Replace `THRESHOLD_SECONDS` with the agreed value; no production threshold has been selected:

```bash
sudo timeout --kill-after=5s 60s nice -n 10 bash \
    /opt/bitrix24-sre/src/service/report-http.sh \
    --threshold THRESHOLD_SECONDS \
    /var/lib/bitrix24-sre \
    1h
```

The threshold accepts decimal seconds from 0 through 86400, with a dot and at most six fractional digits. SLI-03 is `count(status 2xx/3xx AND duration <= threshold) / all stored requests × 100%`; the boundary is inclusive. Fast failed requests do not count as successful, and the denominator is the same as SLI-02, including unclassified statuses. With no requests, the result is `N/A`.

Without `--threshold`, SLI-03 is explicitly `N/A`, not calculated using a guessed default. Existing invocations and SLI-02/04 calculations remain valid. No collector change or history migration is required: saved HTTP timestamps, statuses and durations already suffice. The embedded HTTP section of the application report does not supply a threshold; use the HTTP command directly for SLI-03.

The report reads committed batches only, including normalized `.tsv.gz` files when `gzip` is available. It does not read the original Nginx log, contact the portal or database, or modify collected data. Keep batch metadata alongside request files.

**Coverage is not guaranteed:** RPS divides saved requests by the entire selected period. Collector rejection and gap counts describe all available history, not just that period. Missing or uncollected requests are not represented.

Temporary files use `TMPDIR` (default `/tmp`). The sort buffer is 32 MiB, not a total memory limit; long periods may need substantial temporary disk space and more than the example's 60-second timeout. Start with `1h` on production.

Exit codes: `0` = report generated, `2` = malformed stored rows were excluded and the report is incomplete, `124` = timeout. Investigate other nonzero results. For command syntax, run `bash /opt/bitrix24-sre/src/service/report-http.sh --help`.

## Availability collector (SLI-01)

Requires Linux, Bash, **GNU awk (`gawk`)**, `jq`, GNU coreutils, `grep`, `flock`, and `curl` with `%{stderr}` support (7.63 or later). Copy the **entire `src/service/` directory**, including `availability-common.sh`, the `.awk` helpers and `validate-availability-config.jq`, preserving LF line endings. Keep scripts, credentials and storage outside the website directory.

One manual invocation runs two separate probes:

- `public`: the selected unauthenticated HTTPS URL must return the configured HTTP status and either a literal body marker or an expected redirect-location prefix.
- `profile`: a read-only incoming-webhook call to `/rest/USER_ID/WEBHOOK_SECRET/profile.json` must return HTTP 200, a JSON object without an API error and the expected `result.ID`.

Both verify TLS certificates. Redirects, proxies and request retries are disabled. A failure of one probe does not suppress the other, unless its observation minute has already expired. Neither probe establishes full SSO login, CRM functionality or the external user's network path.

### Private configuration

Prepare an owner-readable file with no group/other access, normally `0600` or `0400`, using an approved secure editor. Do not put real secrets in README, Git, chat, command arguments or shell history. The example file path is `/etc/bitrix24-sre/availability.json`; the following content is a **template, not a ready production configuration**:

```json
{
    "scenario_revision": "v1",
    "max_start_delay_seconds": 30,
    "profile_auth_state": "Unknown",
    "webhook_logging_confirmed": false,
    "public": {
        "url": "https://portal.example.invalid/",
        "expected_status": 200,
        "match": "body_contains",
        "value": "REPLACE_WITH_APPROVED_RESPONSE_MARKER",
        "timeout_seconds": 5
    },
    "profile": {
        "url": "https://portal.example.invalid/rest/USER_ID/WEBHOOK_SECRET/profile.json",
        "expected_user_id": "USER_ID",
        "timeout_seconds": 5
    }
}
```

Replace the URL, marker, numeric user ID and webhook secret locally. Choose the lateness, timeout and authentication policies explicitly; the template's values are examples, not approved service objectives. Creating the dedicated monitoring user/webhook and configuring server logs are separate deployment actions.

- **Before any live profile call, verify webhook masking in all relevant request/error logs**, not just the dedicated performance log. Only then set `webhook_logging_confirmed` to `true`. The template deliberately uses `false`, which the collector rejects before sending requests; the script cannot verify or redact source-server logs.
- `scenario_revision` is a nonsecret scenario label. `SOURCE_ID` follows the application ID character rules and is bound to the full configuration's SHA-256. Any file-content change, even formatting, requires a new source ID. Change the revision for a changed scenario; do not delete state to reuse an old ID.
- `max_start_delay_seconds` is an integer from 0 to 59, measured from the planned minute start to **collector start**, not independently to the second probe's start. Each probe timeout is an integer from 1 to 25 seconds. The delay plus both timeouts must total no more than 60 seconds; processing overhead can still make a result late.
- `profile_auth_state` must explicitly be `Unknown` or `Unavailable`. HTTP 401/403 and recognized authentication API errors use this policy. A mismatched user ID is `Unknown`; other API failures or invalid responses are `Unavailable` for the selected probe.
- For an SSO redirect check, use `public.match = "location_prefix"`, the expected 3xx code and an HTTPS prefix including a slash after the host, such as `https://sso.example.invalid/login`. The redirect itself is checked, not followed. `body_contains` instead requires an expected 2xx code and a nonempty single-line literal marker; HTTP 200 alone is insufficient.
- Optional `ca_file` selects a readable approved CA bundle using an absolute path. Otherwise curl uses its normal trust configuration. Certificate verification is never disabled. Unknown configuration keys are rejected; there is no `insecure` option.

The configuration is capped at 16 KiB. Each response is capped at 64 KiB **including headers**. Oversized responses and local collector errors are `Unknown`; recognized transport failures, including timeouts and peer-certificate failures, are `Unavailable` from the probe's vantage point. The selected timeout is not the SLI-03 latency threshold.

### Manual minute collection

After the configuration and prerequisites have been approved, run one intended UTC-minute slot:

```bash
sudo timeout --kill-after=5s 65s nice -n 10 bash \
    /opt/bitrix24-sre/src/service/collect-availability.sh \
    portal-v1 \
    /etc/bitrix24-sre/availability.json \
    /var/lib/bitrix24-sre \
    "$(date -u '+%Y-%m-%dT%H:%M:00Z')"
```

The final argument is the planned minute start, not an arbitrary timestamp; a future minute is refused without requests. This command creates **no schedule**. Running later than the configured start allowance records `Unknown` without sending probes. A probe finishing at or after the minute's end is also `Unknown`. Keep these rules when later configuring a scheduler rather than silently shifting delayed runs into a different minute.

The summary shows source, probe, planned minute, state and short reason. The script passes URLs to curl through stdin, not process arguments, and disables shell xtrace. Normalized output contains no webhook URL, cookies, response body or user profile. Temporary request/configuration files are private and normally removed on exit; a forced kill can leave temporary files requiring separate review.

Results are published together under `data/availability/SOURCE_ID/batch-PLANNED_EPOCH/`:

- `public.tsv` and `profile.tsv`: planned start, actual probe start, finish, source ID, probe, state, reason, HTTP status, curl exit code and duration in seconds.
- `policy.tsv`: schema version, source ID, scenario revision, configuration digest, start allowance, authentication policy, planned minute, collector start and batch finish. It contains no configuration URL or secret.
- `state/availability/SOURCE_ID/`: source binding and lock.

A repeated committed minute returns `already_saved` and sends **no new requests**, even if the original result was a failure. Do not remove its data/state to retry and replace an outage with success. Unfinished `.pending.*` batches are not report input. No retention, compression, cleanup, run history or Heartbeat is configured.

Exit codes: `0` = both probes available **or** the minute was already saved (not a new health result); `2` = an `Unavailable`/`Unknown` result was saved; `75` = lock held. Other nonzero results require investigation. An external timeout normally returns `124` and may leave no committed minute.

## Availability report

```bash
sudo timeout --kill-after=5s 60s nice -n 10 bash \
    /opt/bitrix24-sre/src/service/report-availability.sh \
    /var/lib/bitrix24-sre \
    1h
```

Periods are `1h` (default), `24h`, `7d`, `30d`, or two exact UTC timestamps. Start is inclusive and end exclusive. The report reads saved probe results and policy metadata, not the private configuration, credentials or portal. Public/profile and different source IDs remain separate; no combined availability percentage is produced.

Each eligible result approximates its planned minute; intersecting minutes are clipped to the selected period. Missed, late, malformed or conflicting results are `Unknown`; results completed after the report end are not used. If `A`, `U` and `X` are available, unavailable and unknown seconds, and `T = A + U + X`, the report shows:

- Observed availability: `A / (A + U) × 100%`, or `N/A` with no observed time.
- Observation coverage: `(A + U) / T × 100%`.
- Whole-period availability bounds: `A / T × 100%` through `(A + X) / T × 100%`.
- A UTC timeline joining consecutive equal states/reasons, plus saved/missing slot and data-quality counts.

All selected seconds are included, including time before the first observation. A successful HTTP/availability report is not proof of continuous monitoring or a monthly SLO. Maintenance exclusions, monthly-window policy and the verdict under incomplete coverage remain undecided.

Compressed `public.tsv.gz` and `profile.tsv.gz` can be read when `gzip` is available; simultaneous plain/compressed copies are refused. Missing metadata/results or incompatible policies under one source stop the report. Preserve the collector's plain committed results: its same-minute idempotency check expects those files. Malformed results become `Unknown` with exit code `2`; `0` means generated, not full coverage. An external timeout normally returns `124`. Both availability entry points support `--help`.

## Application collectors

Requires Linux, Bash, **GNU awk (`gawk`)**, GNU coreutils and `flock`. Web status collection also needs `curl` with `%{stderr}` support (7.63 or later); database status collection needs a MySQL/Percona 8.0-compatible `mysql` client. `gzip` is needed to read compressed normalized data. These scripts do not require sysstat, gnuplot, perf or iotop.

Copy the **entire `src/application/` directory**, including `common.sh` and every `.awk` file, to `/opt/bitrix24-sre/src/application/`, preserving LF line endings. Keep `src/service/` alongside it if the application report should include existing HTTP data. All deployment paths below are examples; keep scripts, credentials and storage outside the public website directory.

Use a separate `SOURCE_ID` for each source, including its server role. IDs contain 1-64 lowercase letters, digits, underscores or hyphens and must start with a letter or digit. Log IDs are bound to their kind, absolute path and source timezone; status IDs are bound to their endpoint/client configuration path. Repeat runs with the same ID and storage. Do not delete state to retry a failed run or reuse an ID for an unrelated source.

### Application logs

One incremental collector supports six log kinds:

| Kind | Suggested source ID | Source |
|---|---|---|
| `nginx_error` | `portal-nginx-error` | Nginx error log |
| `apache_error` | `portal-apache-error` | Apache error log |
| `php_error` | `portal-php-error` | PHP error log; verify that the configured file is actually receiving messages |
| `bitrix_exception` | `portal-bitrix-exceptions` | Bitrix24 exception log, currently `/var/log/php/exceptions.log` |
| `mysql_error` | `db-main-error` | Main database server's `/var/log/mysql/error.log` |
| `mysql_slow` | `db-main-slow` | Main database server's `/var/lib/mysql-files/slow.log` |

Replace the placeholder log path and `SOURCE_TIMEZONE` before running:

```bash
sudo timeout --kill-after=5s 45s nice -n 10 bash \
    /opt/bitrix24-sre/src/application/collect-log.sh \
    nginx_error \
    portal-nginx-error \
    /absolute/path/to/nginx-error.log \
    /var/lib/bitrix24-sre \
    SOURCE_TIMEZONE \
    1048576
```

`SOURCE_TIMEZONE` must be `UTC` or an installed IANA timezone such as `Europe/Moscow`, matching timestamps without an explicit offset. Do not assume the example timezone matches the server. ISO timestamps with an offset are converted to UTC; a named timezone in PHP records must match the supplied zone unless it is UTC/GMT. Supported headers include standard Nginx, Apache and PHP timestamps, Bitrix24 date/exception headers, and MySQL ISO timestamps and slow-query headers. Custom formats may be rejected and need adaptation.

- The first run starts at the beginning of the current file. The example reads at most 1 MiB; the default is 8 MiB and the maximum is 64 MiB per run. These are input limits, not hard memory or I/O limits.
- The summary shows `read`, `events`, `rejected`, `ignored` and unread `remaining` bytes. `ignored` includes blank lines, stack/body lines and SQL text that is intentionally not retained. Unparsed or unattributed lines are counted without saving their contents or guessing timestamps.
- Incomplete lines and incomplete slow-query headers wait for a later run. If a complete record cannot fit in the configured input limit, collection stops without advancing its checkpoint.
- Renamed sources must remain readable in the same directory until consumed. Compressed source logs are not supported. Missing previous sources or detected ambiguous rotations stop collection. Truncation/rewrite records a possible gap; identical rewritten prefixes may be undetectable.
- Only UTC timestamps, source IDs, kinds, severity levels, categories, allowlisted error codes and slow-query measurements are saved. Original messages, hostnames, paths from records, SQL and stack traces are not copied. Error categories are heuristics, not root-cause diagnoses.

Run database log collectors on the **main database server**, not against the portal server's local MySQL. The existing main slow log has a confirmed threshold of 5 seconds; the collector does not change it or enable any logging.

### Nginx and Apache status

Only loopback HTTP URLs using `127.0.0.1` or `[::1]` are accepted. Redirects and proxies are not used. The URLs and ports below are examples, **not confirmed working endpoints**:

```bash
sudo timeout --kill-after=5s 20s nice -n 10 bash \
    /opt/bitrix24-sre/src/application/collect-web-status.sh \
    nginx portal-nginx \
    http://127.0.0.1/nginx-status \
    /var/lib/bitrix24-sre
```

```bash
sudo timeout --kill-after=5s 20s nice -n 10 bash \
    /opt/bitrix24-sre/src/application/collect-web-status.sh \
    apache portal-apache \
    'http://127.0.0.1:8080/server-status?auto' \
    /var/lib/bitrix24-sre
```

An optional `HOST_HEADER` after the storage argument selects the required virtual host. For Apache, an additional `MAX_WORKERS` argument records the **verified active** `MaxRequestWorkers`; use `-` for an omitted host header when supplying this limit. Do not copy an unverified limit from a configuration search. Without it, worker capacity remains unknown: `BusyWorkers + IdleWorkers` is not the configured limit.

The collector saves Nginx connections and cumulative counters, or Apache busy/idle workers, uptime and available request/traffic counters. Each request has an 8-second total timeout and a 64 KiB response limit. Read failures are saved separately from successful snapshots and do not prove portal downtime.

These scripts do not enable or secure status endpoints. Verify local access and external isolation separately; behind a local Nginx proxy, Apache `Require local` alone does not establish that isolation. This installation uses PHP as an Apache module, so PHP-FPM status, queue metrics and slow stacks are not collected.

### Main database counters

Use an approved dedicated monitoring account and a private MySQL defaults file with owner read access and no group/other access, normally `0600` or `0400`. Configure its `[client]` connection settings for the **actual main database server**, not accidentally for the portal's local database. Keep passwords out of command arguments, shell history and monitoring output. Account creation, grants and TLS settings are separate deployment decisions; the collector does not configure them.

With an existing protected defaults file:

```bash
sudo timeout --kill-after=5s 20s nice -n 10 bash \
    /opt/bitrix24-sre/src/application/collect-db-status.sh \
    db-main \
    /etc/bitrix24-sre/mysql-monitor.cnf \
    /var/lib/bitrix24-sre
```

One connection executes `SHOW GLOBAL STATUS` and `SHOW GLOBAL VARIABLES` for a fixed list: connections and their configured limit, running threads, query/connection/error counters, available InnoDB row-lock counters, traffic, slow-query count, uptime and server UUID. Business tables are not read; process lists, EXPLAIN and General Query Log are not used. Optional counters absent from the response remain unavailable rather than becoming zero.

The client has a 4-second connect timeout, a 12-second outer command timeout and a 64 KiB response limit. Saved failures contain a short reason and result code, not raw client error messages or credentials.

### Saved application data and exit codes

Under the selected storage directory:

- `data/application/logs/SOURCE_ID/batch-*/`: `events.tsv`, `stats.tsv`, `checkpoint.tsv` and optional `rejected.tsv` with offsets/reasons only. Events contain time, source ID, kind, level, category, query duration/lock time, rows examined/sent and code; unavailable fields are `-`.
- `data/application/status/SOURCE_ID/batch-*/`: `snapshot.tsv` with time, source ID, kind, outcome, reason, result code and elapsed seconds; `metrics.tsv` contains metric/value pairs. Failed snapshots have no metrics.
- `state/application/logs/SOURCE_ID/`: source binding, lock, checkpoint and possible `gaps.tsv`.
- `state/application/status/SOURCE_ID/`: source binding and lock.

Batches are published atomically; unfinished `.pending.*` directories are not report input. Preserve batch metadata and working state. No automatic scheduling, compression, cleanup, retention limits or collector run history is implemented. Check storage space, growth and backlog before repeated production runs. Each server keeps its own local history; there is no automatic cross-server transfer or combined report.

Collector exit codes: `0` = collection completed; `2` = unparsed log lines were counted, or a status read failure was saved; `75` = lock held. An external timeout normally returns `124` and may leave no new snapshot. Investigate other nonzero results. A successful manual run does not establish continuous observation.

## Application report

```bash
sudo timeout --kill-after=5s 60s nice -n 10 bash \
    /opt/bitrix24-sre/src/application/report-application.sh \
    /var/lib/bitrix24-sre \
    1h
```

Periods are `1h` (default), `24h`, `7d`, `30d`, or two exact UTC timestamps, as in the HTTP report. Start is inclusive and end exclusive. The report reads saved application batches only; if `data/http/` exists, it also invokes the sibling HTTP report for the same period. It does not query endpoints, connect to MySQL, reread source logs or modify storage.

The report shows event categories, levels and known codes; selected slow-query counts, mean/max duration and row/lock totals; successful/failed snapshots and their latest timestamps; gauge last/min/max values; counter deltas and weighted rates; and a UTC timeline. Timeline buckets are 1 minute for periods up to an hour, 1 hour up to a day, and 1 day for longer periods.

Interpretation limits:

- Coverage remains `Unknown`. Log freshness cannot be inferred from the last error event, and absent data is not success. Rejection, ignored-line, gap and malformed-data counts describe all retained application history, not only the selected period.
- Rates require consecutive successful snapshots at most 90 seconds apart. Read failures, detected resets and nonpositive/long intervals break rate calculation. Nginx has no uptime marker, so some counter resets cannot be detected.
- Nginx Waiting is idle keep-alive, not a request queue. Apache worker utilization is calculated only when a verified limit was supplied.
- Slow log is a selected subset: its durations are not SQL-wide latency or percentiles. MySQL Questions and Queries are separate counters and include monitoring activity.

Normalized `events.tsv.gz` and `metrics.tsv.gz` are supported; simultaneous plain/compressed copies cause refusal rather than double counting. Missing metadata and inconsistent counts stop the report. Malformed saved records are excluded and reported with exit code `2`; `0` means the report was generated, not that coverage is complete. An external timeout normally returns `124`.

Temporary files use `TMPDIR` (default `/tmp` on Linux); sorting uses a 32 MiB buffer, not a hard total memory or temporary-space limit. Application batches are scanned across retained history, and including HTTP data can make long reports expensive. Start with `1h` and inspect production cost before increasing the period. All four application entry points support `--help`.

## Infrastructure collectors

Requires Linux, Bash, **GNU awk (`gawk`)**, `jq`, GNU coreutils and `flock`. Filesystem collection also uses `findmnt` with JSON output; inventory uses `getconf`, `uname`, `/proc/meminfo` and `lsblk` with JSON output. `systemd-detect-virt` is optional. Event collection requires `journalctl` and permission to read the system journal. A readable `/etc/machine-id` binds each collector to its server.

Copy the **entire `src/infrastructure/` directory**, including `common.sh`, all `.awk` files and both `.jq` files, to `/opt/bitrix24-sre/src/infrastructure/`, preserving LF line endings. These tools do not depend on the application/service script directories. Use the same host-level `SOURCE_ID` across infrastructure commands on a server, for example `portal`; use `db-main` on the separate main database server. IDs follow the same character rules as application IDs. Each server writes its own local storage; no cross-server transfer or aggregation is configured.

The paths below are deployment examples, not confirmation of installed packages, working sources or production readiness. Scripts and storage must remain outside the website directory. They do not install packages, change services, enable timers or configure retention.

### Host inventory

Run occasionally, initially and after relevant resource changes, not every collection interval:

```bash
sudo timeout --kill-after=5s 30s nice -n 10 bash \
    /opt/bitrix24-sre/src/infrastructure/collect-host.sh \
    portal \
    /var/lib/bitrix24-sre
```

The snapshot includes online logical CPUs, total RAM/swap in KiB, kernel release, architecture, detected virtualization and block-device sizes/types/rotational flags. It does not collect serial numbers, hostnames or process lists. Virtualization detection may be `unknown`; reported CPUs and RAM do **not** establish hypervisor or container quotas.

### Filesystem space and inodes

Explicitly select exact local mountpoints; this example checks only `/`:

```bash
sudo timeout --kill-after=5s 30s nice -n 10 bash \
    /opt/bitrix24-sre/src/infrastructure/collect-filesystems.sh \
    portal \
    /var/lib/bitrix24-sre \
    /
```

Append other mountpoints only when they are actual separate mounts. A directory such as `/var/lib/mysql` is not accepted merely because it contains important data. The collector accepts 1-64 unique absolute mountpoints, checks mount metadata before/after `df`, and rejects a changed or ambiguous mount rather than saving its measurements.

Allowed filesystem types are ext2/3/4, xfs, btrfs, f2fs, zfs, vfat, exfat and ntfs3. Network, autofs and virtual filesystems are rejected before `df`. Metadata reads use 5-second command timeouts; each `df` uses an 8-second timeout. The example's outer deadline is for a small selection, not a guaranteed budget for 64 mounts.

Saved measurements include total/used/available bytes and total/used/free inodes. Available-space and free-inode percentages use the corresponding total as the denominator. Negative available space is preserved. Unsupported inode counts remain unavailable; zero total inodes do not become a fabricated 100% free value. Mountpoints and device names are URI-encoded in saved records and output, for example `/` becomes `%2F`.

### OS events

Choose an initial UTC history boundary and **repeat the same value on later runs**:

```bash
sudo timeout --kill-after=5s 30s nice -n 10 bash \
    /opt/bitrix24-sre/src/infrastructure/collect-events.sh \
    portal \
    /var/lib/bitrix24-sre \
    2026-12-18T00:00:00Z \
    100
```

Replace the example date with the intended initial boundary. It is bound to the source ID; do not recalculate it as "now minus one hour" on every run. Subsequent runs continue from the saved journal cursor rather than restarting at the boundary.

- Reads kernel messages **or PID 1** from the system journal, not every application log. Recognized categories include OOM, device/filesystem errors, kernel faults, boot messages and shutdown messages.
- `MAX_ENTRIES` is optional: default 1000, maximum 10000. Each read has a 15-second command timeout and an 8 MiB input cap. Lower the entry limit if the response exceeds that cap; no data or position is committed for a failed read.
- The summary shows entries read, events, ignored entries, rejected payloads and `batch_limit_reached`. Hitting the limit means another run may be needed, not proof that exactly one batch remains.
- Normalized data contains timestamps, source ID, boot ID, category, priority and cursor. Original messages and process details are not retained in normalized records. Unrelated messages are counted as ignored; unsupported message payloads are counted separately.
- The saved cursor must still be available. If it cannot be found, the collector records a possible gap and stops without advancing. It does not silently jump to a newer entry or rewind history. Preserve state and investigate; do not delete checkpoints to force continuation.
- `boot_observed` is the first observed entry of a boot, **not its actual start time**. Counts represent messages/evidence, not unique incidents; several OOM messages can describe the same incident.

An empty successful read does not create a new event batch or establish a persistent collector heartbeat. Journal permissions, retention and collection backlog still need production validation.

### Native sysstat history

Resource collection remains the responsibility of the approved native `sadc`/`sa1` mechanism. Check existing collection before changing anything; do not create a second collector. The target interval is 10 seconds, but enabling it and choosing retention are separate deployment steps.

Once the actual native history directory exists, register it for reporting. `/var/log/sa` is an example:

```bash
sudo bash /opt/bitrix24-sre/src/infrastructure/register-sysstat.sh \
    portal \
    /var/log/sa \
    /var/lib/bitrix24-sre
```

Registration saves a reference to that directory. It does **not** install sysstat, start `sadc`/`sa1`, change timers, collect new resource measurements or duplicate history in TSV. A registered empty directory can therefore still produce `N/A` resource groups. The report reads regular uncompressed `saDD` or `saYYYYMMDD` files directly; recognized `.gz`, `.xz` and `.bz2` archives are skipped and counted. Moving the monitoring storage alone does not move the referenced native history.

The report needs a compatible `sadf` with the supported sysstat 12.x JSON schema. Binary/version incompatibility, malformed exports or files from different hostnames under one source cause refusal rather than a combined misleading result. Native sysstat files retain their own host/device metadata and require appropriate access restrictions.

### Saved infrastructure data and exit codes

Under the selected storage directory:

- `data/infrastructure/host/SOURCE_ID/batch-*/`: host inventory in `records.tsv` with `snapshot.tsv` metadata.
- `data/infrastructure/filesystems/SOURCE_ID/batch-*/`: filesystem measurements/descriptions or read failures in `records.tsv`, plus `snapshot.tsv`.
- `data/infrastructure/events/SOURCE_ID/batch-*/`: categorized events in `records.tsv`, with `snapshot.tsv`, `stats.tsv` and a committed `checkpoint.tsv`.
- `data/infrastructure/sysstat/SOURCE_ID/source.tsv`: the native history reference; native files stay in their registered directory.
- `state/infrastructure/KIND/SOURCE_ID/`: source binding and lock; events also keep the working checkpoint and possible `gaps.tsv`.

Snapshot metadata contains UTC time, source ID, kind, outcome, reason, result code, elapsed seconds and record count. Normalized records distinguish measurements (`M`), encoded descriptions (`I`), events (`E`) and read failures (`F`). Batches are published atomically; `.pending.*` directories are ignored by reports. Preserve metadata and state, including batches containing only ignored journal entries: they still establish cursor progress.

Collector exit codes: `0` = completed; `2` = partial inventory/filesystem read or unsupported journal payloads were saved; `75` = lock held. Registration returns `0` when the history reference is saved or already matches. Other nonzero results require investigation. An external timeout normally returns `124` and may leave no new batch. No schedule, automatic compression/cleanup, retention limit or run-history/Heartbeat mechanism is configured.

## Infrastructure report

```bash
sudo timeout --kill-after=5s 60s nice -n 10 bash \
    /opt/bitrix24-sre/src/infrastructure/report-infrastructure.sh \
    /var/lib/bitrix24-sre \
    1h
```

Periods are `1h` (default), `24h`, `7d`, `30d`, or two exact UTC timestamps, with inclusive start and exclusive end. The report reads saved infrastructure batches and registered native sysstat history only. It does not run `df`, `journalctl`, `sadc` or live resource probes, and does not modify source files or stored data.

It shows CPU percentages including per-core data, runnable/blocked tasks and load, memory/swap, disk IOPS/throughput/latency/queue/utilization, interface traffic/errors/drops, filesystem space/inodes, OS events, snapshot/read failures and input quality. Missing groups remain `N/A`. Inventory shows the latest saved value before the report end and can predate the start; its timestamp is displayed explicitly. Units are indicated by metric names: bytes, KiB, milliseconds, pages/s, packets/s and percentages where applicable.

Calculation and interpretation limits:

- Coverage stays `Unknown`. Snapshot gauges show last/min/max, not continuous coverage. Native CPU/rate means are weighted by interval duration; disk await/request-size means are weighted by estimated IO count (`IOPS × interval`), remaining `N/A` when no positive weight is available.
- Only complete native rate intervals within the period are aggregated. Intervals crossing the start are excluded and counted. Overlapping intervals are excluded with a warning; exact duplicate measurements are skipped, while conflicting values at the same timestamp stop the report.
- Native rates are already calculated by sysstat, not differentiated a second time across reboot boundaries. Sysstat restart markers and journal boot observations remain separate evidence, not a summed incident count.
- Timeline buckets are 1 minute for periods up to an hour, 1 hour up to a day, and 1 day for longer periods. They show min/max for selected metrics and event counts, without interpolating missing observations. Rows with intervals longer than 30 seconds are counted so coarse input is visible.
- Journal read/ignored/rejected/gap counts cover retained history; native file/skip counts cover files examined, not only the selected period. A last event does not establish collector freshness or prove availability during a server/disk failure.
- I/O wait is not disk utilization, Load Average is not CPU percent, disk utilization is not a universal saturation threshold, and memory cache alone does not establish pressure.

Normalized `records.tsv.gz` is supported when `gzip` is available; simultaneous plain/compressed copies cause refusal. Missing metadata, inconsistent counts, ambiguous input or failed native exports stop the report. Exit `0` means generated, not complete coverage; `2` means malformed or overlapping rows were excluded. An external timeout normally returns `124`.

Native exports have a 60-second per-file command timeout and a 64 MiB JSON limit per file; choose a shorter period if necessary. These are not global report limits. Temporary files use `TMPDIR` (default `/tmp` on Linux); sorting uses a 32 MiB buffer, not a total memory or temporary-space limit. Start with `1h` and assess cost before longer reports; the example's outer 60-second deadline may need adjustment. All five infrastructure entry points support `--help`.

## Validation status

Service changes passed **77/77 checks** in CentOS Stream 9 under WSL: 45 availability/SLI-03 scenarios and all 32 previous HTTP-report scenarios. Checks included real local HTTPS with certificate verification, explicit authentication policy, minute boundaries/coverage, secret exclusion from output/process arguments, idempotency and read-only reporting. No production portal was queried. Actual URLs, success markers, webhook/user, logging protection, timing policy, SLI-03 threshold and production cost still require local approval/validation; no production configuration or schedule was changed.

Application scripts passed **68/68 functional checks** on synthetic data in CentOS Stream 9 under WSL, including real loopback HTTP requests, calculations, rotation, crash recovery, duplicate prevention, corrupted data and secret exclusion. The WSL environment has no MySQL client: its invocation and returned counters were checked with a test double, not a live Percona connection. Real database access, production log formats, status endpoints and production resource cost still require manual validation. No production configuration or scheduling was changed by these checks.

Infrastructure scripts passed **65/65 functional checks** in CentOS Stream 9 under WSL, including real `df`, `lsblk`, host inventory and system-journal reads, plus synthetic checks for cursor recovery/loss, filesystem failures, calculations, duplicate/conflicting input, malformed data and read-only reporting. Sysstat is not installed in that WSL environment: its JSON schema and calculations were checked with reference fixtures and a `sadf` test double, **not real binary history**. Real `sadf` compatibility, native collection/retention settings, permissions and production cost still require validation. No packages, production settings or schedules were changed by these checks.
