#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")}/../../.." && pwd)"
source "${REPO_ROOT}/lib/verify-helpers.sh"
# shellcheck source=lib/envoy-metrics.sh
source "${REPO_ROOT}/lib/envoy-metrics.sh"

skip_on_versions "${SCENARIO_SKIP_VERSIONS:-}" "requires ext_proc ExtensionRef support"
require_crd ciliumenvoyextprocfilters.cilium.io \
  "use a Cilium build that supports ext_proc and set gatewayAPI.enableExtensionRefFilters=true"
gateway_ports grpc-ext-proc-gateway gateway-system 443

HOST=grpc-ext-proc.example.test
GRPC_ITERATIONS=5

# Tier 1: pods + certs
wait_parallel \
  "pod/grpc-api -n grpc-backend-a --for=condition=Ready --timeout=${POD_READY_TIMEOUT:-10}s" \
  "deployment/coraza-waf-extproc -n gateway-system --for=condition=Available --timeout=30s" \
  "certificate/grpc-ext-proc-gateway-certificate -n gateway-system --for=condition=Ready --timeout=10s"

# Tier 2: gateway
wait_gateway grpc-ext-proc-gateway gateway-system

# Tier 3: route
wait_route grpcroute grpc-ext-proc-route grpc-backend-a
wait_route grpcroute grpc-ext-proc-route grpc-backend-a ResolvedRefs

# --- Listener status assertions ---
assert_listener_status grpc-ext-proc-gateway gateway-system grpcs 1 HTTPRoute GRPCRoute

# Warm up the gRPC listener.
retry_until 10 grpc_call "$HOST" "$PORT_443" >/dev/null

metric_name="envoy_http_ext_proc_ceepf_grpc_2dbackend_2da_grpc_2dcoraza_2dwaf_streams_started"
metric_listener_prefix=""
metrics_timeout="${ENVOY_METRICS_READY_TIMEOUT:-30}"
metrics_probe_timeout="${ENVOY_METRICS_PROBE_TIMEOUT:-15s}"

# Capture a baseline after the listener is ready. The warm-up request may or may
# not have reached the same Envoy instance before metrics are scraped, so only
# the before/after delta from the remaining test traffic is asserted below.
envoy_ips=$(kubectl get pods -n kube-system -l app.kubernetes.io/name=cilium-envoy -o jsonpath='{range .items[*]}{.status.podIP}{" "}{end}')
if [ -z "$envoy_ips" ]; then
  echo "FAIL: no cilium-envoy pod IPs found for metrics scrape" >&2
  exit 1
fi

baseline_metric=$(wait_for_ext_proc_metric_sum "$metric_name" "$metric_listener_prefix" "$metrics_timeout")
echo "PASS: ext_proc Envoy metrics expose ceepf.grpc_backend_a.grpc_coraza_waf stats"

# Test 1: gRPC requests route to the backend through the ExtensionRef filter.
assert_grpc "$HOST" "$PORT_443" grpc-backend-a

# Test 2: Envoy ext_proc metrics increase after gRPC traffic.
assert_ext_proc_metric_increased "$metric_name" "$metric_listener_prefix" "$baseline_metric" "$metrics_timeout" "gRPC traffic"

# cilium/cilium#43881 — GRPCRoute Accepted message
assert_route_accepted_message GRPCRoute grpc-ext-proc-route grpc-backend-a
