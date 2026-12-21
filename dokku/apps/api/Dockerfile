# The published platform image plus what Dokku needs to run it.
FROM @PLATFORM_IMAGE@
COPY --chown=agari:agari Procfile app.json /app/
COPY --chown=agari:agari predeploy.sh index_template.py index-template.json /app/dokku/
# The base image's check probes gunicorn, which the worker does not run.
# Dokku does its own checks (app.json).
HEALTHCHECK NONE
