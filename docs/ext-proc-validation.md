# Validate a Cilium ext_proc branch in Kind

Use the [branch profile](../README.md#branch-builds) and a clean Cilium checkout
with the agent, operator, and chart from the same source. The commands below
use the repository's disposable hostNetwork cluster, `kind-k8s-cilium-gapi`.
Do not reuse a cluster for the cold-start check or delete a CRD to make it cold.

## Start cold and record the build

Run in a dedicated Bash shell from this repository. If the named Kind cluster
is in use, stop before creating it. Use a separate kubeconfig so the scenario
tasks cannot accidentally deploy to another cluster.

```sh
set -euo pipefail
run_dir=$(mktemp -d)
export KUBECONFIG="$run_dir/kubeconfig"
context=kind-k8s-cilium-gapi
crd=ciliumenvoyextprocfilters.cilium.io
printf 'Validation artifacts: %s\n' "$run_dir"

test -z "$(git -C ../cilium status --porcelain)"
git -C ../cilium rev-parse HEAD | tee "$run_dir/cilium-source-sha.txt"
mise run kind:start
make -C ../cilium KIND_CLUSTER_NAME=k8s-cilium-gapi kind-image-agent kind-image-operator

docker image inspect --format '{{json .RepoTags}} {{.Id}} {{json .RepoDigests}}' \
  localhost:5000/cilium/cilium-dev:local localhost:5000/cilium/operator-generic:local \
  | tee "$run_dir/built-images.txt"

existing_crd=$(kubectl --context "$context" get crd "$crd" --ignore-not-found -o name)
test -z "$existing_crd"
```

Install with **one** of the commands below. Repeat the cold-start setup in a new
cluster for the other setting. The install task loads the local images and
installs the upstream Gateway API CRDs. The Cilium operator installs the filter
CRD whether or not ExtensionRef handling is enabled.

```sh
mise run cilium:install                                  # ExtensionRef enabled
# mise run cilium:install --disable-extension-ref-filters  # ExtensionRef disabled
```

```sh
kubectl --context "$context" wait --for=create "crd/$crd" --timeout=120s
kubectl --context "$context" wait --for=condition=Established "crd/$crd" --timeout=120s
kubectl --context "$context" -n kube-system rollout status deployment/cilium-operator --timeout=120s
mise run cluster:verify

kubectl --context "$context" -n kube-system get configmap cilium-config \
  -o go-template='{{index .data "enable-gateway-api-extension-ref-filters"}}{{"\n"}}' \
  | tee "$run_dir/extension-ref-enabled.txt"
kubectl --context "$context" -n kube-system get pods -o json |
  jq -r '
    .items[] | select(.metadata.deletionTimestamp == null) | .metadata.name as $pod
    | .status.containerStatuses[]? | select(.state.running != null)
    | select(.name == "cilium-agent" or .name == "cilium-operator" or .name == "cilium-envoy")
    | [$pod, .name, .image, .imageID] | @tsv
  ' | tee "$run_dir/running-images.tsv"
```

Check that the recorded flag matches the requested mode and that the agent and
operator rows have image IDs. Keep the source SHA and both image lists with the
scenario logs. A `:local` tag alone does not identify a running build.

## Verify the enabled and disabled paths

With ExtensionRef enabled, run these in order. The first two cases verify that
the freshly started controller can use the filter CRD, then check dependency
updates and the CORS preflight. Keep the GAMMA and shared-backend results with
the same build record.

```sh
(
  mise run //scenarios/06-extensions/http-ext-proc-referencegrant:start --delete
  mise run //scenarios/06-extensions/http-ext-proc-ext-auth:start --delete
  mise run //scenarios/06-extensions/http-ext-proc-shared-backend:start --delete
  mise run //scenarios/06-extensions/http-ext-proc-conflict-resolution:start --delete
  mise run //scenarios/06-extensions/gamma-ext-proc-unsupported:start --delete
) 2>&1 | tee "$run_dir/focused-enabled.log"
```

With ExtensionRef disabled, run only the flag-off check. The same valid filter
and its backend still exist, but the Gateway parent reports `InvalidKind`,
`/protected` returns HTTP 500, and `/public` still forwards.

```sh
EXPECT_EXT_PROC_DISABLED=true \
  mise run //scenarios/06-extensions/http-ext-proc-ext-auth:start --delete \
  2>&1 | tee "$run_dir/focused-disabled.log"
```

Run the full suite only on the enabled cluster. When you finish using the
named disposable cluster, delete it with `mise run cluster:delete` and keep the
validation artifacts.
