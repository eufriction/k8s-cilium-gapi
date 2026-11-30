# `gamma-ext-proc-unsupported` - mixed gateway and service parents

One `HTTPRoute` attaches to a Gateway and a GAMMA Service in `ext-proc-gamma`.
Both rules forward to the same HTTP backend, but only `/headers` references the
Coraza WAF using `CiliumEnvoyExtProcFilter`. `/get` is an unfiltered sibling.

The verifier checks that:

- The Gateway parent reports `Accepted=True` and `ResolvedRefs=True`. A request
  to `/headers` through the Gateway reaches the backend with the WAF marker.
- The Service parent reports `Accepted=True` and `ResolvedRefs=False` with
  reason `InvalidKind` for the same Route generation. A request to `/headers`
  through the Service from a pod fails closed with HTTP 500.
- A request to `/get` through that Service still reaches the backend, without
  a WAF marker. The source Service has no selector, so the probe cannot bypass
  GAMMA by falling back to a pod selected by the Service.

This scenario requires `CiliumEnvoyExtProcFilter` support and
`gatewayAPI.enableExtensionRefFilters=true`. It uses its own namespace and
workloads in both standalone and shared-fixture runs.

```sh
mise run //scenarios/06-extensions/gamma-ext-proc-unsupported:start --delete
```
