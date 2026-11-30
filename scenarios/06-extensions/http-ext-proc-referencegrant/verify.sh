#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")}/../../.." && pwd)"
source "${REPO_ROOT}/lib/verify-helpers.sh"

skip_on_versions "${SCENARIO_SKIP_VERSIONS:-}" "requires ext_proc ExtensionRef support"

kube_context="kind-${KIND_CLUSTER_NAME:-k8s-cilium-gapi}"
kubectl() {
  command kubectl --context "$kube_context" "$@"
}
require_crd ciliumenvoyextprocfilters.cilium.io \
  "use a Cilium build that supports ext_proc and set gatewayAPI.enableExtensionRefFilters=true"
grant=referencegrant/allow-backend-a-ext-proc-filter-to-other-service
processor=coraza-waf-extproc
processor_port=4317
unused_port=4318

assert_refs() {
  local status="$1" reason="$2" json
  json=$(kubectl get httproute/rg-route -n backend-a -o json) || return 1
  if ! jq -e --argjson identity "$route_identity" --arg status "$status" --arg reason "$reason" '
    (.metadata | [.uid, .generation]) == $identity
    and any(.status.parents[]?;
          .controllerName == "io.cilium/gateway-controller"
          and .parentRef.name == "rg-gateway" and .parentRef.namespace == "gateway-system"
          and .parentRef.sectionName == "http"
          and any(.conditions[]?; .type == "Accepted" and .status == "True" and .observedGeneration == $identity[1])
          and any(.conditions[]?; .type == "ResolvedRefs" and .status == $status
                  and .reason == $reason and .observedGeneration == $identity[1]))
  ' <<<"$json" >/dev/null; then
    echo "FAIL: unchanged rg-route did not report Accepted=True and ResolvedRefs=${status}/${reason}" >&2
    jq '{uid: .metadata.uid, generation: .metadata.generation, parents: .status.parents}' <<<"$json" >&2
    return 1
  fi
}

assert_route_action() {
  local resolved="$1"
  if ! kubectl get cec/cilium-gateway-rg-gateway -n gateway-system -o json |
    jq -e --arg host "$host" --arg resolved "$resolved" '
      any(.spec.resources[]? | select(."@type" == "type.googleapis.com/envoy.config.route.v3.RouteConfiguration")
          | .virtualHosts[]? | select(any(.domains[]?; . == $host)) | .routes[]?;
          if $resolved == "True" then .route != null else .directResponse.status == 500 end)
    ' >/dev/null; then
    echo "FAIL: CEC route action for ${host} does not match ResolvedRefs=${resolved}" >&2
    return 1
  fi
}

expect_route() {
  local step="$1" status="$2" reason="$3"
  retry_until 30 assert_refs "$status" "$reason"
  retry_until 30 assert_route_action "$status"
  if [ "$status" = True ]; then
    retry_until 30 assert_body "$url" x-waf-result --max-time 5 -H "Host: $host"
  else
    wait_http_status "$url" 500 30 --max-time 5 -H "Host: $host"
  fi
  echo "PASS: $step reconciled without changing the Route (ResolvedRefs=${status}/${reason})"
}

patch_grant() {
  kubectl patch "$grant" -n gateway-system --type=json \
    -p "[{\"op\":\"replace\",\"path\":\"/spec/to/0/name\",\"value\":\"$1\"}]" >/dev/null
}

patch_filter() {
  kubectl patch ciliumenvoyextprocfilter/coraza-waf -n backend-a --type=merge \
    -p "{\"spec\":{\"backendRef\":{\"port\":$1}}}" >/dev/null
}

patch_service() {
  kubectl patch "service/$processor" -n gateway-system --type=json \
    -p "[{\"op\":\"replace\",\"path\":\"/spec/ports/0/port\",\"value\":$1}]" >/dev/null
}

restore_pending() {
  local status=$? restore_status=0
  trap - EXIT
  if [ "$restore_filter" = true ]; then patch_filter "$processor_port" || restore_status=1; fi
  if [ "$restore_service" = true ]; then patch_service "$processor_port" || restore_status=1; fi
  if [ "$restore_grant" = true ]; then patch_grant ext-proc-other || restore_status=1; fi
  if [ "$restore_status" -ne 0 ]; then
    echo "FAIL: could not restore the ext_proc ReferenceGrant fixture" >&2
    if [ "$status" -eq 0 ]; then status=$restore_status; fi
  fi
  exit "$status"
}

wait_parallel \
  "pod/api -n backend-a --for=condition=Ready --timeout=${POD_READY_TIMEOUT:-10}s" \
  "deployment/$processor -n gateway-system --for=condition=Available --timeout=30s"
gateway_ports rg-gateway gateway-system 80
wait_gateway rg-gateway gateway-system Programmed
assert_listener_status rg-gateway gateway-system http 1 HTTPRoute GRPCRoute
host=ext-proc-rg.example.test
url="http://localhost:${PORT_80}/headers"
route_identity=$(kubectl get httproute/rg-route -n backend-a -o json | jq -c '.metadata | [.uid, .generation]')

expect_route 'Non-covering grant' False RefNotPermitted

# Each change has to converge before the next dependency is touched.
restore_filter=false restore_service=false restore_grant=true
trap restore_pending EXIT
patch_grant "$processor"
expect_route 'ReferenceGrant-only update' True ResolvedRefs

restore_filter=true
patch_filter "$unused_port"
expect_route 'Filter-only update to a missing port' False BackendNotFound
patch_filter "$processor_port"
restore_filter=false
expect_route 'Filter-only restoration' True ResolvedRefs

restore_service=true
patch_service "$unused_port"
expect_route 'Service-only removal of the matching port' False BackendNotFound
patch_service "$processor_port"
restore_service=false
expect_route 'Service-only restoration' True ResolvedRefs

patch_grant ext-proc-other
restore_grant=false
expect_route 'ReferenceGrant-only revocation' False RefNotPermitted
trap - EXIT
