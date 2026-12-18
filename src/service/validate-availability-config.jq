def https_url:
    type == "string" and length <= 4096
    and test("^https://[A-Za-z0-9][A-Za-z0-9.-]*(:[1-9][0-9]{0,4})?(/[A-Za-z0-9._~!$&'()*+,;=:@%/?-]*)?$");

def timeout:
    type == "number" and floor == . and . >= 1 and . <= 25;

type == "object"
and ((keys - ["scenario_revision", "max_start_delay_seconds", "profile_auth_state", "webhook_logging_confirmed", "public", "profile", "ca_file"]) | length == 0)
and (.scenario_revision | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"))
and (.max_start_delay_seconds | type == "number" and floor == . and . >= 0 and . <= 59)
and (.profile_auth_state == "Unknown" or .profile_auth_state == "Unavailable")
and .webhook_logging_confirmed == true
and (.public | type == "object" and ((keys - ["url", "expected_status", "match", "value", "timeout_seconds"]) | length == 0))
and (.public.url | https_url)
and (.public.expected_status | type == "number" and floor == . and . >= 200 and . <= 399)
and (.public.match == "body_contains" or .public.match == "location_prefix")
and (.public.value | type == "string" and length > 0 and length <= 256 and (test("[\r\n\u0000]") | not))
and (if .public.match == "location_prefix" then (.public.expected_status >= 300 and (.public.value | https_url and test("^https://[^/]+/"))) else (.public.expected_status < 300) end)
and (.public.timeout_seconds | timeout)
and (.profile | type == "object" and ((keys - ["url", "expected_user_id", "timeout_seconds"]) | length == 0))
and (.profile.url | https_url and test("/rest/[0-9]+/[A-Za-z0-9_-]+/profile(\\.json)?/?$"))
and (.profile.expected_user_id | type == "string" and test("^[1-9][0-9]{0,17}$"))
and (.profile.timeout_seconds | timeout)
and (.max_start_delay_seconds + .public.timeout_seconds + .profile.timeout_seconds <= 60)
and (if has("ca_file") then (.ca_file | type == "string" and test("^/[A-Za-z0-9_ ./+:=-]+$")) else true end)
