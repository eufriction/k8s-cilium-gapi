#!/usr/bin/env bash
set -euo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib/envoy-metrics.sh
source "$repo_root/lib/envoy-metrics.sh"
work_dir=$(mktemp -d "${TEST_TMPDIR:-${TMPDIR:-/tmp}}/envoy-metrics.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT
cd "$work_dir"

# Advance a deterministic clock without sleeping. The scrape runs in a subshell.
unset SECONDS ENVOY_METRICS_SETTLE_SLEEP
SECONDS=0
sleep() {
  printf 'sleep %s\n' "$1" >>calls
  SECONDS=$((SECONDS + $1))
}
kubectl() {
  printf 'scrape %s\n' "$SECONDS" >>calls
  cat "scrape-$SECONDS"
}

metric=envoy_http_ext_proc_test_streams_started
sample() { printf '%s{envoy_http_conn_manager_prefix="%s"} %s\n' "$metric" "$1" "$2"; }

sample secure 0 >scrape-0
baseline=$(wait_for_ext_proc_metric_sum "$metric" secure 1)
[ "$baseline" = 0 ]
: >calls
sample secure 0 >scrape-30
sample insecure 99 >>scrape-30
sample secure 1 >scrape-31
sample secure 2 >>scrape-31
assert_ext_proc_metric_increased "$metric" secure "$baseline" 2 'test traffic' >output 2>&1
grep -F 'after test traffic (0 -> 3)' output >/dev/null
diff -u - calls <<'EOF'
sleep 30
scrape 30
sleep 1
scrape 31
EOF

# Equality, a reset counter, and a missing sample must all time out.
ENVOY_METRICS_SETTLE_SLEEP=0
for value in 3 2 missing; do
  SECONDS=0
  if [ "$value" = missing ]; then
    printf 'unrelated output\nprobe Pending\n' >scrape-0
  else
    sample insecure "$value" >scrape-0
  fi
  status=0
  assert_ext_proc_metric_increased "$metric" '' 3 1 'WAF traffic' >output 2>&1 || status=$?
  [ "$status" -eq 1 ]
  grep -F "after WAF traffic (3 -> $value)" output >/dev/null
done
grep -Fx 'probe Pending' output >/dev/null
if grep -F 'unrelated output' output; then exit 1; fi

SECONDS=0
printf 'unexpected probe error\n' >scrape-0
status=0
wait_for_ext_proc_metric_sum "$metric" '' 1 >output 2>&1 || status=$?
[ "$status" -eq 1 ]
grep -F 'is missing after 1s' output >/dev/null
grep -Fx 'unexpected probe error' output >/dev/null
echo 'PASS: metric baseline, listener sums, strict growth, timing, and timeout diagnostics'
