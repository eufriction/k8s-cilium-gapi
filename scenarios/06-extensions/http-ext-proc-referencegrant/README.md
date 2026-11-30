# Reconciling cross-namespace `ext_proc` dependencies

The route references a Coraza WAF filter in `backend-a`. The filter's processor
Service is in `gateway-system`, so the filter needs a `ReferenceGrant` there.
The fixture starts with a grant that names the wrong Service.

| Change                                   | `ResolvedRefs`              | Gateway `/headers`          |
| ---------------------------------------- | --------------------------- | --------------------------- |
| Non-covering grant                       | `False` / `RefNotPermitted` | HTTP 500                    |
| Grant names the processor Service        | `True`                      | WAF-marked backend response |
| Filter references a missing Service port | `False` / `BackendNotFound` | HTTP 500                    |
| Restore the filter                       | `True`                      | WAF-marked backend response |
| Change only the processor Service port   | `False` / `BackendNotFound` | HTTP 500                    |
| Restore the Service port                 | `True`                      | WAF-marked backend response |
| Restore the non-covering grant           | `False` / `RefNotPermitted` | HTTP 500                    |

After each change, the verifier checks Route status, the generated route action,
and traffic. The Gateway parent remains `Accepted=True`, and the Route's UID
and generation must not change. The verifier restores pending edits on failure.
Run this scenario sequentially in the disposable Kind cluster; it patches its
deployed fixture.

Requires `CiliumEnvoyExtProcFilter` support and `gatewayAPI.enableExtensionRefFilters=true`.

```sh
mise run //scenarios/06-extensions/http-ext-proc-referencegrant:start --delete
```
