# OMJob end-to-end ingestion check

Renders of `charts/openmetadata` tell you the manifests are well formed. They
cannot tell you that k8s-mode pipelines **work**, and that is four separate
links:

1. the server's `K8sPipelineClient` creates an `OMJob` custom resource
2. `omjob-operator` turns that resource into a main pod and an exit-handler pod
3. the ingestion container reaches a source database
4. the metadata arrives in OpenMetadata

Each of those can break on a chart change with no render, lint or schema check
noticing. This test exercises all four against a real cluster.

```bash
# both scenarios, current kubectl context
./scripts/test-omjob-e2e.sh

# one scenario
./scripts/test-omjob-e2e.sh namespaced

# leave it standing to poke at
KEEP=1 ./scripts/test-omjob-e2e.sh namespaced
```

| variable | default | |
| --- | --- | --- |
| `CONTEXT` | current context | `kubectl` context |
| `CHART_DIR` | `charts/openmetadata` | chart under test |
| `IMAGE_TAG` | `2.1.1` | server + operator tag |
| `INGESTION_TAG` | `2.1.1.0` | `ingestion-base` tag |
| `PORT` | `18585` | local port for the API |
| `OUT` | `tests/omjob-e2e/out` | report directory |
| `KEEP` | `0` | `1` skips teardown |

Needs `kubectl`, `helm`, `python3`, `curl`, `openssl`, and a cluster you are
admin in — the two CRDs are cluster-scoped, so the test has to create and remove
them. In CI that is a `kind` cluster from `kind.yaml`.

## Scenarios

Both are asserted in **both directions**, so a change that moves the RBAC scope
either way fails here rather than passing quietly.

| scenario | `watchNamespaces` | ingestion | RBAC scope |
| --- | --- | --- | --- |
| `namespaced` | the release namespace | must succeed | **no** operator `ClusterRole` may exist |
| `clusterscoped` | `ALL` | must succeed | an operator `ClusterRole` **must** exist |

The report is a Markdown matrix plus JUnit XML in `$OUT`, with the two halves
kept apart — they fail for unrelated reasons, and one verdict per scenario would
hide which one broke.

## What it asserts, and why that shape

- **`OMJob` reaches `Succeeded` with `mainPodExitCode: 0`.** Not just that the
  resource was created.
- **Exactly 3 tables, 1 view and 18 columns land in OpenMetadata.** Exact, not a
  floor. A floor passes on a run that ingested only the system catalogs — which
  is what happens without `schemaFilterPattern`: 50 tables, 47 of them
  `pg_catalog` views. The pipeline filters to the one seeded schema so the
  numbers are deterministic.
- **The view arrives typed as a `View`**, which is a separate code path from a
  regular table.

Asserting on what landed rather than on the workflow's own verdict is deliberate:
the ingestion workflow derives "success" from record counts and step failures, so
a run can report `Success %: 100.0` while having written nothing of interest.

## Fixtures

| file | |
| --- | --- |
| `kind.yaml` | single-node cluster; nothing node-specific required |
| `deps.yaml` | Postgres (OpenMetadata backend **and** the ingestion source), OpenSearch, and the source seed job |
| `values-base.yaml` | points the chart at those, turns on `omjobOperator` and `type: k8s` |
| `values-namespaced.yaml` / `values-clusterscoped.yaml` | the one differing key per scenario |

**The source is Postgres, not MySQL or SQL Server.** A source image that needs a
licence accepted at runtime (`ACCEPT_EULA`) does not belong in this project's CI,
and the connector path under test — service definition, pipeline deploy, OMJob,
ingestion container, REST sink — is the same shape whatever the source is.
Postgres is already present as the backend, so it costs one extra database
rather than another image.

**OpenSearch's `vm.max_map_count` is raised by a privileged init container**, not
a pod `sysctls:` entry. `vm.max_map_count` is an *unsafe* sysctl, so a pod asking
for it is rejected unless the kubelet was started with
`--allowed-unsafe-sysctls`. Doing it in the pod would make the fixture depend on
node configuration and stop working on any cluster whose kubelet flags you do not
control.

## Two traps this encodes

**`airflowConfig.startDate` must be a `date-time`.** A bare date returns
`400 {"code":400,"message":"Invalid request format"}` and the server logs **no**
field-level detail — only the access log's 400. There is no way to work out which
field was wrong from the server side. What does answer it: the ingestion image
carries the exact pydantic models the server validates against, for that exact
version.

```bash
kubectl -n <ns> exec <ingestion pod> -- python -c \
  "from metadata.generated.schema.api.services.ingestionPipelines.createIngestionPipeline \
   import CreateIngestionPipelineRequest as C; print(C.model_json_schema()['required'])"
```

**The server and the operator pods both carry
`app.kubernetes.io/name=openmetadata`.** `deploy/openmetadata` therefore selects
either, and `kubectl logs` or `exec` against the operator by mistake looks like a
broken server rather than a wrong selector. The script picks the server pod by
name shape, since the operator's name contains `omjob`, which is not hex.
