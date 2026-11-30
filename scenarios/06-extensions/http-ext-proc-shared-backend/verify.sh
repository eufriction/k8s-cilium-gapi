#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")}/../../.." && pwd)"
source "${REPO_ROOT}/lib/verify-helpers.sh"

skip_on_versions "${SCENARIO_SKIP_VERSIONS:-}" "requires ext_proc ExtensionRef support"
require_crd ciliumenvoyextprocfilters.cilium.io \
  "use a Cilium build that supports ext_proc and set gatewayAPI.enableExtensionRefFilters=true"

namespace=ext-proc-shared-backend
gateway_ns="gateway-system"
gateway=shared-backend-gateway
route=shared-backend-route
cec_name=cilium-gateway-${gateway}
ordinary_cluster="${namespace}:shared:8080"
eds_key="${namespace}/shared:8080"

wait_gateway "$gateway" "$gateway_ns"
wait_route httproute "$route" "$namespace"
wait_route httproute "$route" "$namespace" ResolvedRefs
assert_listener_status "$gateway" "$gateway_ns" http 1 HTTPRoute GRPCRoute

assert_shared_backend_clusters() {
  local cec_json result
  cec_json=$(kubectl get "cec/${cec_name}" -n "$gateway_ns" -o json 2>/dev/null) || return 1

  if ! result=$(jq -er --arg ordinary "$ordinary_cluster" --arg eds "$eds_key" '
    def require(test; message): if test then . else error(message) end;
    def resources($type):
      .spec.resources[]? | select(."@type" == ("type.googleapis.com/" + $type));
    def cluster($name):
      [resources("envoy.config.cluster.v3.Cluster") | select(.name == $name)]
      | require(length == 1; "expected exactly one cluster named \($name), found \(length)")
      | .[0];
    def uses_protocol($wanted; $other):
      .typedExtensionProtocolOptions["envoy.extensions.upstreams.http.v3.HttpProtocolOptions"].explicitHttpConfig
      | (.[$wanted] | type) == "object" and .[$other] == null;

    [resources("envoy.config.listener.v3.Listener")
     | .filterChains[]?.filters[]?.typedConfig.httpFilters[]?.typedConfig
     | select(."@type" == "type.googleapis.com/envoy.extensions.filters.http.ext_proc.v3.ExternalProcessor")
     | .grpcService.envoyGrpc.clusterName] as $refs
    | require(($refs | length) == 1 and ($refs[0] | type) == "string" and $refs[0] != "";
        "expected one ExternalProcessor HTTP filter with an Envoy gRPC cluster reference")
    | $refs[0] as $processor
    | require($processor != $ordinary; "HTTP route and ext_proc reference the same cluster \($ordinary)")
    | require(any(resources("envoy.config.route.v3.RouteConfiguration") | .virtualHosts[]?.routes[]?;
                  .route.cluster == $ordinary); "HTTP route does not reference \($ordinary)")
    | cluster($ordinary) as $http_cluster
    | cluster($processor) as $processor_cluster
    | require($http_cluster | uses_protocol("httpProtocolOptions"; "http2ProtocolOptions");
        "cluster \($ordinary) must use explicit HTTP/1.1")
    | require($processor_cluster | uses_protocol("http2ProtocolOptions"; "httpProtocolOptions");
        "cluster \($processor) must use explicit HTTP/2")
    | require(all(($http_cluster, $processor_cluster); .type == "EDS" and .edsClusterConfig.serviceName == $eds);
        "clusters \($ordinary) and \($processor) must both use EDS service key \($eds)")
    | $processor
  ' <<<"$cec_json" 2>&1); then
    echo "FAIL: CEC ${cec_name}: ${result}" >&2
    return 1
  fi

  echo "PASS: ${cec_name} separates HTTP cluster ${ordinary_cluster} from gRPC cluster ${result} (EDS: ${eds_key})"
}

retry_until 30 kubectl get "cec/${cec_name}" -n "$gateway_ns" >/dev/null
retry_until 30 assert_shared_backend_clusters
