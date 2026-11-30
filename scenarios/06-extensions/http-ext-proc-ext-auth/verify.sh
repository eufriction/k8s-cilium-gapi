#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")}/../../.." && pwd)"
source "${REPO_ROOT}/lib/verify-helpers.sh"

skip_on_versions "${SCENARIO_SKIP_VERSIONS:-}" "requires ext_proc ExtensionRef support"

# Fast-fail if CiliumEnvoyExtProcFilter CRD is absent — without it the
# per-route ext_proc config is never generated and both filters cannot coexist.
require_crd ciliumenvoyextprocfilters.cilium.io \
  "use a Cilium build that supports ext_proc and set gatewayAPI.enableExtensionRefFilters=true"

gateway_ports ext-proc-ext-auth-gateway gateway-system 80

HOST=ext-proc-ext-auth.example.test
BASE_URL="http://localhost:${PORT_80}"

# Tier 1: pods and deployments in parallel
wait_parallel \
  "pod/api -n backend-a --for=condition=Ready --timeout=${POD_READY_TIMEOUT:-10}s" \
  "deployment/coraza-waf-extproc -n gateway-system --for=condition=Available --timeout=30s" \
  "deployment/external-authz -n auth --for=condition=Available --timeout=30s"

# Tier 2: gateway
wait_gateway ext-proc-ext-auth-gateway gateway-system

# Tier 3: route
wait_route httproute ext-proc-ext-auth-route backend-a
if [ "${EXPECT_EXT_PROC_DISABLED:-false}" = true ]; then
  wait_route httproute ext-proc-ext-auth-route backend-a ResolvedRefs False
  if ! kubectl get httproute/ext-proc-ext-auth-route -n backend-a -o json |
    jq -e 'any(.status.parents[]?;
      .controllerName == "io.cilium/gateway-controller" and .parentRef.name == "ext-proc-ext-auth-gateway"
      and any(.conditions[]?; .type == "ResolvedRefs" and .status == "False" and .reason == "InvalidKind"
              and .message == "ExtensionRef filters are disabled"))' >/dev/null; then
    echo "FAIL: expected the Gateway parent to report ResolvedRefs=False/InvalidKind because ExtensionRef filters are disabled" >&2
    exit 1
  fi
else
  wait_route httproute ext-proc-ext-auth-route backend-a ResolvedRefs
fi

# --- Listener status ---
assert_listener_status ext-proc-ext-auth-gateway gateway-system http 1 HTTPRoute GRPCRoute

# Warm up the HTTP listener with the public path
retry_until 10 curl -fsS -H "Host: ${HOST}" "${BASE_URL}/public/headers" >/dev/null

# Test 1: /public — no filters active, neither WAF nor auth header injected
public_body=$(curl -fsS -H "Host: ${HOST}" "${BASE_URL}/public/headers")
if echo "$public_body" | grep -qi 'x-waf-result'; then
  echo "FAIL: /public unexpectedly has x-waf-result (WAF should not be active on this path)" >&2
  echo "$public_body" >&2
  exit 1
fi
if echo "$public_body" | grep -qi 'x-ext-authz-result'; then
  echo "FAIL: /public unexpectedly has x-ext-authz-result (ExternalAuth should not be active on this path)" >&2
  echo "$public_body" >&2
  exit 1
fi
echo "PASS: /public reaches backend with neither WAF nor ExternalAuth header"

if [ "${EXPECT_EXT_PROC_DISABLED:-false}" = true ]; then
  wait_http_status "${BASE_URL}/protected/headers" 500 30 --max-time 5 \
    -H "Host: ${HOST}" -H 'X-Authz-Token: allow'
  echo "PASS: disabled ExtensionRef reports InvalidKind and fails closed without breaking /public"
  exit 0
fi

# Test 2: /protected with a valid auth token — both filters must be active.
# The WAF injects x-waf-result and the auth service injects x-ext-authz-result
# as upstream request headers, both visible in go-httpbin /headers output.
body=$(curl -fsS -H "Host: ${HOST}" -H 'X-Authz-Token: allow' "${BASE_URL}/protected/headers")
if ! echo "$body" | grep -qi 'x-waf-result'; then
  echo "FAIL: /protected missing x-waf-result — WAF (ext_proc) filter not active on this rule" >&2
  echo "$body" >&2
  exit 1
fi
if ! echo "$body" | grep -qi 'x-ext-authz-result'; then
  echo "FAIL: /protected missing x-ext-authz-result — ExternalAuth filter not active on this rule" >&2
  echo "$body" >&2
  exit 1
fi
echo "PASS: /protected with auth token — both WAF and ExternalAuth filters active (coexistence confirmed)"

# Test 3: /protected without auth token — ExternalAuth must deny
assert_http "${BASE_URL}/protected/headers" 403 -H "Host: ${HOST}"
echo "PASS: /protected without token denied (HTTP 403)"

# Test 4: /protected with auth token but SQL injection — WAF must block
assert_http "${BASE_URL}/protected/get?q=union+select+1+from+users" 403 \
  -H "Host: ${HOST}" -H 'X-Authz-Token: allow'

assert_cors_filter_order() {
  if ! kubectl get cec/cilium-gateway-ext-proc-ext-auth-gateway -n gateway-system -o json |
    jq -e '
      [.spec.resources[]? | .. | objects | .httpFilters? | arrays | select(length > 0)
       | map(.name | if . == "envoy.filters.http.cors" then "cors"
                    elif startswith("envoy.filters.http.ext_proc/") then "ext_proc"
                    elif startswith("envoy.filters.http.ext_authz/") then "ext_authz"
                    else empty end)] == [["cors", "ext_proc", "ext_authz"]]
    ' >/dev/null; then
    echo "FAIL: expected CORS before ext_proc and ext_authz in the same HTTP filter chain" >&2
    return 1
  fi
}

assert_preflight() {
  local response
  if ! response=$(curl -fsS --max-time 5 -X OPTIONS -D - -o /dev/null -w '\n%{http_code} %{size_download}\n' \
    "${preflight_args[@]}" -H 'Access-Control-Request-Method: GET' "${BASE_URL}/protected/headers"); then
    echo "FAIL: token-free CORS preflight did not succeed" >&2
    return 1
  fi
  response=${response//$'\r'/}
  if ! grep -Eq '^20[04] 0$' <<<"$response" ||
    ! grep -Eiq '^access-control-allow-origin:[[:space:]]*https://frontend\.example\.test[[:space:]]*$' <<<"$response" ||
    ! grep -Eiq '^access-control-allow-methods:[[:space:]]*GET[[:space:]]*$' <<<"$response" ||
    ! grep -Eiq '^access-control-allow-headers:[[:space:]]*x-authz-token[[:space:]]*$' <<<"$response"; then
    echo "FAIL: unexpected CORS preflight response:" >&2
    printf '%s\n' "$response" >&2
    return 1
  fi
}

preflight_args=(-H "Host: ${HOST}" -H 'Origin: https://frontend.example.test' -H 'Access-Control-Request-Headers: x-authz-token')
retry_until 30 assert_cors_filter_order
retry_until 30 assert_preflight
# Without Access-Control-Request-Method this is an ordinary OPTIONS request.
assert_http "${BASE_URL}/protected/headers" 403 --max-time 5 -X OPTIONS "${preflight_args[@]}"
echo "PASS: token-free preflight returns a local CORS response before the callouts; ordinary OPTIONS still requires auth"
