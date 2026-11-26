# Input rows are sorted by route precedence and filter index. The fixture has
# compatible route sequences, so every adjacency constraint can be accepted.
BEGIN { FS = "\t" }

{
  if (NF != 5 || $1 == "" || $2 == "" || $3 == "" || $4 == "" || $5 == "") {
    print "FAIL: invalid route filter row" > "/dev/stderr"
    invalid = 1
    exit 1
  }
  if (!($5 in filter_id)) {
    filter_id[$5] = ++count
    filter_name[count] = $5
  }
  current = filter_id[$5]
  route = $2 SUBSEP $3
  if (route == previous_route && current != previous) {
    edge = previous SUBSEP current
    if (!(edge in edges)) {
      edges[edge] = 1
      indegree[current]++
    }
  }
  previous_route = route
  previous = current
}

END {
  if (invalid) exit 1
  for (i = 1; i <= count; i++) {
    next_filter = 0
    for (j = 1; j <= count; j++) {
      if (!emitted[j] && indegree[j] == 0) {
        next_filter = j
        break
      }
    }
    if (!next_filter) {
      print "FAIL: fixture route sequences contain a cycle" > "/dev/stderr"
      exit 1
    }
    print filter_name[next_filter]
    emitted[next_filter] = 1
    for (j = 1; j <= count; j++) {
      if ((next_filter SUBSEP j) in edges) indegree[j]--
    }
  }
}
