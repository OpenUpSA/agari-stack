#!/usr/bin/env bash
#
# Prints an access token for an account on the local k3d stack, for curl:
#
#   TOKEN=$(scripts/token.sh admin@agari.localhost)
#   curl -s -H 'Host: api.agari.localhost' -H "Authorization: Bearer ${TOKEN}" \
#     http://127.0.0.1:8080/projects/
#
# There are no passwords. This does what a person does: it asks for a sign-in
# link, reads the link out of Mailpit, and exchanges the link's one-time code at
# the token endpoint. It only works where Mailpit catches the mail, which means
# local clusters.
#
# AGARI_INGRESS (default http://127.0.0.1:8080), AGARI_API_HOST
# (api.agari.localhost) and AGARI_MAILPIT_HOST (mailpit.agari.localhost)
# override the defaults.
set -euo pipefail

email="${1:?usage: scripts/token.sh EMAIL}"
ingress="${AGARI_INGRESS:-http://127.0.0.1:8080}"
api_host="${AGARI_API_HOST:-api.agari.localhost}"
mail_host="${AGARI_MAILPIT_HOST:-mailpit.agari.localhost}"

command -v jq >/dev/null || { echo "token.sh: jq is required" >&2; exit 1; }

latest_id() {
  curl -fsS -H "Host: ${mail_host}" -G "${ingress}/api/v1/search" \
    --data-urlencode "query=to:\"${email}\"" --data-urlencode "limit=1" |
    jq -r '.messages[0].ID // ""'
}

before="$(latest_id)"
status="$(curl -sS -o /dev/null -w '%{http_code}' -H "Host: ${api_host}" \
  -H 'Content-Type: application/json' -d "$(jq -cn --arg e "$email" '{email: $e}')" \
  "${ingress}/users/sign-in-link")"
[ "$status" = 200 ] || { echo "token.sh: sign-in-link answered ${status} for ${email}" >&2; exit 1; }

id=""
for _ in $(seq 1 20); do
  id="$(latest_id)"
  [ -n "$id" ] && [ "$id" != "$before" ] && break
  id=""
  sleep 0.5
done
[ -n "$id" ] || { echo "token.sh: no sign-in mail for ${email} reached Mailpit" >&2; exit 1; }

code="$(curl -fsS -H "Host: ${mail_host}" "${ingress}/api/v1/message/${id}" |
  jq -r .Text | grep -o 'code=[A-Za-z0-9_-]*' | head -n 1 | cut -d= -f2)"
[ -n "$code" ] || { echo "token.sh: no code in the sign-in mail" >&2; exit 1; }

curl -fsS -H "Host: ${api_host}" \
  --data-urlencode grant_type=authorization_code \
  --data-urlencode client_id=agari-frontend \
  --data-urlencode "code=${code}" \
  "${ingress}/protocol/openid-connect/token" | jq -r .access_token
