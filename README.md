# bitrix24-sre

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

The start is inclusive; the end is exclusive. Choose an interval containing collected data. The report prints request counts, RPS, HTTP status distribution, HTTP success rate, and nearest-rank p50/p95/p99 in seconds separately for successful and unsuccessful requests. Empty results are shown as `N/A` where appropriate.

The report reads committed batches only, including normalized `.tsv.gz` files when `gzip` is available. It does not read the original Nginx log, contact the portal or database, or modify collected data. Keep batch metadata alongside request files.

**Coverage is not guaranteed:** RPS divides saved requests by the entire selected period. Collector rejection and gap counts describe all available history, not just that period. Missing or uncollected requests are not represented.

Temporary files use `TMPDIR` (default `/tmp`). The sort buffer is 32 MiB, not a total memory limit; long periods may need substantial temporary disk space and more than the example's 60-second timeout. Start with `1h` on production.

Exit codes: `0` = report generated, `2` = malformed stored rows were excluded and the report is incomplete, `124` = timeout. Investigate other nonzero results. For command syntax, run `bash /opt/bitrix24-sre/src/service/report-http.sh --help`.
