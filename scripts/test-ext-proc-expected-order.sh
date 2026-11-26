#!/usr/bin/env bash
set -euo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
oracle="$repo_root/scenarios/06-extensions/http-ext-proc-conflict-resolution/expected-order.awk"
work_dir=$(mktemp -d "${TEST_TMPDIR:-${TMPDIR:-/tmp}}/ext-proc-expected-order.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT

if [ ! -r "$oracle" ]; then
  echo "FAIL: oracle not found: $oracle" >&2
  exit 1
fi

sort_rows() {
  LC_ALL=C sort -t "$(printf '\t')" -k1,1 -k2,2 -k3,3 -k4,4n "$1" >"$work_dir/sorted"
}

check_order() {
  local name="$1" input="$2" expected="$3"
  sort_rows "$input"
  if ! awk -F '\t' -f "$oracle" "$work_dir/sorted" >"$work_dir/actual"; then
    echo "FAIL: $name returned nonzero" >&2
    exit 1
  fi
  if ! diff -u "$expected" "$work_dir/actual"; then
    echo "FAIL: $name produced the wrong order" >&2
    exit 1
  fi
  printf 'PASS: %s\n' "$name"
}

# A newer route puts a filter before one first seen on an older route.
printf '%b\n' \
  '2026-01-03T00:00:00Z\tns\tnewer\t1\tenvoy.filters.http.ext_proc/ns/shared' \
  '2026-01-01T00:00:00Z\tns\tolder\t1\tenvoy.filters.http.ext_proc/ns/after' \
  '2026-01-04T00:00:00Z\tns\tlast\t0\tenvoy.filters.http.ext_proc/ns/last' \
  '2026-01-03T00:00:00Z\tns\tnewer\t0\tenvoy.filters.http.ext_proc/ns/before' \
  '2026-01-02T00:00:00Z\tns\tmiddle\t0\tenvoy.filters.http.ext_proc/ns/middle' \
  '2026-01-01T00:00:00Z\tns\tolder\t0\tenvoy.filters.http.ext_proc/ns/shared' >"$work_dir/reversed"
printf '%s\n' \
  'envoy.filters.http.ext_proc/ns/middle' \
  'envoy.filters.http.ext_proc/ns/before' \
  'envoy.filters.http.ext_proc/ns/shared' \
  'envoy.filters.http.ext_proc/ns/after' \
  'envoy.filters.http.ext_proc/ns/last' >"$work_dir/reversed.expected"
check_order reversed-shared-precedence "$work_dir/reversed" "$work_dir/reversed.expected"

# The same rows in the opposite input order must produce the same result.
awk '{ rows[NR] = $0 } END { for (i = NR; i > 0; i--) print rows[i] }' \
  "$work_dir/reversed" >"$work_dir/permuted"
check_order input-order-independence "$work_dir/permuted" "$work_dir/reversed.expected"

# Equal timestamps are ordered by namespace and route name; same-named routes
# in different namespaces must remain distinct when their edges are built.
printf '%b\n' \
  '2026-01-01T00:00:00Z\tns-b\tb-route\t0\tenvoy.filters.http.ext_proc/ns/beta' \
  '2026-01-01T00:00:00Z\tns-b\ta-route\t1\tenvoy.filters.http.ext_proc/ns/shared' \
  '2026-01-01T00:00:00Z\tns-b\ta-route\t0\tenvoy.filters.http.ext_proc/ns/before' \
  '2026-01-01T00:00:00Z\tns-a\tb-route\t0\tenvoy.filters.http.ext_proc/ns/alpha' \
  '2026-01-01T00:00:00Z\tns-a\ta-route\t1\tenvoy.filters.http.ext_proc/ns/after' \
  '2026-01-01T00:00:00Z\tns-a\ta-route\t0\tenvoy.filters.http.ext_proc/ns/shared' >"$work_dir/ties"
printf '%s\n' \
  'envoy.filters.http.ext_proc/ns/alpha' \
  'envoy.filters.http.ext_proc/ns/before' \
  'envoy.filters.http.ext_proc/ns/shared' \
  'envoy.filters.http.ext_proc/ns/after' \
  'envoy.filters.http.ext_proc/ns/beta' >"$work_dir/ties.expected"
check_order tied-namespace-and-name "$work_dir/ties" "$work_dir/ties.expected"

# Numeric filter indexes, including 10, determine each route's adjacency.
printf '%b\n' \
  '2026-01-01T00:00:00Z\tns\troute\t10\tenvoy.filters.http.ext_proc/ns/f10' \
  '2026-01-01T00:00:00Z\tns\troute\t9\tenvoy.filters.http.ext_proc/ns/f9' \
  '2026-01-01T00:00:00Z\tns\troute\t8\tenvoy.filters.http.ext_proc/ns/f8' \
  '2026-01-01T00:00:00Z\tns\troute\t7\tenvoy.filters.http.ext_proc/ns/f7' \
  '2026-01-01T00:00:00Z\tns\troute\t6\tenvoy.filters.http.ext_proc/ns/f6' \
  '2026-01-01T00:00:00Z\tns\troute\t5\tenvoy.filters.http.ext_proc/ns/f5' \
  '2026-01-01T00:00:00Z\tns\troute\t4\tenvoy.filters.http.ext_proc/ns/f4' \
  '2026-01-01T00:00:00Z\tns\troute\t3\tenvoy.filters.http.ext_proc/ns/f3' \
  '2026-01-01T00:00:00Z\tns\troute\t2\tenvoy.filters.http.ext_proc/ns/f2' \
  '2026-01-01T00:00:00Z\tns\troute\t1\tenvoy.filters.http.ext_proc/ns/f1' \
  '2026-01-01T00:00:00Z\tns\troute\t0\tenvoy.filters.http.ext_proc/ns/f0' >"$work_dir/indexes"
printf 'envoy.filters.http.ext_proc/ns/f%s\n' 0 1 2 3 4 5 6 7 8 9 10 >"$work_dir/indexes.expected"
check_order numeric-indexes "$work_dir/indexes" "$work_dir/indexes.expected"

# Repeated adjacency constraints should not create a spurious cycle.
printf '%b\n' \
  '2026-01-02T00:00:00Z\tns\tsecond\t1\tenvoy.filters.http.ext_proc/ns/b' \
  '2026-01-01T00:00:00Z\tns\tfirst\t0\tenvoy.filters.http.ext_proc/ns/a' \
  '2026-01-02T00:00:00Z\tns\tsecond\t0\tenvoy.filters.http.ext_proc/ns/a' \
  '2026-01-01T00:00:00Z\tns\tfirst\t1\tenvoy.filters.http.ext_proc/ns/b' >"$work_dir/duplicate-edges"
printf '%s\n' 'envoy.filters.http.ext_proc/ns/a' 'envoy.filters.http.ext_proc/ns/b' >"$work_dir/duplicate-edges.expected"
check_order duplicate-edges "$work_dir/duplicate-edges" "$work_dir/duplicate-edges.expected"

: >"$work_dir/empty"
check_order empty-input "$work_dir/empty" "$work_dir/empty"

printf '%b\n' \
  '2026-01-02T00:00:00Z\tns\tsecond\t1\tenvoy.filters.http.ext_proc/ns/a' \
  '2026-01-01T00:00:00Z\tns\tfirst\t0\tenvoy.filters.http.ext_proc/ns/a' \
  '2026-01-03T00:00:00Z\tns\tindependent\t0\tenvoy.filters.http.ext_proc/ns/free' \
  '2026-01-02T00:00:00Z\tns\tsecond\t0\tenvoy.filters.http.ext_proc/ns/b' \
  '2026-01-01T00:00:00Z\tns\tfirst\t1\tenvoy.filters.http.ext_proc/ns/b' >"$work_dir/cycle"
sort_rows "$work_dir/cycle"
if awk -F '\t' -f "$oracle" "$work_dir/sorted" >"$work_dir/actual" 2>"$work_dir/error"; then
  echo 'FAIL: cycle returned zero' >&2
  exit 1
fi
grep -F 'fixture route sequences contain a cycle' "$work_dir/error" >/dev/null
printf 'PASS: cycle rejected\n'

printf '%b\n' '\tns\troute\t0\tenvoy.filters.http.ext_proc/ns/a' >"$work_dir/missing-timestamp"
if awk -F '\t' -f "$oracle" "$work_dir/missing-timestamp" >"$work_dir/actual" 2>"$work_dir/error"; then
  echo 'FAIL: missing timestamp returned zero' >&2
  exit 1
fi
grep -F 'invalid route filter row' "$work_dir/error" >/dev/null
printf 'PASS: missing timestamp rejected\n'
