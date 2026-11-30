#!/usr/bin/env bash
set -euo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib/verify-helpers.sh
source "$repo_root/lib/verify-helpers.sh"

kubectl() {
  case "$1 $2 $3 $4" in
  'wait HTTPRoute/web -n backend-a') return 0 ;;
  'wait TLSRoute/tls -n backend-b') return 1 ;;
  'get TLSRoute/tls -n backend-b')
    printf '%s' "$mock_details"
    return "$mock_lookup_status"
    ;;
  *)
    echo "Unexpected kubectl call: $*" >&2
    return 99
    ;;
  esac
}

output=$(assert_route_accepted HTTPRoute web backend-a https 2>&1)
[ "$output" = 'PASS: HTTPRoute backend-a/web accepted by https listener' ]

check_failure() {
  local mock_details="$1" mock_lookup_status="$2" expected="$3" status=0 output
  output=$(assert_route_accepted TLSRoute tls backend-b tls 2>&1) || status=$?
  [ "$status" -eq 1 ]
  [ "$output" = "FAIL: TLSRoute backend-b/tls NOT accepted by tls listener
$expected" ]
}

diagnostic=$'  reason: NotAllowedByListeners\n  message: Route kind not allowed'
check_failure "$diagnostic" 0 "$diagnostic"
check_failure '' 0 '  Accepted condition unavailable'
check_failure '' 7 '  Accepted condition unavailable'
echo 'PASS: route admission reports rejection details and fails when the condition cannot be read'
