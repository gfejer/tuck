#!/usr/bin/env python3
"""Write the app's model catalog (App/Tuck/ModelCatalog.json): the downloadable models, each file with its size and
SHA-256, and the measured numbers the app shows when the user picks a model.

  python3.12 eval/tools/model_catalog.py [--out App/Tuck/ModelCatalog.json] [--source URL_TEMPLATE] \\
      --model DIR KIND PEAK_GB MS_PER_DOC HELD_OUT_ACCEPTED [--model ...]

KIND: accurate | fast. PEAK_GB: peak memory while naming (tuck-name --memory-test); MS_PER_DOC: median time per
document (tuck-name); HELD_OUT_ACCEPTED: accept~ in % on the held-out documents (score.py --set holdout --by skip).
--source: where the models are published, a template with {id} (e.g. https://huggingface.co/<owner>/tuck-{id}/resolve/v1/,
  pinned to a tag so that later commits to main cannot break the checksums);
kept from the existing catalog when omitted, null while the models are not published.
The folder of each model must hold its tuck-model.json (eval/tools/model_descriptor.py); its name is the model's id.

The app offers the first model of each kind. The models given here come first; those already in the catalog stay behind
them, so that the app still recognizes a copy on someone's Mac. If a model needs a newer app than the released one, add
"minimumAppVersion": "<version>" to its entry by hand. Afterwards run App/make-update-list.py.
"""
import argparse
import hashlib
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SKIP = {"README.md", ".DS_Store"}


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(8 << 20):
            h.update(chunk)
    return h.hexdigest()


def model_entry(folder: Path, kind: str, peak: float, ms: int, accepted: int) -> dict:
    desc = folder / "tuck-model.json"
    if not desc.exists():
        sys.exit(f"{folder}: no tuck-model.json (run eval/tools/model_descriptor.py first)")
    name = json.loads(desc.read_text())["name"]
    if name != folder.name:
        sys.exit(f"{folder}: tuck-model.json names it {name!r}; the folder name is the model's id")
    files = []
    for p in sorted(folder.rglob("*")):
        if p.is_file() and p.name not in SKIP:
            files.append({"path": p.relative_to(folder).as_posix(), "size": p.stat().st_size, "sha256": sha256(p)})
            print(f"  {name}/{files[-1]['path']}  {files[-1]['size']:,} B", file=sys.stderr)
    return {"id": name, "kind": kind, "peakMemoryGB": peak, "msPerDocument": ms, "heldOutAccepted": accepted,
            "files": files}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=str(ROOT / "App/Tuck/ModelCatalog.json"))
    ap.add_argument("--source")
    ap.add_argument("--model", nargs=5, action="append", required=True,
                    metavar=("DIR", "KIND", "PEAK_GB", "MS_PER_DOC", "HELD_OUT_ACCEPTED"))
    a = ap.parse_args()
    out = Path(a.out)
    old = json.loads(out.read_text()) if out.exists() else {}
    source = a.source if a.source is not None else old.get("source")
    models = []
    for folder, kind, peak, ms, accepted in a.model:
        if kind not in ("accurate", "fast"):
            sys.exit(f"KIND must be accurate or fast, not {kind!r}")
        models.append(model_entry(Path(folder), kind, float(peak), int(ms), int(accepted)))
    given = {m["id"] for m in models}
    models += [m for m in old.get("models", []) if m["id"] not in given]
    catalog = {"format": 1, "revision": old.get("revision", 0), "source": source, "models": models}
    if catalog != old:
        catalog["revision"] += 1  # the app takes the later one of two lists
    out.write_text(json.dumps(catalog, indent=2) + "\n")
    print(f"{out}: {len(models)} models, revision {catalog['revision']}, source {source!r}", file=sys.stderr)


if __name__ == "__main__":
    main()
