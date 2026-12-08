#!/usr/bin/env bash
#
# Pushes realistic generated submissions through the real API and checks the
# result: create -> upload TSV + FASTA -> validate -> wait for the worker.
#
#   scripts/stress-upload.sh                        one cholera run, 100 rows
#   scripts/stress-upload.sh --rows 2000 --spread 40   2000 rows over 40 genomes
#   scripts/stress-upload.sh --parallel 4           four submissions at once
#   scripts/stress-upload.sh --schema mpox
#
# The data comes from agari-datagen (generate_dummy_tsv.py): realistic rows
# for the pathogen's schema, and real bacterial assemblies (~4 MB, ~56 contigs
# each) as the FASTA files, one contig per row.
#
# Options:
#   --rows N         rows (isolates) per submission (default 100)
#   --spread S       FASTA files per submission, ~4 MB each (default 5)
#   --parallel P     submissions run at the same time (default 1)
#   --schema STEM    cholera, ecoli, klebsiella, malariaHuman, malariaVector,
#                    mpox or sarscov (default cholera)
#   --datagen DIR    agari-datagen checkout (default: next to agari-stack)
#   --user EMAIL     who uploads (default system-admin@agari.localhost)
#   --timeout S      seconds to wait for the worker per run (default 1800)
#   --unsplit        validate with split_on_fasta_headers=false
#
# Every row must validate. Needs the seeded projects and accounts
# (scripts/seed.sh). Watch the worker while it runs:  kubectl -n agari top pod
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/_common.sh
. "${SCRIPT_DIR}/_common.sh"

ROWS=100
SPREAD=5
PARALLEL=1
SCHEMA=cholera
DATAGEN=""
USER_EMAIL="system-admin@agari.localhost"
TIMEOUT=1800
SPLIT=true
while [ $# -gt 0 ]; do
  case "$1" in
    --rows) ROWS="$2"; shift 2 ;;
    --spread) SPREAD="$2"; shift 2 ;;
    --parallel) PARALLEL="$2"; shift 2 ;;
    --schema) SCHEMA="$2"; shift 2 ;;
    --datagen) DATAGEN="$2"; shift 2 ;;
    --user) USER_EMAIL="$2"; shift 2 ;;
    --timeout) TIMEOUT="$2"; shift 2 ;;
    --unsplit) SPLIT=false; shift ;;
    -h|--help) script_help "$0"; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

need curl
need jq
need python3
need unzip
k3d_env
cluster_exists || die "cluster ${CLUSTER_NAME} does not exist (run scripts/cluster-up.sh)"

case "${SCHEMA}" in
  cholera) PATHOGEN="Cholera" ;;
  ecoli) PATHOGEN="Escherichia coli" ;;
  klebsiella) PATHOGEN="Klebsiella pneumoniae" ;;
  malariaHuman) PATHOGEN="Malaria (human)" ;;
  malariaVector) PATHOGEN="Malaria (vector)" ;;
  mpox) PATHOGEN="Mpox" ;;
  sarscov) PATHOGEN="COVID-19" ;;
  *) die "unknown schema: ${SCHEMA}" ;;
esac
DATAGEN="${DATAGEN:-$(cd "${ROOT_DIR}/.." && pwd)/agari-datagen}"
[ -f "${DATAGEN}/generate_dummy_tsv.py" ] \
  || die "no agari-datagen at ${DATAGEN} (clone it next to agari-stack, or pass --datagen)"

API_HOST="${AGARI_API_HOST:-api.agari.localhost}"
BASE="http://127.0.0.1:${HTTP_PORT}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

say "signing in as ${USER_EMAIL}"
TOKEN="$("${SCRIPT_DIR}/token.sh" "${USER_EMAIL}")" \
  || die "no token for ${USER_EMAIL} - did you run scripts/seed.sh?"

api() { # api METHOD PATH [curl args...]
  local method="$1" path="$2"
  shift 2
  curl -sS --fail-with-body -X "${method}" -H "Host: ${API_HOST}" \
    -H "Authorization: Bearer ${TOKEN}" "$@" "${BASE}${path}"
}

PROJECT="$(api GET '/projects/?limit=100' |
  jq -r --arg p "${PATHOGEN}" '[.projects[] | select(.pathogen_name == $p)][0].id // ""')"
[ -n "${PROJECT}" ] || die "no project for pathogen '${PATHOGEN}' visible to ${USER_EMAIL}"
say "project ${PROJECT} (${PATHOGEN}); ${PARALLEL} x ${ROWS} rows over ${SPREAD} FASTA file(s)"

now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN { printf "%.1f", b - a }'; }

# One submission, start to finish. Prints one result line (tab separated).
run_one() {
  local n="$1" dir="${WORK}/run-${n}" t0 t sub status out
  mkdir -p "${dir}"

  (cd "${DATAGEN}" && python3 generate_dummy_tsv.py "${SCHEMA}.json" "${ROWS}" \
    "${dir}/data.zip" --spread "${SPREAD}" --tsv-name "load-${n}.tsv") >"${dir}/datagen.log"
  unzip -q "${dir}/data.zip" -d "${dir}/files"

  sub="$(api POST "/projects/${PROJECT}/submissions2" -H 'Content-Type: application/json' \
    -d "$(jq -cn --arg n "load test ${SCHEMA} ${n} $(date +%H:%M:%S)" '{submission_name: $n}')" |
    jq -r .submission.id)"

  t0="$(now)"
  local file
  for file in "${dir}"/files/*; do
    api POST "/projects/${PROJECT}/submissions/${sub}/upload2" -F "file=@${file}" >/dev/null
  done
  local upload_s; upload_s="$(since "${t0}")"

  t="$(now)"
  api POST "/projects/${PROJECT}/submissions/${sub}/validate2" \
    -H 'Content-Type: application/json' -d "{\"split_on_fasta_headers\": ${SPLIT}}" >/dev/null
  local validate_s; validate_s="$(since "${t}")"

  t="$(now)"
  status=validating
  while [ "${status}" = validating ]; do
    if awk -v s="$(since "${t}")" -v m="${TIMEOUT}" 'BEGIN { exit !(s > m) }'; then
      status=TIMEOUT
      break
    fi
    sleep 2
    status="$(api GET "/projects/${PROJECT}/submissions2/${sub}" | jq -r .submission.status)"
  done
  local worker_s; worker_s="$(since "${t}")"

  out="$(api GET "/projects/${PROJECT}/submissions/${sub}/isolates")"
  local valid errors first verdict=PASS
  valid="$(jq '[.isolates[] | select(.status == "validated")] | length' <<<"${out}")"
  errors="$(jq '[.isolates[] | select(.status == "error")] | length' <<<"${out}")"
  first="$(jq -r '[.isolates[] | select(.status == "error")
      | (.error // [] | if type == "array" then .[0].message // empty else tostring end),
        (.seq_error // {} | .seq_error // empty)][0] // ""' <<<"${out}")"
  if [ "${status}" != validated ] || [ "${valid}" != "${ROWS}" ]; then
    verdict=FAIL
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${verdict}" "${n}" "${sub}" "${status}" \
    "${valid}" "${errors}" "${upload_s}" "${validate_s}" "${worker_s}" "${first}"
}

say "running"
started="$(now)"
for n in $(seq 1 "${PARALLEL}"); do
  run_one "${n}" >"${WORK}/result-${n}" 2>"${WORK}/error-${n}" &
done
wait || true
total="$(since "${started}")"

printf '\n%-6s %-3s %-36s %-10s %9s %6s %8s %10s %8s\n' \
  RESULT RUN SUBMISSION STATUS VALIDATED ERRORS UPLOAD_S VALIDATE_S WORKER_S
failed=0
for n in $(seq 1 "${PARALLEL}"); do
  if [ -s "${WORK}/result-${n}" ]; then
    IFS=$'\t' read -r verdict run sub status valid errors up val work first <"${WORK}/result-${n}"
    printf '%-6s %-3s %-36s %-10s %9s %6s %8s %10s %8s\n' \
      "${verdict}" "${run}" "${sub}" "${status}" "${valid}" "${errors}" "${up}" "${val}" "${work}"
    [ -n "${first}" ] && printf '       first error: %s\n' "${first}"
    [ "${verdict}" = PASS ] || failed=1
  else
    printf '%-6s %-3s %s\n' ERROR "${n}" "$(tail -n 3 "${WORK}/error-${n}" | tr '\n' ' ')"
    failed=1
  fi
done
printf '\nexpected per run: %s validated, 0 errors; wall time %ss\n' "${ROWS}" "${total}"
exit "${failed}"
