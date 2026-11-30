#!/usr/bin/env bash
set -euo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib/verify-helpers.sh
source "$repo_root/lib/verify-helpers.sh"
work_dir=$(mktemp -d "${TEST_TMPDIR:-${TMPDIR:-/tmp}}/mtls-credentials.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT

kubectl() {
  case "$*" in
  "get secret $5-mtls-server -n $5 -o jsonpath={.data.ca\.crt}") printf '%s ca' "$5" ;;
  "get secret $5-mtls-client -n $5 -o jsonpath={.data.tls\.crt}") printf '%s cert' "$5" ;;
  "get secret $5-mtls-client -n $5 -o jsonpath={.data.tls\.key}") printf '%s key' "$5" ;;
  *)
    echo "Unexpected kubectl call: $*" >&2
    return 99
    ;;
  esac | base64
}

for id in a b; do
  prefix="$work_dir/identity $id"
  write_mtls_credentials "backend-$id" "$prefix"
  [ "$(cat "$prefix-ca.crt")" = "backend-$id ca" ]
  [ "$(cat "$prefix-client.crt")" = "backend-$id cert" ]
  [ "$(cat "$prefix-client.key")" = "backend-$id key" ]
done

kubectl() { return 7; }
status=0
write_mtls_credentials backend-a "$work_dir/failed" || status=$?
[ "$status" -eq 7 ] && [ ! -e "$work_dir/failed-client.crt" ] || exit 1
echo 'PASS: mTLS credentials retain backend identity and propagate lookup errors'
