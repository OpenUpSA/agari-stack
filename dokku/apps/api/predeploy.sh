#!/bin/sh
# The chart's migrate Job, as a Dokku pre-deploy step. Everything is idempotent;
# a failure stops the deploy and leaves the running release alone.
set -eu
cd /app

# Before load_system: that creates the search index, and an index keeps the
# mapping it is born with. Without the template every search answers 503.
python dokku/index_template.py

attempt=0
until python manage.py migrate --noinput; do
  attempt=$((attempt + 1))
  [ "${attempt}" -lt 5 ] || { echo "migrations kept failing" >&2; exit 1; }
  echo "migrate failed, retrying in 5s"
  sleep 5
done

python manage.py load_system
python manage.py sync_roles
python manage.py shell -c "from apps.storage.s3 import ensure_bucket; ensure_bucket()"
python manage.py bootstrap_admin --name AGARI --surname Administrator --superuser
