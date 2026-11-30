#!/usr/bin/env bash
set -euo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
work_dir=$(mktemp -d "${TEST_TMPDIR:-${TMPDIR:-/tmp}}/fixture-route-delete.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT
mkdir "$work_dir/gateway"
cd "$work_dir"
export FIXTURE_DEPLOYED=true

sleep() { :; }
kubectl() {
  case "$*" in
  'kustomize gateway/ --load-restrictor=LoadRestrictionsNone') echo fixture ;;
  'get gateway -n gateway-system -o name' | 'rollout status daemonset/cilium '*) ;;
  'get -f - --ignore-not-found --no-headers -o custom-columns=API:.apiVersion,KIND:.kind,NAMESPACE:.metadata.namespace,NAME:.metadata.name')
    grep -qx fixture || return 99
    cat identities
    return "${DISCOVERY_STATUS:-0}"
    ;;
  'delete --ignore-not-found -f -')
    grep -qx fixture || return 99
    echo 'full manifest' >>deletes
    ;;
  delete\ *)
    printf '%s\n' "$*" >>deletes
    return "${DELETE_STATUS:-0}"
    ;;
  *)
    echo "Unexpected kubectl call: $*" >&2
    return 99
    ;;
  esac
}
export -f kubectl sleep

run_delete() {
  : >deletes
  bash "$repo_root/lib/scenario-delete.sh"
}

cat >identities <<'EOF'
gateway.networking.k8s.io/v1 HTTPRoute backend-a shared
gateway.networking.k8s.io/v1 HTTPRoute backend-b shared
gateway.networking.k8s.io/v1 GRPCRoute backend-a grpc
gateway.networking.k8s.io/v1 TLSRoute backend-b tls
cert-manager.io/v1 Certificate backend-a shared
example.test/v1 HTTPRoute backend-a shared
EOF
run_delete
diff -u - deletes <<'EOF'
delete httproute.gateway.networking.k8s.io/shared -n backend-a --ignore-not-found
delete httproute.gateway.networking.k8s.io/shared -n backend-b --ignore-not-found
delete grpcroute.gateway.networking.k8s.io/grpc -n backend-a --ignore-not-found
delete tlsroute.gateway.networking.k8s.io/tls -n backend-b --ignore-not-found
full manifest
EOF

# Neither incomplete discovery nor a failed route delete may advance to the Gateway.
for failure in DISCOVERY_STATUS DELETE_STATUS; do
  status=0
  export "${failure}=7"
  run_delete || status=$?
  unset "$failure"
  [ "$status" -eq 7 ]
  if grep -qx 'full manifest' deletes; then
    echo "FAIL: deleted full manifest after $failure" >&2
    exit 1
  fi
done

: >identities
run_delete
diff -u - deletes <<'EOF'
full manifest
EOF
printf 'PASS: fixture teardown deletes only namespaced routes before the full manifest\n'
