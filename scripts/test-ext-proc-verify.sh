#!/usr/bin/env bash
set -euo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
scenario=scenarios/06-extensions/http-ext-proc-conflict-resolution
verify="$repo_root/$scenario/verify.sh"
work_dir=$(mktemp -d "${TEST_TMPDIR:-${TMPDIR:-/tmp}}/ext-proc-verify.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT

mkdir -p "$work_dir/bin" "$work_dir/repo/lib" "$work_dir/repo/$scenario"
cp "$repo_root/$scenario/expected-order.awk" "$work_dir/repo/$scenario/expected-order.awk"
export REAL_MKTEMP
REAL_MKTEMP=$(command -v mktemp)
export PATH="$work_dir/bin:$PATH"

export VERIFY_HELPERS="$repo_root/lib/verify-helpers.sh"
cat >"$work_dir/repo/lib/verify-helpers.sh" <<'EOF'
# shellcheck source=lib/verify-helpers.sh
source "$VERIFY_HELPERS"
skip_on_versions() { :; }
require_crd() { :; }
gateway_ports() { PORT_80=8080; }
wait_parallel() { :; }
wait_gateway() { :; }
wait_route() { :; }
assert_listener_status() { :; }
wait_http_status() { printf '%s\n' "$*" >>"$MOCK_DIR/http-status-calls"; }

# Keep the real retry contract, but bound attempts and avoid sleeping.
retry_until() {
  shift
  local target="$1" attempt
  for attempt in 1 2 3; do
    if [ "$attempt" -lt 3 ]; then
      if "$@" 2>/dev/null; then
        printf '%s %s success\n' "$target" "$attempt" >>"$MOCK_DIR/retries"
        return 0
      fi
    elif "$@"; then
      printf '%s %s success\n' "$target" "$attempt" >>"$MOCK_DIR/retries"
      return 0
    fi
    printf '%s %s failure\n' "$target" "$attempt" >>"$MOCK_DIR/retries"
  done
  return 1
}
EOF

cat >"$work_dir/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_DIR/kubectl-calls"
case "$*" in
  'wait gateway/ext-proc-conflict-resolution-gateway -n gateway-system --for=jsonpath={.status.conditions[?(@.type=="Programmed")].status}=True --timeout='*)
    ;;
  'get httproute/invalid-route -n backend-a -o jsonpath={.status.parents[0].conditions[?(@.type=="ResolvedRefs")].reason}')
    echo BackendNotFound
    ;;
  'get httproute/partial-conflict -n backend-a -o json')
    jq -n '{metadata: {generation: 1}, status: {parents: [{
      controllerName: "io.cilium/gateway-controller", parentRef: {name: "ext-proc-conflict-resolution-gateway", namespace: "gateway-system", sectionName: "http"},
      conditions: ["Accepted", "ResolvedRefs", "PartiallyInvalid"] | map({type: ., status: "True", observedGeneration: 1,
        reason: (if . == "PartiallyInvalid" then "OrderingConflict" else . end)})}]}}'
    ;;
  'get cec/cilium-gateway-ext-proc-conflict-resolution-gateway -n gateway-system -o json')
    printf 'read\n' >>"$MOCK_DIR/cec-reads"
    read_number=$(wc -l <"$MOCK_DIR/cec-reads")
    cat "$MOCK_DIR/snapshot-$((read_number + 0)).json"
    ;;
  'get httproute/'*' -n '*' -o jsonpath={.metadata.creationTimestamp}')
    case "$2 $4" in
      'httproute/00-oldest-route backend-a') echo 2026-01-01T00:00:00Z ;;
      'httproute/b-tie-route backend-b')     echo 2026-01-02T00:00:00Z ;;
      'httproute/a-tie-route backend-b')     echo 2026-01-03T00:00:00Z ;;
      'httproute/a-tie-route backend-a')     echo 2026-01-04T00:00:00Z ;;
      'httproute/newest-route backend-b')    echo 2026-01-05T00:00:00Z ;;
      'httproute/auth-route backend-a')      echo 2026-01-06T00:00:00Z ;;
      *) echo "Unexpected timestamp request: $*" >&2; exit 99 ;;
    esac
    ;;
  *) echo "Unexpected kubectl call: $*" >&2; exit 99 ;;
esac
EOF

cat >"$work_dir/bin/mktemp" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "$#" -eq 1 ] && [ "$1" = -d ]; then
  exec "$REAL_MKTEMP" -d "$MOCK_DIR/tmp/verify.XXXXXX"
fi
echo "Unexpected mktemp call: $*" >&2
exit 99
EOF

cat >"$work_dir/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_DIR/curl-calls"
case "$*" in
  '-fsS --max-time 5 -H Host: ext-proc-overlap.example.test http://localhost:8080/anything/overlap')
    echo '{"headers":{"X-Routed-To":["backend-b"]}}' ;;
  '-fsS --max-time 5 -H Host: ext-proc-overlap.example.test http://localhost:8080/anything/sibling')
    echo '{"headers":{"X-Routed-To":["backend-a"]}}' ;;
  '-fsS -H Host: ext-proc-auth.example.test -H X-Authz-Token: allow http://localhost:8080/headers')
    printf 'x-waf-result: allow\nx-ext-authz-result: allow\n'
    ;;
  *) echo "Unexpected curl call: $*" >&2; exit 99 ;;
esac
EOF
chmod +x "$work_dir/bin/kubectl" "$work_dir/bin/curl" "$work_dir/bin/mktemp"

# The tie-named routes have distinct timestamps in reverse namespace/name order.
# shared-b is initially blocked by b-tie-first, despite its earlier occurrence.
cat >"$work_dir/correct.filters" <<'EOF'
envoy.filters.http.ext_proc/backend-a/oldest-first
envoy.filters.http.ext_proc/backend-a/shared-a
envoy.filters.http.ext_proc/backend-a/oldest-last
envoy.filters.http.ext_proc/backend-b/b-tie-first
envoy.filters.http.ext_proc/backend-b/shared-b
envoy.filters.http.ext_proc/backend-b/b-name-tie-last
envoy.filters.http.ext_proc/backend-b/b-tie-last
envoy.filters.http.ext_proc/backend-a/a-tie-last
envoy.filters.http.ext_proc/backend-b/newest-first
envoy.filters.http.ext_proc/backend-b/newest-last
envoy.filters.http.ext_proc/backend-a/auth-extproc
envoy.filters.http.ext_authz/auth/external-authz
envoy.filters.http.router
EOF
awk 'NR == 1 { first = $0; next } NR == 2 { print; print first; next } { print }' \
  "$work_dir/correct.filters" >"$work_dir/wrong-order.filters"
awk 'NR == 1 { print "envoy.filters.http.ext_authz/auth/external-authz" }
     !/^envoy.filters.http.ext_authz\//' \
  "$work_dir/correct.filters" >"$work_dir/wrong-auth.filters"
grep -v '^envoy.filters.http.ext_authz/' "$work_dir/correct.filters" >"$work_dir/missing-auth.filters"

for chain in correct wrong-order wrong-auth missing-auth; do
  jq -Rn '[inputs | {name: .}] | {spec: {resources: [{httpFilters: .}]}}' \
    <"$work_dir/$chain.filters" >"$work_dir/$chain.json"
done

# Each chain has a router, but ext_proc and ext_authz never run together.
jq '.spec.resources[0].httpFilters as $filters
    | .spec.resources = [
        {httpFilters: ($filters[:-2] + $filters[-1:])},
        {httpFilters: $filters[-2:]}
      ]' "$work_dir/correct.json" >"$work_dir/split-chains.json"
jq '.spec.resources[0].httpFilters = []' "$work_dir/correct.json" >"$work_dir/empty-chain.json"

fail_case() {
  echo "FAIL: $1: $2" >&2
  if [ -f "$MOCK_DIR/output" ]; then cat "$MOCK_DIR/output" >&2; fi
  if [ -f "$MOCK_DIR/retries" ]; then cat "$MOCK_DIR/retries" >&2; fi
  exit 1
}

check() {
  local name="$1" expected="$2" expected_reads="$3" diagnostic="$4"
  local first="$5" second="$6" third="$7" actual=0 reads attempt
  export MOCK_DIR="$work_dir/$name"
  mkdir -p "$MOCK_DIR/tmp"
  cp "$work_dir/$first.json" "$MOCK_DIR/snapshot-1.json"
  cp "$work_dir/$second.json" "$MOCK_DIR/snapshot-2.json"
  cp "$work_dir/$third.json" "$MOCK_DIR/snapshot-3.json"
  : >"$MOCK_DIR/kubectl-calls"
  : >"$MOCK_DIR/cec-reads"
  : >"$MOCK_DIR/curl-calls"
  : >"$MOCK_DIR/http-status-calls"
  : >"$MOCK_DIR/retries"

  TMPDIR="$MOCK_DIR/tmp" bash "$verify" "$work_dir/repo/$scenario" >"$MOCK_DIR/output" 2>&1 || actual=$?
  if { [ "$expected" = success ] && [ "$actual" -ne 0 ]; } ||
    { [ "$expected" = failure ] && [ "$actual" -eq 0 ]; }; then
    fail_case "$name" "returned $actual, expected $expected"
  fi
  reads=$(wc -l <"$MOCK_DIR/cec-reads")
  [ "$reads" -eq "$expected_reads" ] || fail_case "$name" "read $reads CEC snapshots, expected $expected_reads"
  [ "$(grep -c 'jsonpath={.metadata.creationTimestamp}' "$MOCK_DIR/kubectl-calls")" -eq 6 ] ||
    fail_case "$name" 'did not request all six route timestamps'

  if [ "$expected" = success ]; then
    grep -Fx 'PASS: CEC ext_proc order follows observed route precedence and compatible constraints' "$MOCK_DIR/output" >/dev/null ||
      fail_case "$name" 'missing CEC order success'
    grep -Fx 'PASS: all ext_proc filters precede ext_authz in the generated HTTP filter chain' "$MOCK_DIR/output" >/dev/null ||
      fail_case "$name" 'missing auth placement success'
    grep -Fx 'PASS: authenticated route runs ext_proc and ExternalAuth' "$MOCK_DIR/output" >/dev/null ||
      fail_case "$name" 'authenticated request did not complete'
    grep -Fx 'PASS: invalid ext_proc reference fails closed with HTTP 500' "$MOCK_DIR/output" >/dev/null ||
      fail_case "$name" 'invalid-route check did not complete'
    grep -Fx 'PASS: partial OrderingConflict falls through to backend-b; valid sibling still reaches backend-a' "$MOCK_DIR/output" >/dev/null ||
      fail_case "$name" 'partial conflict check did not complete'
    grep -Fx 'http://localhost:8080/headers 500 30 -H Host: ext-proc-invalid.example.test' "$MOCK_DIR/http-status-calls" >/dev/null ||
      fail_case "$name" 'missing invalid-route HTTP status check'
    for ((attempt = 1; attempt < expected_reads; attempt++)); do
      printf 'assert_cec_filters %s failure\n' "$attempt" >>"$MOCK_DIR/expected-retries"
    done
    printf 'assert_cec_filters %s success\ncurl 1 success\nassert_partial_conflict 1 success\nassert_overlap_backend 1 success\nassert_overlap_backend 1 success\n' "$expected_reads" >>"$MOCK_DIR/expected-retries"
  else
    grep -F "$diagnostic" "$MOCK_DIR/output" >/dev/null || fail_case "$name" "missing diagnostic: $diagnostic"
    [ ! -s "$MOCK_DIR/curl-calls" ] && [ ! -s "$MOCK_DIR/http-status-calls" ] ||
      fail_case "$name" 'continued to HTTP requests after CEC failure'
    for attempt in 1 2 3; do
      printf 'assert_cec_filters %s failure\n' "$attempt" >>"$MOCK_DIR/expected-retries"
    done
  fi
  diff -u "$MOCK_DIR/expected-retries" "$MOCK_DIR/retries" || fail_case "$name" 'unexpected retry outcomes'
  printf 'PASS: %s\n' "$name"
}

check distinct-observed-timestamps success 1 '' correct correct correct
check stale-order-converges success 2 '' wrong-order correct correct
check stale-auth-converges success 2 '' wrong-auth correct correct
check split-chains-converge success 2 '' split-chains correct correct
check order-and-auth-must-share-a-snapshot success 3 '' wrong-auth wrong-order correct
check persistent-wrong-order failure 3 'generated ext_proc order does not match' wrong-order wrong-order wrong-order
check persistent-wrong-auth failure 3 'ext_proc filters are not all before ext_authz' wrong-auth wrong-auth wrong-auth
check persistent-missing-auth failure 3 'first ext_authz line missing' missing-auth missing-auth missing-auth
check persistent-split-chains failure 3 'expected one nonempty HTTP filter chain, found 2' split-chains split-chains split-chains
check persistent-empty-chain failure 3 'expected one nonempty HTTP filter chain, found 0' empty-chain empty-chain empty-chain
