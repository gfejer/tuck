#!/usr/bin/env python3
"""Write updates.json, the one file Tuck reads when it looks for updates: the newest release of the app and the list of
models (App/Tuck/ModelCatalog.json).

  python3.12 App/make-update-list.py --app 0.2   # after that release was published
  python3.12 App/make-update-list.py             # after a model was published (eval/tools/model_catalog.py first)

It goes live with the next push to main, so the release and the models have to be public by then. Every released version
of the app keeps reading this file: fields may be added, but never renamed or given another meaning.
"""
import argparse
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--app", help="version of the newest release (kept from the present file when omitted)")
    a = ap.parse_args()
    out = ROOT / "updates.json"
    if a.app:
        if not re.fullmatch(r"\d+(\.\d+)*", a.app):
            ap.error(f"not a version number: {a.app!r}")
        system = re.search(r'deploymentTarget:\s*macOS: *"([\d.]+)"', (ROOT / "App/project.yml").read_text())[1]
        app = {"version": a.app, "minimumSystemVersion": system}
    elif out.exists():
        app = json.loads(out.read_text())["app"]
    else:
        ap.error("there is no updates.json yet: --app is needed")
    catalog = json.loads((ROOT / "App/Tuck/ModelCatalog.json").read_text())
    out.write_text(json.dumps({"format": 1, "app": app, "catalog": catalog}, indent=2) + "\n")
    print(f"updates.json: Tuck {app['version']}, models {', '.join(m['id'] for m in catalog['models'])} "
          f"(revision {catalog['revision']})")


if __name__ == "__main__":
    main()
