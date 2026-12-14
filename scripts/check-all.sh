#!/usr/bin/env bash
#
# One run that says whether everything is in order, ending in a pass/fail
# table. Runs, in this order:
#
#   cluster  every pod in the namespace is Ready (or a finished Job)
#   verify   scripts/verify.sh - the deployed stack, through the ingress
#   pytest   the platform's whole test suite, as CI runs it: Postgres, a real
#            Elasticsearch and MinIO in throwaway containers, the integration
#            tests required, and the 100% coverage gate
#   stress   scripts/seed.sh, then scripts/stress-upload.sh (needs agari-datagen)
#   uat      the frontend's Playwright UAT suite against the local stack
#
#   scripts/check-all.sh                     everything (~10-15 minutes)
#   scripts/check-all.sh --skip uat          everything but the UAT suite
#   scripts/check-all.sh --only cluster,verify,pytest
#   scripts/check-all.sh --fail-fast         stop at the first failed phase
#   scripts/check-all.sh --only stress --stress heavy
#
# Options:
#   --only LIST      run only these phases (comma separated)
#   --skip LIST      leave these phases out (comma separated)
#   --fail-fast      stop at the first phase that fails (default: run them all)
#   --stress LEVEL   quick (1 x 100 rows, 2 FASTA files: a smoke test),
#                    standard (2 x 2000 rows, 20 files each - the default) or
#                    heavy (4 x 5000 rows, 40 files each: ~640 MB of FASTA,
#                    the worker queue and its memory limit under real load)
#   --stress-rows N, --stress-spread S, --stress-parallel P
#                    override the level's rows, FASTA files and parallel runs
#   --stress-schema STEM  pathogen schema for the stress upload (default cholera)
#   --datagen DIR    agari-datagen checkout (default: next to agari-stack)
#   --uat-headed     run the UAT suite headed (default: headless when the
#                    config pins channel 'chromium', headed otherwise)
#
# The checkouts are expected side by side: agari-platform, agari-frontend and
# agari-datagen next to agari-stack (override with PLATFORM_DIR, FRONTEND_DIR).
# Each phase's output goes to its own log under build/check-all/<time>/; the
# table at the end names it. Exit code 0 means every phase that ran passed.
#
# The test containers (agari-check-pg, -es, -minio) are removed when the pytest
# phase ends, whatever happens, so their memory is free before the UAT suite.
# Elasticsearch is capped at a 512 MB heap - uncapped it takes half the RAM.
#
# Mind the sign-in rate limit (10 links per account per hour): two UAT runs
# within the hour can trip it.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/_common.sh
. "${SCRIPT_DIR}/_common.sh"

WORKSPACE_DIR="$(cd "${ROOT_DIR}/.." && pwd)"
PLATFORM_DIR="${PLATFORM_DIR:-${WORKSPACE_DIR}/agari-platform}"
FRONTEND_DIR="${FRONTEND_DIR:-${WORKSPACE_DIR}/agari-frontend}"
DATAGEN_DIR="${WORKSPACE_DIR}/agari-datagen"

ALL_PHASES="cluster verify pytest stress uat"
ONLY=""
SKIP=""
FAIL_FAST=0
STRESS_LEVEL=standard
STRESS_ROWS=""
STRESS_SPREAD=""
STRESS_PARALLEL=""
STRESS_SCHEMA=cholera
UAT_HEADED=""

while [ $# -gt 0 ]; do
  case "$1" in
    --only) ONLY="${2//,/ }"; shift 2 ;;
    --skip) SKIP="${2//,/ }"; shift 2 ;;
    --fail-fast) FAIL_FAST=1; shift ;;
    --stress) STRESS_LEVEL="$2"; shift 2 ;;
    --stress-rows) STRESS_ROWS="$2"; shift 2 ;;
    --stress-spread) STRESS_SPREAD="$2"; shift 2 ;;
    --stress-parallel) STRESS_PARALLEL="$2"; shift 2 ;;
    --stress-schema) STRESS_SCHEMA="$2"; shift 2 ;;
    --datagen) DATAGEN_DIR="$2"; shift 2 ;;
    --uat-headed) UAT_HEADED=1; shift ;;
    -h|--help) script_help "$0"; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

case "${STRESS_LEVEL}" in
  quick) set -- 100 2 1 ;;
  standard) set -- 2000 20 2 ;;
  heavy) set -- 5000 40 4 ;;
  *) die "unknown stress level: ${STRESS_LEVEL} (quick, standard or heavy)" ;;
esac
STRESS_ROWS="${STRESS_ROWS:-$1}"
STRESS_SPREAD="${STRESS_SPREAD:-$2}"
STRESS_PARALLEL="${STRESS_PARALLEL:-$3}"

for p in ${ONLY} ${SKIP}; do
  case " ${ALL_PHASES} " in
    *" ${p} "*) ;;
    *) die "unknown phase: ${p} (phases: ${ALL_PHASES})" ;;
  esac
done

wanted() {
  local p="$1"
  if [ -n "${ONLY}" ]; then
    case " ${ONLY} " in *" ${p} "*) ;; *) return 1 ;; esac
  fi
  case " ${SKIP} " in *" ${p} "*) return 1 ;; esac
  return 0
}

need kubectl
need curl
k3d_env

LOG_DIR="${ROOT_DIR}/build/check-all/$(date +%Y%m%d-%H%M%S)-$$"
mkdir -p "${LOG_DIR}"

RESULTS=()    # "phase|PASS/FAIL/SKIP|seconds|note"
ANY_FAILED=0
ANY_SKIPPED=0

# Runs one phase function, its output both on screen and in its log.
run_phase() {
  local name="$1" fn="$2" log="${LOG_DIR}/$1.log" start rc note
  if ! wanted "${name}"; then
    return 0
  fi
  if [ "${FAIL_FAST}" = 1 ] && [ "${ANY_FAILED}" = 1 ]; then
    RESULTS+=("${name}|SKIP|0|not run: an earlier phase failed")
    ANY_SKIPPED=1
    return 0
  fi
  say "phase: ${name}   (log: ${log})"
  start=$(date +%s)
  set +e
  ( set -euo pipefail; "${fn}" ) 2>&1 | tee "${log}"
  rc=${PIPESTATUS[0]}
  set -e
  note="$(cat "${LOG_DIR}/.note" 2>/dev/null || true)"
  rm -f "${LOG_DIR}/.note"
  if [ "${rc}" = 0 ]; then
    RESULTS+=("${name}|PASS|$(( $(date +%s) - start ))|${note}")
  elif [ "${rc}" = 77 ]; then
    RESULTS+=("${name}|SKIP|$(( $(date +%s) - start ))|${note}")
    ANY_SKIPPED=1
  else
    RESULTS+=("${name}|FAIL|$(( $(date +%s) - start ))|${note:-see ${log}}")
    ANY_FAILED=1
  fi
}

# A phase leaves a one-line note for the table with this.
note() { printf '%s' "$*" >"${LOG_DIR}/.note"; }

# --- cluster ---------------------------------------------------------------

phase_cluster() {
  cluster_exists || { note "cluster ${CLUSTER_NAME} does not exist (scripts/cluster-up.sh)"; return 1; }
  kubectl -n "${NAMESPACE}" get pods
  # One line per pod: name, phase, and "true" for each ready container.
  local bad
  bad="$(kubectl -n "${NAMESPACE}" get pods -o \
    jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.phase}{" "}{range .status.containerStatuses[*]}{.ready}{","}{end}{"\n"}{end}' |
    awk '$2 == "Succeeded" { next }
         $2 != "Running" || $3 ~ /false/ { print $1 " (" $2 ")" }')"
  # A Job pod that failed (the maintenance job while Postgres was still
  # starting after a reboot, say) is history, not a broken stack: warn only.
  local failed_jobs
  failed_jobs="$(echo "${bad}" | grep -E '\(Failed\)$' || true)"
  bad="$(echo "${bad}" | grep -vE '\(Failed\)$' || true)"
  if [ -n "${failed_jobs}" ]; then
    warn "finished pods that failed (check they were retried): $(echo "${failed_jobs}" | tr '\n' ' ')"
  fi
  if [ -n "${bad}" ]; then
    echo "not ready:"
    echo "${bad}"
    note "not ready: $(echo "${bad}" | tr '\n' ' ')"
    return 1
  fi
  note "$(kubectl -n "${NAMESPACE}" get pods --no-headers | wc -l | tr -d ' ') pods, all ready"
}

# --- verify ----------------------------------------------------------------

phase_verify() {
  local rc=0
  "${SCRIPT_DIR}/verify.sh" | tee "${LOG_DIR}/.verify" || rc=$?
  note "$(tail -n 1 "${LOG_DIR}/.verify")"
  rm -f "${LOG_DIR}/.verify"
  return "${rc}"
}

# --- pytest ----------------------------------------------------------------

PG_PORT="${CHECK_PG_PORT:-55432}"
ES_PORT="${CHECK_ES_PORT:-59200}"
S3_PORT="${CHECK_S3_PORT:-59000}"
TEST_CONTAINERS="agari-check-pg agari-check-es agari-check-minio"

remove_test_containers() {
  # shellcheck disable=SC2086
  podman rm -f ${TEST_CONTAINERS} >/dev/null 2>&1 || true
}

wait_for() {
  local what="$1" tries="$2"
  shift 2
  local _
  for _ in $(seq 1 "${tries}"); do
    if "$@" >/dev/null 2>&1; then
      echo "${what} is up"
      return 0
    fi
    sleep 2
  done
  echo "${what} did not come up"
  return 1
}

phase_pytest() {
  need podman
  need uv
  [ -d "${PLATFORM_DIR}" ] || { note "no platform checkout at ${PLATFORM_DIR}"; return 1; }
  trap remove_test_containers EXIT
  remove_test_containers

  # The same images and settings as the platform's CI services.
  podman run -d --name agari-check-pg -p "127.0.0.1:${PG_PORT}:5432" \
    -e POSTGRES_USER=agari -e POSTGRES_PASSWORD=agari -e POSTGRES_DB=agari \
    docker.io/library/postgres:17-alpine >/dev/null
  podman run -d --name agari-check-es -p "127.0.0.1:${ES_PORT}:9200" \
    -e discovery.type=single-node -e xpack.security.enabled=false \
    -e ES_JAVA_OPTS="-Xms512m -Xmx512m" --memory 1g \
    docker.elastic.co/elasticsearch/elasticsearch:7.17.15 >/dev/null
  podman run -d --name agari-check-minio -p "127.0.0.1:${S3_PORT}:9000" \
    -e MINIO_ROOT_USER=agari -e MINIO_ROOT_PASSWORD=agari-secret \
    docker.io/bitnamilegacy/minio:2025.5.24-debian-12-r5 >/dev/null

  wait_for postgres 60 podman exec agari-check-pg pg_isready -U agari
  wait_for elasticsearch 90 curl -fsS "http://127.0.0.1:${ES_PORT}/_cluster/health?wait_for_status=yellow&timeout=2s"
  wait_for minio 60 curl -fsS "http://127.0.0.1:${S3_PORT}/minio/health/live"

  cd "${PLATFORM_DIR}"
  uv sync --frozen
  local rc=0
  AGARI_TEST_DATABASE_URL="postgres://agari:agari@127.0.0.1:${PG_PORT}/agari" \
  AGARI_TEST_ELASTICSEARCH_URL="http://127.0.0.1:${ES_PORT}" \
  AGARI_TEST_S3_ENDPOINT="http://127.0.0.1:${S3_PORT}" \
  AGARI_TEST_S3_ACCESS_KEY=agari \
  AGARI_TEST_S3_SECRET_KEY=agari-secret \
  AGARI_REQUIRE_INTEGRATION=1 \
    uv run pytest -v -p no:cacheprovider --cov --cov-report=term \
    | tee "${LOG_DIR}/.pytest" || rc=$?
  local summary cover
  summary="$(grep -E '^[0-9]+ (passed|failed)|[0-9]+ passed' "${LOG_DIR}/.pytest" | tail -n 1 | sed 's/=//g; s/^ *//')"
  cover="$(awk '/^TOTAL/ { print $NF }' "${LOG_DIR}/.pytest" | tail -n 1)"
  rm -f "${LOG_DIR}/.pytest"
  note "${summary:-no summary}${cover:+, coverage ${cover}}"
  return "${rc}"
}

# --- stress ----------------------------------------------------------------

# Total container restarts of the worker pods.
worker_restarts() {
  kubectl -n "${NAMESPACE}" get pods -o \
    jsonpath='{range .items[*]}{.metadata.name}{" "}{range .status.containerStatuses[*]}{.restartCount}{" "}{end}{"\n"}{end}' |
    awk '$1 ~ /worker/ { for (i = 2; i <= NF; i++) n += $i } END { print n + 0 }'
}

phase_stress() {
  if [ ! -d "${DATAGEN_DIR}" ]; then
    echo "no agari-datagen checkout at ${DATAGEN_DIR} - skipping (--datagen DIR)"
    note "skipped: no agari-datagen at ${DATAGEN_DIR}"
    return 77
  fi
  "${SCRIPT_DIR}/seed.sh"
  local rc=0 wall restarts_before restarts_after
  restarts_before="$(worker_restarts)"
  "${SCRIPT_DIR}/stress-upload.sh" --rows "${STRESS_ROWS}" --spread "${STRESS_SPREAD}" \
    --parallel "${STRESS_PARALLEL}" --schema "${STRESS_SCHEMA}" --datagen "${DATAGEN_DIR}" \
    | tee "${LOG_DIR}/.stress" || rc=$?
  wall="$(sed -n 's/.*wall time \([0-9.]*\)s.*/\1/p' "${LOG_DIR}/.stress" | tail -n 1)"
  rm -f "${LOG_DIR}/.stress"
  # Every row validating is not enough if the worker was OOM-killed and
  # recovered on the way: a restart under load fails the phase too.
  restarts_after="$(worker_restarts)"
  kubectl -n "${NAMESPACE}" top pod 2>/dev/null || true
  local what="${STRESS_LEVEL}: ${STRESS_PARALLEL} x ${STRESS_ROWS} rows, ${STRESS_SPREAD} FASTA each"
  if [ "${restarts_after}" != "${restarts_before}" ]; then
    echo "worker restarts went from ${restarts_before} to ${restarts_after} during the run"
    note "${what}; the worker restarted during the run (OOM?) - kubectl -n ${NAMESPACE} describe pod"
    return 1
  fi
  if [ "${rc}" != 0 ]; then
    note "${what}; not every row validated - see the log"
    return "${rc}"
  fi
  note "${what}; all validated in ${wall:-?}s, no worker restarts"
}

# --- uat -------------------------------------------------------------------

phase_uat() {
  need yarn
  local site="${FRONTEND_DIR}/website"
  [ -d "${site}" ] || { note "no frontend checkout at ${site}"; return 1; }
  cd "${site}"
  [ -d node_modules ] || yarn install --frozen-lockfile

  # Playwright's bundled headless shell renders blank pages on some distros
  # (Fedora gets the ubuntu20.04 fallback build); channel 'chromium' avoids it.
  local args=()
  if [ -n "${UAT_HEADED}" ] || ! grep -q "channel: *'chromium'" playwright.uat.config.ts; then
    echo "running headed (the config does not pin channel 'chromium', or --uat-headed)"
    args+=(--headed)
  fi
  local rc=0
  yarn test:uat "${args[@]}" | tee "${LOG_DIR}/.uat" || rc=$?
  note "$(grep -E '^ *[0-9]+ (passed|failed|flaky|skipped|did not run)' "${LOG_DIR}/.uat" | sed 's/^ *//' | paste -sd ' ' -)"
  rm -f "${LOG_DIR}/.uat"
  return "${rc}"
}

# --- run -------------------------------------------------------------------

STARTED=$(date +%s)
run_phase cluster phase_cluster
run_phase verify phase_verify
run_phase pytest phase_pytest
run_phase stress phase_stress
run_phase uat phase_uat

printf '\n\033[1m%-8s  %-6s  %7s  %s\033[0m\n' phase result time note
for r in "${RESULTS[@]}"; do
  IFS='|' read -r name result secs note <<<"${r}"
  case "${result}" in
    PASS) colour=32 ;;
    FAIL) colour=31 ;;
    *) colour=33 ;;
  esac
  printf '%-8s  \033[%sm%-6s\033[0m  %4dm%02ds  %s\n' \
    "${name}" "${colour}" "${result}" $((secs / 60)) $((secs % 60)) "${note}"
done
total=$(( $(date +%s) - STARTED ))
printf '\ntotal %dm%02ds, logs in %s\n' $((total / 60)) $((total % 60)) "${LOG_DIR}"

if [ "${ANY_FAILED}" = 1 ]; then
  printf '\033[31mSOMETHING FAILED\033[0m\n'
  exit 1
elif [ "${ANY_SKIPPED}" = 1 ]; then
  printf '\033[33mall phases that ran passed, but some were skipped\033[0m\n'
else
  printf '\033[32mEVERYTHING PASSED\033[0m\n'
fi
