# The published SPA image, pointed at the demo API. The API origin is compiled
# into the bundle, so it is swapped there; the build fails if it is not found.
FROM @FRONTEND_IMAGE@
RUN set -eu; \
    files="$(grep -rlF '@FRONTEND_BUILT_FOR@' dist)" || { echo "API origin not found in dist" >&2; exit 1; }; \
    echo "${files}" | xargs sed -i 's#@FRONTEND_BUILT_FOR@#@API_ORIGIN@#g'; \
    grep -rqF '@API_ORIGIN@' dist/client; \
    grep -rqF '@API_ORIGIN@' dist/server
COPY Procfile app.json /app/
