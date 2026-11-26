#!/usr/bin/env bash
set -euo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
scenario=scenarios/06-extensions/http-ext-proc-shared-backend
work_dir=$(mktemp -d "${TEST_TMPDIR:-${TMPDIR:-/tmp}}/ext-proc-shared-backend.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT
mkdir -p "$work_dir/repo/lib" "$work_dir/repo/$scenario"

cat >"$work_dir/repo/lib/verify-helpers.sh" <<'EOF'
skip_on_versions() { :; }
require_crd() { :; }
wait_gateway() { :; }
wait_route() { :; }
assert_listener_status() { :; }
retry_until() { shift; "$@"; }

kubectl() {
  case "$*" in
    'get cec/cilium-gateway-shared-backend-gateway -n gateway-system'|'get cec/cilium-gateway-shared-backend-gateway -n gateway-system -o json')
      cat "$MOCK_CEC"
      ;;
    *) echo "Unexpected kubectl call: $*" >&2; return 99 ;;
  esac
}
EOF

ordinary=ext-proc-shared-backend:shared:8080
processor=ext-proc:$ordinary
jq -n --arg ordinary "$ordinary" --arg processor "$processor" '
  def cluster($name; $protocol): {
    "@type": "type.googleapis.com/envoy.config.cluster.v3.Cluster",
    name: $name,
    type: "EDS",
    edsClusterConfig: {serviceName: "ext-proc-shared-backend/shared:8080"},
    typedExtensionProtocolOptions: {
      "envoy.extensions.upstreams.http.v3.HttpProtocolOptions": {
        explicitHttpConfig: {($protocol): {}}
      }
    }
  };
  {spec: {resources: [
    {
      "@type": "type.googleapis.com/envoy.config.listener.v3.Listener",
      filterChains: [{filters: [{typedConfig: {httpFilters: [{typedConfig: {
        "@type": "type.googleapis.com/envoy.extensions.filters.http.ext_proc.v3.ExternalProcessor",
        grpcService: {envoyGrpc: {clusterName: $processor}}
      }}]}}]}]
    },
    {
      "@type": "type.googleapis.com/envoy.config.route.v3.RouteConfiguration",
      virtualHosts: [{routes: [{route: {cluster: $ordinary}}]}]
    },
    cluster($ordinary; "httpProtocolOptions"),
    cluster($processor; "http2ProtocolOptions")
  ]}}
' >"$work_dir/valid.json"

check() {
  local name="$1" expected="$2" mutation="$3" message="$4" status=0
  jq --arg ordinary "$ordinary" --arg processor "$processor" "$mutation" \
    "$work_dir/valid.json" >"$work_dir/cec.json"
  MOCK_CEC="$work_dir/cec.json" bash "$repo_root/$scenario/verify.sh" "$work_dir/repo/$scenario" \
    >"$work_dir/output" 2>&1 || status=$?
  if { [ "$expected" = pass ] && [ "$status" -ne 0 ]; } ||
    { [ "$expected" = fail ] && [ "$status" -eq 0 ]; } ||
    ! grep -Fq "$message" "$work_dir/output"; then
    echo "FAIL: $name: expected $expected with '$message', got exit $status" >&2
    cat "$work_dir/output" >&2
    exit 1
  fi
  printf 'PASS: %s\n' "$name"
}

filter='.spec.resources[0].filterChains[0].filters[0].typedConfig.httpFilters[0].typedConfig'
ref=$filter.grpcService.envoyGrpc.clusterName
route='.spec.resources[1].virtualHosts[0].routes[0].route.cluster'
options='typedExtensionProtocolOptions["envoy.extensions.upstreams.http.v3.HttpProtocolOptions"].explicitHttpConfig'

check separate-clusters pass '.' "separates HTTP cluster $ordinary from gRPC cluster $processor"
check alternate-processor-name pass "($ref, .spec.resources[3].name) = \"renamed-processor\"" \
  "separates HTTP cluster $ordinary from gRPC cluster renamed-processor"
check shared-cluster fail "$ref = \$ordinary" 'HTTP route and ext_proc reference the same cluster'
check missing-processor-cluster fail '.spec.resources |= .[:-1]' 'expected exactly one cluster named ext-proc:'
check duplicate-processor-cluster fail '.spec.resources += [.spec.resources[3]]' 'expected exactly one cluster named ext-proc:'
check unrelated-grpc-reference fail "${filter}[\"@type\"] = \"type.googleapis.com/envoy.extensions.filters.http.ext_authz.v3.ExtAuthz\"" \
  'expected one ExternalProcessor HTTP filter with an Envoy gRPC cluster reference'
check wrong-route-cluster fail "$route = \$processor" 'HTTP route does not reference'
check wrong-http-protocol fail ".spec.resources[2].$options = {http2ProtocolOptions: {}}" 'must use explicit HTTP/1.1'
check wrong-grpc-protocol fail ".spec.resources[3].$options = {httpProtocolOptions: {}}" 'must use explicit HTTP/2'
check different-eds-key fail '.spec.resources[3].edsClusterConfig.serviceName = "other/shared:8080"' \
  'must both use EDS service key ext-proc-shared-backend/shared:8080'
check same-wrong-eds-key fail '(.spec.resources[2:][].edsClusterConfig.serviceName) = "other/shared:8080"' \
  'must both use EDS service key ext-proc-shared-backend/shared:8080'
