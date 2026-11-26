#!/usr/bin/env bash
set -euo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
scenario=scenarios/06-extensions/gamma-ext-proc-unsupported
work_dir=$(mktemp -d "${TEST_TMPDIR:-${TMPDIR:-/tmp}}/gamma-ext-proc-unsupported.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT
mkdir -p "$work_dir/repo/lib" "$work_dir/repo/$scenario"

cat >"$work_dir/repo/lib/verify-helpers.sh" <<'EOF'
skip_on_versions() { :; }
require_crd() { :; }
wait_parallel() { :; }
wait_gateway() { :; }
assert_listener_status() { :; }
gateway_ports() { PORT_80=8080; }
retry_until() { shift; "$@"; }

kubectl() {
  case "$*" in
    'get httproute/mixed-ext-proc-route -n ext-proc-gamma -o json') cat "$MOCK_ROUTE" ;;
    'exec -n ext-proc-gamma pod/netshoot-client -- curl --noproxy * --max-time 5 -H Host: mixed-ext-proc.example.test -sS -o /dev/null -w %{http_code} http://mesh-source/headers')
      case "$MOCK_CASE" in
        mesh-bypasses-rejection) printf '200' ;;
        mesh-unreachable) printf '000'; return 7 ;;
        *) printf '500' ;;
      esac
      ;;
    'exec -n ext-proc-gamma pod/netshoot-client -- curl --noproxy * --max-time 5 -H Host: mixed-ext-proc.example.test -fsS http://mesh-source/get')
      case "$MOCK_CASE" in
        sibling-fails) return 22 ;;
        sibling-runs-processor) echo '{"url":"http://mixed-ext-proc.example.test/get","headers":{"X-Waf-Result":["pass"]}}' ;;
        *) echo '{"url":"http://mixed-ext-proc.example.test/get","headers":{}}' ;;
      esac
      ;;
    *) echo "Unexpected kubectl call: $*" >&2; return 99 ;;
  esac
}

curl() {
  if [ "$*" != '-fsS --noproxy * --max-time 5 -H Host: mixed-ext-proc.example.test http://localhost:8080/headers' ]; then
    echo "Unexpected Gateway curl call: $*" >&2
    return 99
  fi
  if [ "$MOCK_CASE" = gateway-missing-marker ]; then
    echo '{"headers":{}}'
  else
    echo '{"headers":{"X-Waf-Result":["pass"]}}'
  fi
}
EOF

jq -n '
  def condition($type; $status; $reason): {type: $type, status: $status, reason: $reason, observedGeneration: 2};
  def parent($ref; $status; $reason): {
    controllerName: "io.cilium/gateway-controller", parentRef: $ref,
    conditions: [condition("Accepted"; "True"; "Accepted"), condition("ResolvedRefs"; $status; $reason)]
  };
  {metadata: {generation: 2}, status: {parents: [
    parent({group: "", kind: "Service", name: "mesh-source", port: 80}; "False"; "InvalidKind"),
    parent({group: "gateway.networking.k8s.io", kind: "Gateway", name: "mixed-ext-proc-gateway", sectionName: "http"}; "True"; "ResolvedRefs")
  ]}}
' >"$work_dir/valid.json"

check() {
  local name="$1" expected="$2" mutation="$3" message="$4" status=0
  jq "$mutation" "$work_dir/valid.json" >"$work_dir/route.json"
  MOCK_CASE="$name" MOCK_ROUTE="$work_dir/route.json" \
    bash "$repo_root/$scenario/verify.sh" "$work_dir/repo/$scenario" >"$work_dir/output" 2>&1 || status=$?
  if { [ "$expected" = pass ] && [ "$status" -ne 0 ]; } ||
    { [ "$expected" = fail ] && [ "$status" -eq 0 ]; } ||
    ! grep -Fq "$message" "$work_dir/output"; then
    echo "FAIL: $name: expected $expected with '$message', got exit $status" >&2
    cat "$work_dir/output" >&2
    exit 1
  fi
  printf 'PASS: %s\n' "$name"
}

status_error='must report ResolvedRefs=True for Gateway/'
check mixed-parents pass '.' 'Service /get still reaches the backend without ext_proc'
check wrong-service-parent fail '.status.parents[0].parentRef.port = 81' "$status_error"
check wrong-gateway-parent fail '.status.parents[1].parentRef.namespace = "other"' "$status_error"
check wrong-service-reason fail '.status.parents[0].conditions[1].reason = "BackendNotFound"' "$status_error"
check stale-service-status fail '.status.parents[0].conditions[1].observedGeneration = 1' "$status_error"
check gateway-missing-marker fail '.' 'did not return the WAF-marked backend response'
check mesh-bypasses-rejection fail '.' 'Service /headers returned 200, expected HTTP 500'
check mesh-unreachable fail '.' 'Service /headers returned 000, expected HTTP 500'
check sibling-fails fail '.' 'Service /get did not reach the backend without ext_proc'
check sibling-runs-processor fail '.' 'Service /get did not reach the backend without ext_proc'
