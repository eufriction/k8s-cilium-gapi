#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")}/../../.." && pwd)"
source "${REPO_ROOT}/lib/verify-helpers.sh"

skip_on_versions "${SCENARIO_SKIP_VERSIONS:-}" "requires ext_proc ExtensionRef support on Gateway parents"
require_crd ciliumenvoyextprocfilters.cilium.io \
  "use a Cilium build that supports ext_proc and set gatewayAPI.enableExtensionRefFilters=true"

namespace=ext-proc-gamma
gateway=mixed-ext-proc-gateway
route=mixed-ext-proc-route
mesh_service=mesh-source
host=mixed-ext-proc.example.test

assert_parent_statuses() {
  local json
  json=$(kubectl get "httproute/$route" -n "$namespace" -o json) || return 1

  if ! jq -e --arg ns "$namespace" --arg gateway "$gateway" --arg service "$mesh_service" '
    .metadata.generation as $generation
    | def condition($type; $status; $reason):
        any(.conditions[]?; .type == $type and .status == $status
            and .reason == $reason and .observedGeneration == $generation);
      [.status.parents[]?
       | select(.controllerName == "io.cilium/gateway-controller"
                and (.parentRef.namespace // $ns) == $ns)] as $parents
    | any($parents[];
          .parentRef.group == "gateway.networking.k8s.io" and .parentRef.kind == "Gateway"
          and .parentRef.name == $gateway and .parentRef.sectionName == "http"
          and condition("Accepted"; "True"; "Accepted")
          and condition("ResolvedRefs"; "True"; "ResolvedRefs"))
      and any($parents[];
          .parentRef.group == "" and .parentRef.kind == "Service"
          and .parentRef.name == $service and .parentRef.port == 80
          and condition("Accepted"; "True"; "Accepted")
          and condition("ResolvedRefs"; "False"; "InvalidKind"))
  ' <<<"$json" >/dev/null; then
    echo "FAIL: ${route} must report ResolvedRefs=True for Gateway/${gateway} and ResolvedRefs=False/InvalidKind for Service/${mesh_service}:80" >&2
    jq '.status.parents' <<<"$json" >&2
    return 1
  fi
  echo "PASS: Gateway parent resolves ext_proc; Service parent reports ResolvedRefs=False/InvalidKind"
}

assert_gateway_filter() {
  local body
  if ! body=$(curl -fsS --noproxy '*' --max-time 5 -H "Host: $host" "http://localhost:${PORT_80}/headers") ||
    ! jq -e 'any((.headers // {}) | keys[]; ascii_downcase == "x-waf-result")' <<<"$body" >/dev/null; then
    echo "FAIL: Gateway /headers did not return the WAF-marked backend response" >&2
    return 1
  fi
  echo "PASS: Gateway /headers reaches the backend with the WAF marker"
}

mesh_curl() {
  kubectl exec -n "$namespace" pod/netshoot-client -- \
    curl --noproxy '*' --max-time 5 -H "Host: $host" "$@"
}

assert_mesh_rejection() {
  local status
  if ! status=$(mesh_curl -sS -o /dev/null -w '%{http_code}' "http://${mesh_service}/headers") || [ "$status" != 500 ]; then
    echo "FAIL: Service /headers returned ${status:-<no response>}, expected HTTP 500" >&2
    return 1
  fi
  echo "PASS: Service /headers fails closed with HTTP 500"
}

assert_mesh_sibling() {
  local body
  if ! body=$(mesh_curl -fsS "http://${mesh_service}/get") ||
    ! jq -e '(.url | endswith("/get")) and all((.headers // {}) | keys[]; ascii_downcase != "x-waf-result")' \
      <<<"$body" >/dev/null; then
    echo "FAIL: Service /get did not reach the backend without ext_proc" >&2
    return 1
  fi
  echo "PASS: Service /get still reaches the backend without ext_proc"
}

wait_parallel \
  "pod/api -n $namespace --for=condition=Ready --timeout=${POD_READY_TIMEOUT:-30}s" \
  "pod/netshoot-client -n $namespace --for=condition=Ready --timeout=${POD_READY_TIMEOUT:-30}s" \
  "deployment/coraza-waf-extproc -n $namespace --for=condition=Available --timeout=60s"
wait_gateway "$gateway" "$namespace" Programmed
assert_listener_status "$gateway" "$namespace" http 1 HTTPRoute GRPCRoute
retry_until "${ROUTE_READY_TIMEOUT:-30}" assert_parent_statuses
gateway_ports "$gateway" "$namespace" 80

retry_until 30 assert_gateway_filter
retry_until 30 assert_mesh_rejection
retry_until 30 assert_mesh_sibling
