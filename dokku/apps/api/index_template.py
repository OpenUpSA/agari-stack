"""Wait for Elasticsearch, then write the index template (chart: index-template Job)."""

import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

URL = os.environ["ELASTICSEARCH_URL"].rstrip("/")
BODY = Path(__file__).with_name("index-template.json").read_bytes()
DEADLINE = time.monotonic() + 300

while True:
    try:
        urllib.request.urlopen(f"{URL}/_cluster/health?wait_for_status=yellow&timeout=5s", timeout=10)
        break
    except OSError as exc:
        if time.monotonic() > DEADLINE:
            sys.exit(f"Elasticsearch did not become ready within 300s: {exc}")
        print("waiting for Elasticsearch")
        time.sleep(3)

request = urllib.request.Request(
    f"{URL}/_index_template/agari",
    data=BODY,
    method="PUT",
    headers={"Content-Type": "application/json"},
)
try:
    urllib.request.urlopen(request, timeout=30)
except urllib.error.HTTPError as exc:
    sys.exit(f"index template rejected: {exc} {exc.read().decode(errors='replace')}")
print("index template 'agari' applied")
