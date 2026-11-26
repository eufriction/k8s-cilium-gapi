# `http-ext-proc-conflict-resolution` - deterministic `ext_proc` ordering

This scenario validates listener-wide ordering for Gateway API `ExtensionRef`
filters backed by `CiliumEnvoyExtProcFilter`:

- route precedence follows creation time, then namespace and name;
- compatible routes retain their filter declaration order and share filters;
- all ext_proc filters are placed before `ext_authz`; and
- an unresolved ExtensionRef fails closed with HTTP 500.

The scenario uses several hostnames on one Gateway so all resolved filters are
combined into one listener-wide Envoy HTTP filter chain. Its `start` task stages
route creation to exercise creation-time precedence. Routes applied together
may receive different timestamps; equal timestamps are not required.

The expected CEC order uses the observed route timestamps, namespaces and names
to rank filter occurrences, then applies the compatible route ordering constraints.
The `shared-a` and `shared-b` references occur on multiple routes and are
included once. A namespace or name tie-break is exercised only when the relevant
routes have equal timestamps. Cilium's model unit tests cover those ties
independently of cluster timing.

On `ext-proc-overlap.example.test`, a newer rule reverses the older route's
`oldest-first` → `shared-a` constraint. Both references resolve. Only that
exact match should drop out: `/anything/overlap` falls through to the `/`
route in `backend-b`, while `/anything/sibling` still selects `backend-a`.
The `http-grpc-ext-proc-ordering-conflicts` scenario covers fully rejected
attachments and isolation across parents.

## Resources

| Resource                                       | Namespace               | Purpose                                      |
| ---------------------------------------------- | ----------------------- | -------------------------------------------- |
| `Gateway/ext-proc-conflict-resolution-gateway` | `gateway-system`        | HTTP listener on port 80                     |
| `HTTPRoute/00-oldest-route`                    | `backend-a`             | Older route with three ordered ext_proc refs |
| `HTTPRoute/a-tie-route`                        | `backend-a`/`backend-b` | Namespace tie-breaker routes                 |
| `HTTPRoute/b-tie-route`                        | `backend-b`             | Name tie-breaker route                       |
| `HTTPRoute/newest-route`                       | `backend-b`             | Newer route                                  |
| `HTTPRoute/auth-route`                         | `backend-a`             | ext_proc plus Gateway API ExternalAuth       |
| `HTTPRoute/partial-conflict`                   | `backend-a`             | Conflicting exact match and valid sibling    |
| `HTTPRoute/overlap-fallback`                   | `backend-b`             | Prefix fallback for the conflicting match    |
| `HTTPRoute/invalid-route`                      | `backend-a`             | Missing ext_proc reference                   |
| `CiliumEnvoyExtProcFilter/*`                   | `backend-a`/`backend-b` | Ordered filter instances                     |
| `Deployment/coraza-waf-extproc`                | `gateway-system`        | ext_proc backend                             |
| `Deployment/external-authz`                    | `auth`                  | HTTP ext_authz backend                       |
| `Pod/api`                                      | `backend-a`/`backend-b` | HTTP backends                                |

## Verification

What `verify.sh` checks:

1. The backend, Coraza WAF, and ExternalAuth workloads are Ready.
2. The Gateway and all nine HTTPRoutes report the expected attachment state.
3. Valid routes report `ResolvedRefs=True`; the missing-reference route reports
   `ResolvedRefs=False` and `BackendNotFound`.
4. The generated CEC contains one nonempty HTTP filter chain with the expected
   deduplicated `ext_proc` sequence, respecting route precedence and all
   compatible route ordering constraints.
5. Every ext_proc filter appears before the generated `ext_authz` filter in the
   listener HTTP filter chain.
6. The authenticated route reaches the backend with both WAF and auth headers.
7. The unresolved reference returns HTTP 500 instead of reaching the backend.
8. The partially invalid parent reports `Accepted=True`, `ResolvedRefs=True`,
   and `PartiallyInvalid=True/OrderingConflict`. The HTTP backends echo the
   `X-Routed-To` marker of the selected rule for both overlap and sibling requests.

## Prerequisites

This scenario requires a Cilium build with `CiliumEnvoyExtProcFilter` support
and `gatewayAPI.enableExtensionRefFilters=true`.

## Run

```sh
mise run //scenarios/06-extensions/http-ext-proc-conflict-resolution:start
```
