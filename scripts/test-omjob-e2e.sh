#!/usr/bin/env bash
#
# End-to-end check for k8s-mode pipelines: does an ingestion actually RUN?
#
# Rendering the chart says the manifests are well formed. It cannot say that the
# server creates an OMJob custom resource, that omjob-operator turns that into
# pods, that the connector reaches a source, or that the metadata lands. Those
# are four separate links and each of them can break on a chart change without
# any render or lint noticing.
#
# Two scenarios, asserted in both directions:
#
#   namespaced     watchNamespaces = release namespace
#                  -> ingestion succeeds AND the release creates no
#                     cluster-scoped object besides the two CRDs
#   clusterscoped  watchNamespaces = ALL
#                  -> ingestion succeeds AND the operator ClusterRole exists
#
# Usage:
#   ./scripts/test-omjob-e2e.sh                       # both scenarios
#   ./scripts/test-omjob-e2e.sh namespaced            # one
#   KEEP=1 ./scripts/test-omjob-e2e.sh namespaced     # leave it up to poke at
#
# Environment:
#   CONTEXT        kubectl context (default: current)
#   CHART_DIR      default charts/openmetadata
#   IMAGE_TAG      server + operator tag (default: 2.1.1)
#   INGESTION_TAG  ingestion-base tag  (default: 2.1.1.0)
#   PORT           local port for the API (default 18585)
#   OUT            report directory (default tests/omjob-e2e/out)
#
# IMAGE_TAG has no default taken from the chart on purpose. `omjobOperator.image.tag`
# and `image.tag` both fall back to `.Chart.AppVersion`, and an appVersion that
# has no published image tag makes every pod ImagePullBackOff - which is a real
# failure mode but not the one this test is for, so the tag is explicit here.
set -euo pipefail

CHART_DIR="${CHART_DIR:-charts/openmetadata}"
IMAGE_TAG="${IMAGE_TAG:-2.1.1}"
INGESTION_TAG="${INGESTION_TAG:-2.1.1.0}"
PORT="${PORT:-18585}"
RELEASE="${RELEASE:-openmetadata}"
KEEP="${KEEP:-0}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${OUT:-$HERE/tests/omjob-e2e/out}"
FIX="$HERE/tests/omjob-e2e"
cd "$HERE"
mkdir -p "$OUT"

KCTX=()
[ -n "${CONTEXT:-}" ] && KCTX=(--context "$CONTEXT")
k() { kubectl "${KCTX[@]}" "$@"; }

step() { printf '\n\033[1m-- %s\033[0m\n' "$*"; }
note() { printf '   %s\n' "$*"; }
RESULTS=()   # name|ingestion|rbac|detail

for t in kubectl helm python3 curl openssl; do
  command -v "$t" >/dev/null || { echo "$t missing from PATH" >&2; exit 1; }
done

# ---------------------------------------------------------------------------
# The server and the operator pods BOTH carry
# app.kubernetes.io/name=openmetadata, so `deploy/openmetadata` can select the
# operator. Exec or logs against the wrong one looks like a broken server
# rather than a wrong selector, so pick the server pod by name shape: the
# operator's name contains "omjob", which is not hex.
# ---------------------------------------------------------------------------
server_pod() { k -n "$NS" get pod -o name | grep -E "^pod/${RELEASE}-[a-f0-9]+-[a-z0-9]+$" | head -1; }

api() { # api <METHOD> <path> [body-file]
  local m=$1 p=$2 f=${3:-} tok
  tok=$(python3 -c "import json;print(json.load(open('$OUT/login.json'))['accessToken'])")
  if [ -n "$f" ]; then
    curl -sS -X "$m" "http://127.0.0.1:$PORT/api/v1$p" -H "Authorization: Bearer $tok" \
         -H 'Content-Type: application/json' --data-binary "@$f"
  else
    curl -sS -X "$m" "http://127.0.0.1:$PORT/api/v1$p" -H "Authorization: Bearer $tok"
  fi
}

teardown() {
  [ -n "${PF:-}" ] && kill "$PF" 2>/dev/null || true
  if [ "$KEEP" = 1 ]; then note "KEEP=1 - leaving $NS and the CRDs in place"; return; fi
  helm uninstall "$RELEASE" -n "$NS" --ignore-not-found >/dev/null 2>&1 || true
  k delete namespace "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  # The CRDs are cluster-scoped, so deleting the namespace does not remove them
  # and the next scenario would inherit them.
  k delete crd omjobs.pipelines.openmetadata.org cronomjobs.pipelines.openmetadata.org \
      --ignore-not-found --wait=false >/dev/null 2>&1 || true
  k delete clusterrole "$RELEASE-omjob-operator" "$RELEASE-omjob-operator-resources" \
      --ignore-not-found >/dev/null 2>&1 || true
  k delete clusterrolebinding "$RELEASE-omjob-operator" "$RELEASE-omjob-operator-resources" \
      --ignore-not-found >/dev/null 2>&1 || true
}

scenario() { # thin wrapper so teardown runs on every exit path of the body
  run_scenario "$1" || true
  teardown
}

run_scenario() {
  local name=$1 reason=""
  NS="omjob-e2e-$name"
  PF=""
  step "scenario: $name (namespace $NS)"

  k create namespace "$NS" --dry-run=client -o yaml | k apply -f - >/dev/null
  local pw; pw=$(openssl rand -hex 16)
  sed -e "s/__NS__/$NS/g" -e "s/__DB_PASSWORD__/$pw/" "$FIX/deps.yaml" | k apply -f - >/dev/null
  note "waiting for postgres and opensearch"
  k -n "$NS" rollout status deploy/postgres   --timeout=300s >/dev/null
  k -n "$NS" rollout status deploy/opensearch --timeout=600s >/dev/null
  k -n "$NS" wait --for=condition=complete --timeout=300s job/seed-source >/dev/null
  note "source database seeded"

  sed -e "s/__IMAGE_TAG__/$IMAGE_TAG/g" -e "s/__INGESTION_TAG__/$INGESTION_TAG/g" \
      "$FIX/values-base.yaml" > "$OUT/values-$name.yaml"
  sed "s/__NS__/$NS/g" "$FIX/values-$name.yaml" > "$OUT/values-$name-scenario.yaml"

  note "helm install"
  helm upgrade --install "$RELEASE" "$CHART_DIR" -n "$NS" --no-hooks \
    -f "$OUT/values-$name.yaml" -f "$OUT/values-$name-scenario.yaml" \
    --timeout 15m --wait >/dev/null

  # --- the RBAC-shape assertion, which is the half a render CAN check, kept
  # --- here so both halves fail in one place
  local cr; cr=$(k get clusterrole -o name 2>/dev/null | grep -c "$RELEASE-omjob-operator" || true)
  RBAC=FAIL
  case "$name" in
    namespaced)
      if [ "$cr" = 0 ]; then RBAC=PASS; else reason="expected 0 operator ClusterRoles, found $cr"; fi
      note "operator ClusterRoles: $cr (expected 0) -> $RBAC" ;;
    clusterscoped)
      if [ "$cr" != 0 ]; then RBAC=PASS; else reason="expected an operator ClusterRole, found none"; fi
      note "operator ClusterRoles: $cr (expected >0) -> $RBAC" ;;
  esac

  k -n "$NS" port-forward "$(server_pod)" "$PORT:8585" >/dev/null 2>&1 &
  PF=$!
  local up=0
  for _ in $(seq 1 60); do
    curl -sf "http://127.0.0.1:$PORT/api/v1/system/version" >/dev/null 2>&1 && { up=1; break; }
    sleep 2
  done
  [ "$up" = 1 ] || { RESULTS+=("$name|FAIL|$RBAC|server did not answer on :$PORT"); return 0; }

  # Provider is "basic" by default; the first admin is admin@open-metadata.org
  # with password "admin", and /users/login wants it base64-encoded.
  curl -sS -X POST "http://127.0.0.1:$PORT/api/v1/users/login" -H 'Content-Type: application/json' \
    --data-binary "{\"email\":\"admin@open-metadata.org\",\"password\":\"$(printf admin | base64)\"}" \
    > "$OUT/login.json"
  python3 -c "
import json,sys
d=json.load(open('$OUT/login.json'))
sys.exit(0 if 'accessToken' in d else 1)" || { RESULTS+=("$name|FAIL|$RBAC|admin login failed"); return 0; }

  python3 - "$OUT" "$pw" <<'PY'
import json, pathlib, sys
out, pw = pathlib.Path(sys.argv[1]), sys.argv[2]
out.joinpath('svc.json').write_text(json.dumps({
  "name": "e2e-postgres",
  "serviceType": "Postgres",
  "connection": {"config": {
      "type": "Postgres", "scheme": "postgresql+psycopg2",
      "username": "openmetadata_user",
      "authType": {"password": pw},
      "hostPort": "postgres:5432",
      "database": "salesdemo",
      "ingestAllDatabases": False}},
}))
PY
  api PUT /services/databaseServices "$OUT/svc.json" > "$OUT/svc-resp.json"
  local svcid
  svcid=$(python3 -c "
import json,sys
d=json.load(open('$OUT/svc-resp.json'))
print(d.get('id','')) if 'id' in d else sys.exit(1)") \
    || { RESULTS+=("$name|FAIL|$RBAC|could not create databaseService"); return 0; }
  note "databaseService e2e-postgres"

  # airflowConfig.startDate must be a date-time. A bare date returns
  # 400 {"code":400,"message":"Invalid request format"} and the server logs no
  # field-level detail, so this is easy to get wrong and hard to diagnose.
  cat > "$OUT/pipe.json" <<JSON
{ "name": "e2e-postgres_metadata",
  "pipelineType": "metadata",
  "service": { "id": "$svcid", "type": "databaseService" },
  "sourceConfig": { "config": { "type": "DatabaseMetadata",
      "includeViews": true, "includeTables": true, "markDeletedTables": false,
      "schemaFilterPattern": { "includes": ["^sales$"] } } },
  "airflowConfig": { "startDate": "$(date -u +%Y-%m-%dT00:00:00.000Z)", "retries": 0 } }
JSON
  api POST /services/ingestionPipelines "$OUT/pipe.json" > "$OUT/pipe-resp.json"
  local pid
  pid=$(python3 -c "
import json,sys
d=json.load(open('$OUT/pipe-resp.json'))
print(d.get('id','')) if 'id' in d else sys.exit(1)") \
    || { RESULTS+=("$name|FAIL|$RBAC|could not create ingestionPipeline: $(head -c 200 "$OUT/pipe-resp.json")"); return 0; }
  note "ingestionPipeline created"

  api GET /services/ingestionPipelines/status > "$OUT/psc-$name.json"
  note "pipeline client: $(python3 -c "
import json;d=json.load(open('$OUT/psc-$name.json'));print(d.get('code'), d.get('platform'))")"

  api POST "/services/ingestionPipelines/deploy/$pid" > "$OUT/deploy-$name.json"
  api POST "/services/ingestionPipelines/trigger/$pid" > "$OUT/trigger-$name.json"
  note "triggered"

  local phase=""
  for _ in $(seq 1 120); do
    phase=$(k -n "$NS" get omjobs -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)
    case "$phase" in Succeeded|Failed) break;; esac
    sleep 5
  done
  k -n "$NS" get omjobs -o yaml > "$OUT/omjob-$name.yaml" 2>/dev/null || true
  local exitcode
  exitcode=$(k -n "$NS" get omjobs -o jsonpath='{.items[0].status.mainPodExitCode}' 2>/dev/null || true)
  note "OMJob phase=$phase mainPodExitCode=${exitcode:-none}"
  local mainpod
  mainpod=$(k -n "$NS" get omjobs -o jsonpath='{.items[0].status.mainPodName}' 2>/dev/null || true)
  [ -n "$mainpod" ] && k -n "$NS" logs "$mainpod" > "$OUT/ingestion-$name.log" 2>&1 || true

  if [ "$phase" != Succeeded ]; then
    RESULTS+=("$name|FAIL|$RBAC|OMJob ended as ${phase:-<none>}")
    return 0
  fi

  # The workflow reports "success" from record counts, so assert on what landed
  # rather than on the exit code alone.
  api GET "/tables?service=e2e-postgres&limit=50&fields=columns" > "$OUT/tables-$name.json"
  local summary
  # The seed is exactly 3 tables + 1 view, 18 columns in total
  # (customer 4, product 5, order_line 5, v_order_summary 4), and the pipeline
  # filters to that one schema - so the expected numbers are exact rather than a
  # floor. A floor passes on a run that ingested the system catalogs and nothing
  # else, which is what happens without schemaFilterPattern: 50 tables, 47 of
  # them pg_catalog views.
  summary=$(python3 -c "
import json,sys
d=json.load(open('$OUT/tables-$name.json'))
rows=d.get('data',[])
views=[t for t in rows if t.get('tableType')=='View']
regular=[t for t in rows if t.get('tableType')=='Regular']
cols=sum(len(t.get('columns',[])) for t in rows)
names=sorted(t['name'] for t in rows)
print('%d tables (%d regular, %d view), %d columns: %s' % (len(rows), len(regular), len(views), cols, ','.join(names)))
sys.exit(0 if (len(regular), len(views), cols) == (3, 1, 18) else 1)") \
    || { RESULTS+=("$name|FAIL|$RBAC|metadata did not land: $(python3 -c "
import json;print(len(json.load(open('$OUT/tables-$name.json')).get('data',[])))") tables"); return 0; }
  note "in OpenMetadata: $summary"

  RESULTS+=("$name|PASS|$RBAC|${reason:-$summary}")
}

if [ "$#" -gt 0 ]; then SCENARIOS=("$@"); else SCENARIOS=(namespaced clusterscoped); fi
for s in "${SCENARIOS[@]}"; do
  case "$s" in
    namespaced|clusterscoped) scenario "$s" ;;
    *) echo "unknown scenario: $s" >&2; exit 1 ;;
  esac
done

# --- report ----------------------------------------------------------------
fail=0
{
  echo "| scenario | ingestion ran | RBAC scope | detail |"
  echo "| --- | --- | --- | --- |"
  for r in "${RESULTS[@]}"; do
    IFS='|' read -r n v rb d <<< "$r"
    echo "| \`$n\` | $v | $rb | $d |"
    { [ "$v" = PASS ] && [ "$rb" = PASS ]; } || fail=1
  done
} > "$OUT/report.md"

{
  echo '<?xml version="1.0" encoding="UTF-8"?>'
  echo "<testsuite name=\"omjob-e2e\" tests=\"$(( ${#RESULTS[@]} * 2 ))\">"
  for r in "${RESULTS[@]}"; do
    IFS='|' read -r n v rb d <<< "$r"
    for half in "ingestion:$v" "rbac-scope:$rb"; do
      if [ "${half#*:}" = PASS ]; then
        echo "  <testcase classname=\"omjob-e2e.$n\" name=\"${half%%:*}\"/>"
      else
        echo "  <testcase classname=\"omjob-e2e.$n\" name=\"${half%%:*}\"><failure message=\"$d\"/></testcase>"
      fi
    done
  done
  echo "</testsuite>"
} > "$OUT/report.xml"

cat "$OUT/report.md"
echo
if [ "$fail" = 0 ]; then echo "overall: PASS"; else echo "overall: FAIL" >&2; fi
exit "$fail"
