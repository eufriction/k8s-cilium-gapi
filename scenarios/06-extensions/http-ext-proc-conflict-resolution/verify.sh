#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")}/../../.." && pwd)"
source "${REPO_ROOT}/lib/verify-helpers.sh"

skip_on_versions "${SCENARIO_SKIP_VERSIONS:-}" "requires ext_proc ExtensionRef support"

require_crd ciliumenvoyextprocfilters.cilium.io \
  "use a Cilium build that supports ext_proc and set gatewayAPI.enableExtensionRefFilters=true"

gateway_ports ext-proc-conflict-resolution-gateway gateway-system 80
HOST=ext-proc-auth.example.test
BASE_URL="http://localhost:${PORT_80}"

wait_parallel \
  "pod/api -n backend-a --for=condition=Ready --timeout=${POD_READY_TIMEOUT:-30}s" \
  "pod/api -n backend-b --for=condition=Ready --timeout=${POD_READY_TIMEOUT:-30}s" \
  "deployment/coraza-waf-extproc -n gateway-system --for=condition=Available --timeout=60s" \
  "deployment/external-authz -n auth --for=condition=Available --timeout=60s"

gw_timeout="${GW_READY_TIMEOUT:-30}s"
wait_gateway ext-proc-conflict-resolution-gateway gateway-system
kubectl wait gateway/ext-proc-conflict-resolution-gateway -n gateway-system \
  --for='jsonpath={.status.conditions[?(@.type=="Programmed")].status}=True' \
  --timeout="$gw_timeout"

tie_and_ordered_routes=(
  "backend-a|00-oldest-route"
  "backend-a|a-tie-route"
  "backend-b|a-tie-route"
  "backend-b|b-tie-route"
  "backend-b|newest-route"
  "backend-a|auth-route"
  "backend-b|overlap-fallback"
)
for route in "${tie_and_ordered_routes[@]}"; do
  IFS='|' read -r namespace name <<<"$route"
  wait_route httproute "$name" "$namespace"
  wait_route httproute "$name" "$namespace" ResolvedRefs
done

echo "PASS: fully valid HTTPRoutes are Accepted=True and ResolvedRefs=True"

wait_route httproute invalid-route backend-a
wait_route httproute invalid-route backend-a ResolvedRefs False
invalid_reason=$(kubectl get httproute/invalid-route -n backend-a \
  -o 'jsonpath={.status.parents[0].conditions[?(@.type=="ResolvedRefs")].reason}')
if [ "$invalid_reason" != "BackendNotFound" ]; then
  echo "FAIL: invalid-route ResolvedRefs reason=${invalid_reason} (expected BackendNotFound)" >&2
  exit 1
fi
echo "PASS: invalid-route reports ResolvedRefs=False, reason=BackendNotFound"

assert_listener_status ext-proc-conflict-resolution-gateway gateway-system http 9 HTTPRoute GRPCRoute

cec_name=cilium-gateway-ext-proc-conflict-resolution-gateway
scenario_dir="${REPO_ROOT}/scenarios/06-extensions/http-ext-proc-conflict-resolution"
tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT
actual_all="$tmp_dir/actual-all"
actual_extproc="$tmp_dir/actual-extproc"
expected_extproc="$tmp_dir/expected-extproc"
expected_rows="$tmp_dir/expected-rows"

# These compatible sequences mirror the route manifests. Rank filters by the
# observed route precedence, then preserve all route adjacency constraints.
route_filter_specs=(
  "backend-a|00-oldest-route|oldest-first|shared-a|oldest-last"
  "backend-a|a-tie-route|shared-a|a-tie-last"
  "backend-b|a-tie-route|b-tie-first|shared-b|b-tie-last"
  "backend-b|b-tie-route|shared-b|b-name-tie-last"
  "backend-b|newest-route|newest-first|newest-last"
  "backend-a|auth-route|auth-extproc"
)
for route_spec in "${route_filter_specs[@]}"; do
  IFS='|' read -r -a fields <<<"$route_spec"
  namespace=${fields[0]}
  route=${fields[1]}
  timestamp=$(kubectl get httproute/"$route" -n "$namespace" \
    -o jsonpath='{.metadata.creationTimestamp}')
  if [ -z "$timestamp" ]; then
    echo "FAIL: ${namespace}/${route} has no creation timestamp" >&2
    exit 1
  fi
  for ((index = 2; index < ${#fields[@]}; index++)); do
    printf '%s\t%s\t%s\t%s\tenvoy.filters.http.ext_proc/%s/%s\n' \
      "$timestamp" "$namespace" "$route" "$((index - 2))" "$namespace" "${fields[index]}"
  done
done >"$tmp_dir/unsorted-rows"
LC_ALL=C sort -t "$(printf '\t')" -k1,1 -k2,2 -k3,3 -k4,4n \
  "$tmp_dir/unsorted-rows" >"$expected_rows"
awk -f "$scenario_dir/expected-order.awk" "$expected_rows" >"$expected_extproc"

assert_cec_filters() {
  # Read order and auth placement from the same CEC snapshot on each attempt.
  if ! kubectl get cec/"$cec_name" -n gateway-system -o json |
    jq -r '
      [.spec.resources[] | .. | objects | .httpFilters
       | select(type == "array" and length > 0)]
      | if length == 1 then .[0][].name
        else error("expected one nonempty HTTP filter chain, found \(length)")
        end
    ' >"$actual_all"; then
    echo "FAIL: could not read HTTP filters from ${cec_name}" >&2
    return 1
  fi
  grep '^envoy.filters.http.ext_proc/' "$actual_all" >"$actual_extproc" || true
  if ! diff -u "$expected_extproc" "$actual_extproc" >&2; then
    echo "FAIL: generated ext_proc order does not match the observed route precedence and constraints" >&2
    echo "Route precedence and filter declarations:" >&2
    cat "$expected_rows" >&2
    return 1
  fi

  local first_auth last_extproc
  first_auth=$(awk '/^envoy.filters.http.ext_authz\// {print NR; exit}' "$actual_all")
  last_extproc=$(awk '/^envoy.filters.http.ext_proc\// {line=NR} END {print line+0}' "$actual_all")
  if [ -z "$first_auth" ] || [ "$last_extproc" -eq 0 ] || [ "$last_extproc" -ge "$first_auth" ]; then
    echo "FAIL: ext_proc filters are not all before ext_authz (last ext_proc line ${last_extproc}, first ext_authz line ${first_auth:-missing})" >&2
    cat "$actual_all" >&2
    return 1
  fi
}

retry_until 30 assert_cec_filters
echo "PASS: CEC ext_proc order follows observed route precedence and compatible constraints"
echo "PASS: all ext_proc filters precede ext_authz in the generated HTTP filter chain"

retry_until 20 curl -fsS -H "Host: ${HOST}" -H 'X-Authz-Token: allow' \
  "${BASE_URL}/headers" >/dev/null
body=$(curl -fsS -H "Host: ${HOST}" -H 'X-Authz-Token: allow' "${BASE_URL}/headers")
if ! echo "$body" | grep -qi 'x-waf-result'; then
  echo "FAIL: authenticated route is missing x-waf-result" >&2
  exit 1
fi
if ! echo "$body" | grep -qi 'x-ext-authz-result'; then
  echo "FAIL: authenticated route is missing x-ext-authz-result" >&2
  exit 1
fi
echo "PASS: authenticated route runs ext_proc and ExternalAuth"

wait_http_status "${BASE_URL}/headers" 500 30 \
  -H 'Host: ext-proc-invalid.example.test'
echo "PASS: invalid ext_proc reference fails closed with HTTP 500"

assert_partial_conflict() {
  kubectl get httproute/partial-conflict -n backend-a -o json | jq -e '
    .metadata.generation as $gen |
    def condition($type; $reason): any(.conditions[]?;
      .type == $type and .status == "True" and .reason == $reason and .observedGeneration == $gen);
    any(.status.parents[]?; .controllerName == "io.cilium/gateway-controller"
      and .parentRef.name == "ext-proc-conflict-resolution-gateway"
      and .parentRef.namespace == "gateway-system" and .parentRef.sectionName == "http"
      and condition("Accepted"; "Accepted") and condition("ResolvedRefs"; "ResolvedRefs")
      and condition("PartiallyInvalid"; "OrderingConflict"))
          or error("partial-conflict: expected accepted, resolved Gateway parent with PartiallyInvalid/OrderingConflict")' >/dev/null
}

assert_overlap_backend() {
  local path="$1" backend="$2"
  curl -fsS --max-time 5 -H 'Host: ext-proc-overlap.example.test' "${BASE_URL}/anything/$path" |
    jq -e --arg backend "$backend" '.headers["X-Routed-To"] as $got | $got == [$backend]
          or error("expected X-Routed-To=\($backend), got \($got)")' >/dev/null
}

retry_until 30 assert_partial_conflict
retry_until 30 assert_overlap_backend overlap backend-b
retry_until 30 assert_overlap_backend sibling backend-a
echo "PASS: partial OrderingConflict falls through to backend-b; valid sibling still reaches backend-a"
