#!/usr/bin/env python3
"""Write one app's build context: apps/<name> with its @TOKENS@ filled in from
the environment, plus the search index template for the api app.

usage: render.py <app> <output directory>
"""

import json
import os
import re
import shutil
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
MAPPING = HERE.parent / "charts/elasticsearch/configs/agari-index-mapping.json"


def index_template() -> dict:
    """What charts/elasticsearch/templates/index-template-job.yaml sends."""
    index = json.loads(MAPPING.read_text())
    index["settings"].update(number_of_shards=1, number_of_replicas=0)
    # The access filter runs a terms query on it: "semi-private" must stay whole.
    index["mappings"].setdefault("properties", {}).setdefault("visibility", {})["type"] = "keyword"
    return {
        "index_patterns": ["agari-*"],
        "template": {"settings": index["settings"], "mappings": index["mappings"]},
    }


def main() -> None:
    app, out = sys.argv[1], Path(sys.argv[2])
    shutil.copytree(HERE / "apps" / app, out, dirs_exist_ok=True)
    dockerfile = out / "Dockerfile"
    dockerfile.write_text(
        re.sub(r"@([A-Z_]+)@", lambda match: os.environ[match[1]], dockerfile.read_text())
    )
    if app == "api":
        (out / "index-template.json").write_text(json.dumps(index_template()))
    # Dokku skips an archive identical to the last one; config may have changed.
    (out / ".deployed-at").write_text(f"{time.time()}\n")


if __name__ == "__main__":
    main()
