#!/usr/bin/env bash
set -euo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib/verify-helpers.sh
source "$repo_root/lib/verify-helpers.sh"

body=$'X-Ext-Authz-Result: ALLOWED-HTTP\nX-Waf-Result: ok'
shopt -u nocasematch
assert_response_markers "$body" /protected present x-ext-authz-result allowed-http x-waf-result
assert_response_markers 'public response' /public absent x-ext-authz-result x-waf-result
assert_response_markers "$body" /protected absent 'allowed.http' 'allowed-*'
if shopt -q nocasematch; then
  echo 'FAIL: assertion changed caller shell options' >&2
  exit 1
fi

check_failure() {
  local expected="$1" first="$2" marker="$3" output status=0
  output=$(assert_response_markers "$body" /protected "$expected" "$first" "$marker" 2>&1) || status=$?
  [ "$status" -eq 1 ] && [[ $output == *'/protected'* && $output == *"$marker"* ]] || {
    printf 'FAIL: expected a diagnostic for %s %s, got %s: %s\n' "$expected" "$marker" "$status" "$output" >&2
    exit 1
  }
}
check_failure present x-ext-authz-result allowed-grpc
check_failure absent allowed-grpc x-ext-authz-result
echo 'PASS: response markers check case-insensitive literal presence and absence'
