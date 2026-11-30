#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")}/../../.." && pwd)"
source "${REPO_ROOT}/lib/verify-helpers.sh"
skip_on_versions "${SCENARIO_SKIP_VERSIONS:-}" "per-listener allowedRoutes.kinds broken — CheckGatewayRouteKindAllowed global overwrite (cilium#45559)"
gateway_ports kind-https-tls-gateway gateway-system 443

# --- Wait for resources ---
wait_parallel \
  "pod/api -n backend-a --for=condition=Ready --timeout=${POD_READY_TIMEOUT:-10}s" \
  "pod/backend-mtls -n backend-b --for=condition=Ready --timeout=${MTLS_POD_READY_TIMEOUT:-60}s" \
  "certificate/kind-https-tls-gateway-certificate -n gateway-system --for=condition=Ready --timeout=10s" \
  "certificate/backend-b-mtls-ca -n backend-b --for=condition=Ready --timeout=10s" \
  "certificate/backend-b-mtls-server -n backend-b --for=condition=Ready --timeout=10s" \
  "certificate/backend-b-mtls-client -n backend-b --for=condition=Ready --timeout=10s"
wait_gateway kind-https-tls-gateway gateway-system

echo "--- Checking route acceptance ---"
route_fail=0

assert_route_accepted HTTPRoute backend-a-web-route backend-a https || route_fail=1
assert_route_accepted TLSRoute backend-b-mtls-route backend-b tls || route_fail=1

if [ "$route_fail" -eq 1 ]; then
  echo ""
  echo "--- Diagnostic: Gateway listener status ---"
  kubectl get gateway kind-https-tls-gateway -n gateway-system -o jsonpath='{range .status.listeners[*]}listener={.name}  attachedRoutes={.attachedRoutes}  supportedKinds={.supportedKinds[*].kind}{"\n"}{end}'
  echo ""
  echo "Per-listener allowedRoutes.kinds not scoped correctly."
  echo "  The tls listener (kinds=[TLSRoute]) overwrites the Accepted condition"
  echo "  for the HTTPRoute on the https listener."
  echo "  See: https://github.com/cilium/cilium/issues/45559"
  exit 1
fi

# --- Listener status assertions ---
# Explicit allowedRoutes.kinds — assert both attachedRoutes and supportedKinds.
assert_listener_status kind-https-tls-gateway gateway-system https 1 HTTPRoute
assert_listener_status kind-https-tls-gateway gateway-system tls 1 TLSRoute
echo "PASS: Per-listener attachedRoutes and supportedKinds correct"

# --- HTTPS termination (web.example.test on port 443) ---
retry_until 10 curl -kfsS --resolve "web.example.test:${PORT_443}:127.0.0.1" https://web.example.test:"${PORT_443}"/headers >/dev/null
echo "PASS: HTTPS termination — web.example.test on port 443"

# --- TLS passthrough with mTLS (mtls-b.example.test on port 443) ---
CERT_DIR=$(mktemp -d)
trap 'rm -rf "$CERT_DIR"' EXIT

write_mtls_credentials backend-b "$CERT_DIR/b"

curl -fsS --resolve "mtls-b.example.test:${PORT_443}:127.0.0.1" \
  --cacert "$CERT_DIR/b-ca.crt" --cert "$CERT_DIR/b-client.crt" --key "$CERT_DIR/b-client.key" \
  https://mtls-b.example.test:"${PORT_443}"/ >/dev/null
echo "PASS: TLS passthrough — mtls-b.example.test mTLS on port 443"

# --- Status message checks ---
assert_route_accepted_message TLSRoute backend-b-mtls-route backend-b
