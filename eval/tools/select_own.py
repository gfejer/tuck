#!/usr/bin/env python3
"""Select own eval files and copy them under eval/private/ (gitignored!).

Stratified, seeded sample from ~/Downloads, ~/Desktop and ~/Documents. Files are copied with `ditto`
so that xattrs (source URL, quarantine, screenshot flags) are preserved.

  python3 eval/tools/select_own.py [--dry-run]

Config (private, since it names personal folders): eval/private/select_own.json
  {"plan": [[folder relative to ~, max depth, {stratum: quota} | null], ...]}
  - Downloads: null → every file in the root.
  - Desktop, depth 1: {"screenshot": N, "photo": N}; Desktop, depth > 1: {"photo-sub": N} from subfolders.
  - Documents: {top-level folder: quota}, "." = files directly in Documents. Folders not listed are skipped
    (e.g. app-managed ones). Within a quota, files are drawn round-robin across "<level 1-2>|<extension>".

Output: eval/private/files/<id>/<original name>, eval/private/manifest.jsonl
For files in Documents the gold folder is the first two levels of the original location (e.g. "Work/Contracts");
for Downloads/Desktop files it is empty and is set during labeling.
"""
import hashlib, json, random, re, subprocess, sys, unicodedata
from collections import defaultdict
from pathlib import Path

HOME = Path.home()
ROOT = Path(__file__).resolve().parents[1] / "private"
SEED = 20261118
DOC_EXT = {"pdf", "docx", "doc", "pptx", "xlsx", "rtf", "odt", "txt", "html", "htm"}
IMG_EXT = {"png", "jpg", "jpeg", "heic"}
# Secret-looking names (English and Hungarian keywords): never even opened.
SECRET = re.compile(r"recovery|password|passwd|jelsz|secret|titok|private.?key|\.ovpn$|\.pem$|\.key$|token", re.I)
SKIP_DIRS = {"$RECYCLE.BIN", "node_modules"}
# macOS screenshot file name prefixes (English and Hungarian system language)
SCREENSHOT_PREFIXES = ("Screenshot", "Képernyőfotó", "Képernyőkép")
CONFIG = ROOT / "select_own.json"


def nfc(s: str) -> str:
    return unicodedata.normalize("NFC", s)


def eligible(p: Path) -> bool:
    if p.name.startswith((".", "~$")) or p.name in {"Thumbs.db", "desktop.ini"}:
        return False
    if any(part in SKIP_DIRS for part in p.parts) or SECRET.search(str(p)):
        return False
    ext = p.suffix.lower().lstrip(".")
    return ext in DOC_EXT | IMG_EXT and p.is_file() and p.stat().st_size > 0


def walk(base: Path, depth: int):
    for p in base.rglob("*"):
        rel = p.relative_to(base)
        if len(rel.parts) <= depth and not any(x.startswith(".") for x in rel.parts) and eligible(p):
            yield p


def is_screenshot(p: Path) -> bool:
    r = subprocess.run(["xattr", "-p", "com.apple.metadata:kMDItemIsScreenCapture", str(p)], capture_output=True)
    return r.returncode == 0 or p.name.startswith(SCREENSHOT_PREFIXES)


def round_robin(items, quota, rng, key):
    """Pick `quota` items round-robin across strata (key) so that every subfolder/kind is represented."""
    groups = defaultdict(list)
    for it in items:
        groups[key(it)].append(it)
    for g in groups.values():
        rng.shuffle(g)
    order = sorted(groups)
    rng.shuffle(order)
    out = []
    while len(out) < quota and any(groups.values()):
        for k in order:
            if groups[k] and len(out) < quota:
                out.append(groups[k].pop())
    return out


def main():
    dry = "--dry-run" in sys.argv
    if not CONFIG.exists():
        sys.exit(f"missing config: {CONFIG} (see the docstring)")
    plan = json.loads(CONFIG.read_text())["plan"]
    rng = random.Random(SEED)
    picked: list[tuple[Path, str]] = []  # (path, gold folder)

    for folder, depth, quota in plan:
        base = HOME / folder
        files = sorted(walk(base, depth))
        if folder == "Downloads":
            picked += [(p, "") for p in files]
        elif folder == "Desktop" and depth == 1:
            imgs = [p for p in files if p.suffix.lower().lstrip(".") in IMG_EXT]
            shots = [p for p in imgs if is_screenshot(p)]
            photos = [p for p in imgs if p not in shots]
            rng.shuffle(shots); rng.shuffle(photos)
            picked += [(p, "") for p in shots[: quota["screenshot"]] + photos[: quota["photo"]]]
        elif folder == "Desktop":
            sub = [p for p in files if len(p.relative_to(base).parts) > 1]
            picked += [(p, "") for p in round_robin(sub, quota["photo-sub"], rng, lambda p: p.relative_to(base).parts[0])]
        else:
            by_top = defaultdict(list)
            for p in files:
                rel = p.relative_to(base).parts
                by_top[rel[0] if len(rel) > 1 else "."].append(p)
            for top, q in quota.items():
                def key(p, base=base):
                    rel = p.relative_to(base).parts
                    return "/".join(rel[:2][: len(rel) - 1]) + "|" + p.suffix.lower()
                for p in round_robin(by_top.get(top, []), q, rng, key):
                    rel = p.relative_to(base).parts[:-1]
                    picked.append((p, "/".join(rel[:2]).strip()))

    seen, rows = set(), []
    for p, gold_folder in picked:
        h = hashlib.sha256(p.read_bytes()).hexdigest()
        if h in seen:
            continue
        seen.add(h)
        rid = "own-" + h[:10]
        rows.append({"id": rid, "source": "own", "file": f"files/{rid}/{p.name}", "origPath": nfc(str(p.relative_to(HOME))),
                     "sha256": h, "goldFolder": nfc(gold_folder)})
        if not dry:
            dst = ROOT / "files" / rid / p.name
            dst.parent.mkdir(parents=True, exist_ok=True)
            subprocess.run(["ditto", str(p), str(dst)], check=True)

    by = defaultdict(int)
    for r in rows:
        by[r["origPath"].split("/")[0] + "|" + Path(r["file"]).suffix.lower()] += 1
    for k in sorted(by):
        print(f"{by[k]:4}  {k}")
    print(f"total: {len(rows)} (duplicates removed: {len(picked) - len(rows)})")
    if not dry:
        ROOT.mkdir(parents=True, exist_ok=True)
        with open(ROOT / "manifest.jsonl", "w") as f:
            for r in rows:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
        print(f"→ {ROOT / 'manifest.jsonl'}")


if __name__ == "__main__":
    main()
