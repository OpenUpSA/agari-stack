#!/usr/bin/env bash
#
# The AGARI demo on dokku10. Run from your own machine; settings in demo.conf.
#
#   ./demo.sh check                 read-only: DNS, memory, disk, server access
#   ./demo.sh registry-login USER   let dokku10 pull from ghcr.io (token on stdin)
#   ./demo.sh deploy [APP...]       create/update: search files mail api web
#   ./demo.sh https                 get the certificates, once DNS is in place
#   ./demo.sh seed                  load the UAT demo data (safe to repeat)
#   ./demo.sh verify                test what is deployed
#   ./demo.sh info                  URLs and the Mailpit login
#   ./demo.sh link EMAIL [admin]    print a sign-in link, valid 60 minutes
#   ./demo.sh destroy               delete the demo and all of its data
#
# DRY_RUN=1 ./demo.sh deploy prints the commands without connecting.
# SENDGRID_API_KEY=... ./demo.sh deploy api delivers mail to real addresses;
# without it all mail lands in Mailpit.
# On an unreliable connection, copy this folder and charts/elasticsearch to the
# server and run it there with DOKKU_SSH=local.
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
set -a
# shellcheck source=dokku/demo.conf
. "${HERE}/demo.conf"
API_ORIGIN="https://${API_HOST}"
set +a

PREFIX=agari-demo
NETWORK=agari-demo
DB=agari-demo-db
STORAGE=/var/lib/dokku/data/storage
BUCKET=agari-data
ALL=(search files mail api web)
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

say() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
dry() { [ -n "${DRY_RUN:-}" ]; }
app_name() { if [ "$1" = web ]; then echo "${PREFIX}"; else echo "${PREFIX}-$1"; fi; }

# Runs a command on the server as root, each argument quoted. Reads stdin.
remote_in() {
  local cmd
  printf -v cmd '%q ' "$@"
  if dry; then cat >/dev/null; echo "+ ${cmd}"; return; fi
  if [ "${DOKKU_SSH}" = local ]; then sudo -n "$@"; return; fi
  # A fresh connection each time, with keepalives: a shared one hung mid-deploy.
  ssh -o BatchMode=yes -o ConnectTimeout=10 -o ControlPath=none \
    -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "${DOKKU_SSH}" "sudo -n ${cmd}"
}
remote() { remote_in "$@" </dev/null; }
dokku() { remote dokku "$@"; }
# For yes/no questions; a dry run answers no, as on an empty server.
exists() { ! dry && remote "$@" >/dev/null 2>&1; }
# One config value, empty when unset. A lost connection must not look like
# "unset": the caller would replace a working secret.
config_get() {
  local value status=0
  dry && return
  value="$(dokku config:get "$1" "$2" 2>/dev/null)" || status=$?
  [ "${status}" -ne 255 ] || die "lost the connection to ${DOKKU_SSH}"
  printf '%s' "${value}"
}
# KEY=VALUE lines on stdin, so secrets stay out of the process list. Other
# values already set are kept. Dokku echoes every value, hence no output.
config_import() {
  if dry; then remote_in dokku config:import --no-restart "$1" -; return; fi
  remote_in dokku config:import --no-restart "$1" - >/dev/null
}

ship() { # ship <app>: upload its rendered build context and deploy it
  local out="${WORK}/$1"
  python3 "${HERE}/render.py" "$1" "${out}"
  tar -C "${out}" -cf - . | remote_in dokku git:from-archive "$(app_name "$1")" --
}

create_app() { # create_app <app> <memory limit in MB>
  local name
  name="$(app_name "$1")"
  say "${name}"
  exists dokku apps:exists "${name}" || dokku apps:create "${name}"
  dokku network:set "${name}" attach-post-create "${NETWORK}"
  dokku resource:limit --memory "$2" "${name}"
  dokku logs:set "${name}" max-size 10m
}

publish() { # publish <app> <host> <container port> <max request body>
  local name
  name="$(app_name "$1")"
  dokku domains:set "${name}" "$2"
  dokku ports:set "${name}" "http:80:$3" "https:443:$3"
  dokku nginx:set "${name}" client-max-body-size "$4"
  dokku nginx:set "${name}" proxy-read-timeout 120s
}

resolves() { # resolves <host>: does it point at the server?
  [ "$(getent ahostsv4 "$1" | awk 'NR==1 {print $1}')" = "${SERVER_IP}" ]
}

https() { # https <app> <host>: after its first deploy, when nginx knows the host
  local name
  name="$(app_name "$1")"
  if ! dry && ! resolves "$2"; then
    echo "no certificate yet: $2 does not point at ${SERVER_IP}. Run ./demo.sh https later."
    return
  fi
  dokku letsencrypt:set "${name}" email "${LETSENCRYPT_EMAIL}"
  dokku letsencrypt:enable "${name}"
}

data_dir() { # data_dir <app> <uid> <container path>
  local name dir
  name="$(app_name "$1")"
  dir="${STORAGE}/${name}"
  remote install -d -o "$2" -g 0 -m 0770 "${dir}"
  if dry || ! dokku storage:list "${name}" | grep -qF "${dir}:$3"; then
    dokku storage:mount "${name}" "${dir}:$3"
  fi
  # Stop the old container first: two cannot share one data directory.
  dokku checks:disable "${name}"
}

deploy_search() {
  create_app search 1024
  dokku proxy:disable "$(app_name search)"
  data_dir search 1000 /usr/share/elasticsearch/data
  echo 'ES_JAVA_OPTS="-Xms300m -Xmx300m"' | config_import "$(app_name search)"
  ship search
}

deploy_files() {
  local name secret
  name="$(app_name files)"
  create_app files 512
  data_dir files 1001 /data
  secret="$(config_get "${name}" MINIO_ROOT_PASSWORD)"
  if [ -z "${secret}" ]; then
    printf 'MINIO_ROOT_USER=agari\nMINIO_ROOT_PASSWORD=%s\n' "$(openssl rand -hex 24)" | config_import "${name}"
  fi
  publish files "${FILES_HOST}" 9000 1000m
  ship files
  https files "${FILES_HOST}"
  # shellcheck disable=SC2016 # expanded inside the container
  remote docker exec -e MC_CONFIG_DIR=/tmp/mc "${name}.web.1" sh -euc '
    mc=/opt/bitnami/minio-client/bin/mc
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      "$mc" alias set demo http://127.0.0.1:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null 2>&1 && break
      sleep 3
    done
    "$mc" mb --ignore-existing "demo/$1"
    "$mc" quota set "demo/$1" --size "$2"' sh "${BUCKET}" "${FILES_QUOTA}"
}

deploy_mail() {
  local name secret
  name="$(app_name mail)"
  create_app mail 128
  # Sign-in links land here: an open inbox would let anyone sign in as anyone.
  secret="$(config_get "${name}" MP_UI_AUTH)"
  if [ -z "${secret}" ]; then
    printf 'MP_MAX_MESSAGES=500\nMP_UI_AUTH=demo:%s\n' "$(openssl rand -hex 12)" | config_import "${name}"
  fi
  publish mail "${MAIL_HOST}" 8025 1m
  ship mail
  https mail "${MAIL_HOST}"
}

deploy_api() {
  local name files key secret
  name="$(app_name api)"
  files="$(app_name files)"
  create_app api 1024
  exists dokku postgres:exists "${DB}" || dokku postgres:create "${DB}" --memory 512
  exists dokku postgres:linked "${DB}" "${name}" || dokku postgres:link "${DB}" "${name}"

  key="$(config_get "${files}" MINIO_ROOT_PASSWORD)"
  dry || [ -n "${key}" ] || die "deploy files first: the API needs its credentials"
  secret="$(config_get "${name}" DJANGO_SECRET_KEY)"
  {
    [ -n "${secret}" ] || echo "DJANGO_SECRET_KEY=$(openssl rand -hex 32)"
    [ -z "${SENDGRID_API_KEY:-}" ] || echo "SENDGRID_API_KEY=${SENDGRID_API_KEY}"
    cat <<EOF
DJANGO_SETTINGS_MODULE=config.settings.prod
DJANGO_DEBUG=false
DJANGO_ALLOWED_HOSTS=${API_HOST},localhost
DJANGO_CSRF_TRUSTED_ORIGINS=https://${API_HOST},https://${WEB_HOST}
CORS_ALLOWED_ORIGINS=https://${WEB_HOST}
DJANGO_SECURE_SSL_REDIRECT=false
DJANGO_SECURE_HSTS_SECONDS=0
ENVIRONMENT=demo
SITE_URL=https://${API_HOST}
FRONTEND_URL=https://${WEB_HOST}
OBJECT_STORAGE_ENDPOINT=http://${files}.web:9000
OBJECT_STORAGE_PUBLIC_ENDPOINT=https://${FILES_HOST}
OBJECT_STORAGE_ACCESS_KEY=agari
OBJECT_STORAGE_SECRET_KEY=${key}
OBJECT_STORAGE_BUCKET=${BUCKET}
ELASTICSEARCH_URL=http://$(app_name search).search:9200
ELASTICSEARCH_INDEX=agari-samples
EMAIL_BACKEND=django.core.mail.backends.smtp.EmailBackend
EMAIL_HOST=$(app_name mail).web
EMAIL_PORT=1025
EMAIL_USE_TLS=false
EMAIL_USE_SSL=false
MAIL_CATCH_DOMAINS=agari.localhost
AGARI_PUBLIC_DOCS=false
AGARI_ADMIN_EMAIL=${ADMIN_EMAIL}
EOF
  } >"${WORK}/api.env"
  config_import "${name}" <"${WORK}/api.env"
  # Uploads pass through the API; downloads come straight from MinIO.
  publish api "${API_HOST}" 8000 1000m
  ship api
  https api "${API_HOST}"
}

deploy_web() {
  local name
  name="$(app_name web)"
  create_app web 768
  echo 'AGARI_ENV=staging' | config_import "${name}"
  publish web "${WEB_HOST}" 3000 1m
  ship web
  https web "${WEB_HOST}"
}

dns_ok() {
  local host ip bad=0
  for host in "${WEB_HOST}" "${API_HOST}" "${FILES_HOST}" "${MAIL_HOST}"; do
    ip="$(getent ahostsv4 "${host}" | awk 'NR==1 {print $1}' || true)"
    if [ "${ip}" = "${SERVER_IP}" ]; then echo "ok    ${host}"; else
      echo "FAIL  ${host} -> ${ip:-no record} (want ${SERVER_IP})"; bad=1
    fi
  done
  return "${bad}"
}

cmd_check() {
  local bad=0
  say "DNS"; dns_ok || bad=1
  say "server"
  remote free -m
  remote df -h /
  echo "existing demo apps:"
  dokku --quiet apps:list | grep "^${PREFIX}" || echo "  none"
  return "${bad}"
}

cmd_deploy() {
  local app
  [ "$#" -gt 0 ] || set -- "${ALL[@]}"
  for app in "$@"; do [[ " ${ALL[*]} " == *" ${app} "* ]] || die "unknown app: ${app}"; done
  exists dokku network:exists "${NETWORK}" || dokku network:create "${NETWORK}"
  for app in "$@"; do "deploy_${app}"; done
  say "deployed: $*"
}

cmd_https() {
  dns_ok || die "add the missing DNS records first"
  https files "${FILES_HOST}"
  https mail "${MAIL_HOST}"
  https api "${API_HOST}"
  https web "${WEB_HOST}"
}

manage() { remote docker exec "$(app_name api).web.1" python manage.py "$@"; }

cmd_verify() {
  local bad=0 ports scheme=https
  local -a via=()
  if ! dns_ok >/dev/null; then
    say "DNS is not ready: testing over plain HTTP, straight to ${SERVER_IP}"
    scheme=http
    for host in "${WEB_HOST}" "${API_HOST}" "${FILES_HOST}" "${MAIL_HOST}"; do
      via+=(--resolve "${host}:80:${SERVER_IP}")
    done
  fi
  probe() { # probe <label> <expected status> <host and path>
    local got
    got="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "${via[@]}" "${scheme}://$3" || true)"
    if [ "${got}" = "$2" ]; then echo "ok    $1"; else echo "FAIL  $1: HTTP ${got}, want $2"; bad=1; fi
  }
  probe "frontend" 200 "${WEB_HOST}/"
  probe "API" 200 "${API_HOST}/info/health"
  probe "database" 200 "${API_HOST}/info/health/db"
  probe "file storage" 200 "${FILES_HOST}/minio/health/live"
  probe "files are private" 403 "${FILES_HOST}/${BUCKET}/"
  probe "Mailpit needs a password" 401 "${MAIL_HOST}/"
  if curl -s --max-time 15 "${via[@]}" -D - -o /dev/null -X OPTIONS -H "Origin: https://${WEB_HOST}" \
    -H 'Access-Control-Request-Method: GET' "${scheme}://${API_HOST}/projects/" |
    grep -qi "^access-control-allow-origin: https://${WEB_HOST}"; then
    echo "ok    API accepts the frontend"
  else echo "FAIL  API does not accept the frontend (CORS)"; bad=1; fi
  ports="$(remote docker port "$(app_name search).search.1" || echo unknown)"
  if [ -z "${ports}" ]; then echo "ok    search is not published"; else echo "FAIL  search ports: ${ports}"; bad=1; fi
  echo "search documents (64 seeded isolates, drafts may not be indexed):"
  remote docker exec "$(app_name search).search.1" curl -s "localhost:9200/_cat/indices/agari-*?v&h=index,health,docs.count" || bad=1
  return "${bad}"
}

cmd_info() {
  echo "Demo:     https://${WEB_HOST}"
  echo "Admin:    https://${API_HOST}/admin/  (${ADMIN_EMAIL})"
  echo "Mailpit:  https://${MAIL_HOST}  login $(config_get "$(app_name mail)" MP_UI_AUTH)"
  echo "Accounts: te-owner, te-orga, te-c1, te-view, ... @agari.localhost"
}

cmd_destroy() {
  local app answer
  echo "This deletes the $(app_name web) apps, database, uploaded files and search index."
  read -r -p "Type ${PREFIX} to go ahead: " answer
  [ "${answer}" = "${PREFIX}" ] || die "nothing deleted"
  for app in web api mail files search; do
    ! exists dokku apps:exists "$(app_name "${app}")" || dokku --force apps:destroy "$(app_name "${app}")"
  done
  ! exists dokku postgres:exists "${DB}" || dokku postgres:destroy "${DB}" --force
  remote rm -rf "${STORAGE:?}/${PREFIX}-search" "${STORAGE:?}/${PREFIX}-files"
  ! exists dokku network:exists "${NETWORK}" || dokku --force network:destroy "${NETWORK}"
  echo "Removed. The ghcr.io login stays: sudo dokku registry:logout --global ghcr.io"
}

command="${1:-help}"
[ "$#" -eq 0 ] || shift
case "${command}" in
  check) cmd_check ;;
  registry-login)
    [ "$#" -eq 1 ] || die "usage: demo.sh registry-login GITHUB_USER < token-file"
    remote_in dokku registry:login --global --password-stdin ghcr.io "$1"
    ;;
  deploy) cmd_deploy "$@" ;;
  seed) manage seed_uat_data --force ;;
  https) cmd_https ;;
  verify) cmd_verify ;;
  info) cmd_info ;;
  link)
    [ "$#" -ge 1 ] || die "usage: demo.sh link EMAIL [admin]"
    if [ "${2:-}" = admin ]; then manage sign_in_link "$1" --minutes 60; else manage sign_in_link "$1" --app --minutes 60; fi
    ;;
  destroy) cmd_destroy ;;
  help | -h | --help) sed -n '3,/^set /{/^#/p}' "$0" | sed 's/^# \{0,1\}//' ;;
  *) die "unknown command: ${command} (try --help)" ;;
esac
