#!/usr/bin/env python3
"""Human review of a run's misses: would the proposed name be acceptable in real use?

  python3 eval/tools/judge.py page RUN [--carry FILE ...]  → eval/private/judge/RUN.html (open it in a browser)
  python3 eval/tools/judge.py summary RUN FILE [FILE ...]   → real acceptance from the exported judgements (JSON)

A judgement belongs to a proposed name, not to a run: exports of earlier runs carry over to every file for which a
new run proposes the same name (`--carry` pre-fills them, `summary` counts them), so a new run needs a look only at
its changed predictions.

The strict metrics count e.g. "Erzsébetvárosi Polgármesteri Hivatal" vs. "Erzsébetváros" as a miss. The page lists
every file the run missed (accept~ false) with the name the app would propose and the gold name, plus a link to the
file; each one is judged accept / minor edit / wrong. The page contains personal file names and labels, so it is
written under eval/private/ and never published anywhere.
"""
from __future__ import annotations

import argparse, html, json, sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "eval" / "tools"))
sys.path.insert(0, str(ROOT / "train" / "tools"))
import naming  # noqa: E402
import score  # noqa: E402
from teacher import DISPLAY  # noqa: E402  (Hungarian type names, as in the app's template)

OUT = ROOT / "eval" / "private" / "judge"
SETS = ["private", "public"]


def proposed_name(f: dict, ext: str) -> str:
    """The app's template without the download date: "{Type} - {title} - {issuer}.{ext}"."""
    parts = [DISPLAY.get(f.get("docType"), f.get("docType") or "?"), f.get("title"), f.get("issuer")]
    return " - ".join(p for p in parts if p) + ext


def misses(run: str):
    paths = {}
    for s in SETS:
        p = ROOT / "eval" / s / "extracted.jsonl"
        for line in p.open():
            r = json.loads(line)
            paths[Path(r["path"]).parent.name] = Path(r["path"])
    rows = [r for r in score.score_run(run, SETS) if not r["acceptOk"]]
    rows.sort(key=lambda r: (r["gold"]["docType"], r["id"]))
    return rows, paths


def pred_key(rid: str, p: dict) -> tuple:
    dt = p.get("docType")
    return rid, naming.DOC_TYPE_ALIASES.get(dt, dt), p.get("title"), p.get("issuer")


def carried(files: list[str]) -> dict:
    """Judgements from earlier exports, keyed by (id, prediction): they carry over to any run that proposes the
    same name for the same file, so only changed predictions need a new look. Later files win."""
    out = {}
    for f in files:
        data = json.loads(Path(f).read_text())
        preds = {r["id"]: r["pred"] for r in score.score_run(data["run"], SETS)}
        for rid, v in data["judgements"].items():
            if v.get("j") and rid in preds:
                out[pred_key(rid, preds[rid])] = {"j": v["j"], "note": v.get("note") or "", "from": data["run"]}
    return out


PAGE = """<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Review misses</title>
<style>
:root { --bg:#fafaf9; --fg:#1c1917; --muted:#78716c; --card:#fff; --line:#e7e5e4; --ok:#15803d; --mid:#b45309; --bad:#b91c1c; --diff:#fef3c7; }
@media (prefers-color-scheme: dark) { :root { --bg:#1c1917; --fg:#f5f5f4; --muted:#a8a29e; --card:#292524; --line:#44403c; --diff:#713f12; } }
body { margin:0; background:var(--bg); color:var(--fg); font:15px/1.45 -apple-system, system-ui, sans-serif; }
header { position:sticky; top:0; background:var(--bg); border-bottom:1px solid var(--line); padding:12px 16px; display:flex; gap:12px; align-items:center; flex-wrap:wrap; z-index:1; }
header b { font-size:17px; }
main { max-width:980px; margin:0 auto; padding:12px 16px 80px; }
.card { background:var(--card); border:1px solid var(--line); border-radius:10px; padding:12px 14px; margin:10px 0; }
.card.j-accept { border-left:5px solid var(--ok); } .card.j-minor { border-left:5px solid var(--mid); } .card.j-wrong { border-left:5px solid var(--bad); }
.meta { color:var(--muted); font-size:13px; display:flex; gap:10px; flex-wrap:wrap; }
.meta a { color:inherit; }
.name { font-family:ui-monospace, Menlo, monospace; font-size:14px; margin:4px 0; overflow-wrap:anywhere; }
.name span.d { background:var(--diff); border-radius:3px; }
.lbl { display:inline-block; width:74px; color:var(--muted); font-family:-apple-system, system-ui, sans-serif; font-size:13px; }
.btns { display:flex; gap:8px; margin-top:8px; flex-wrap:wrap; }
button { font:inherit; padding:5px 12px; border-radius:7px; border:1px solid var(--line); background:var(--bg); color:var(--fg); cursor:pointer; }
button.on.accept { background:var(--ok); color:#fff; } button.on.minor { background:var(--mid); color:#fff; } button.on.wrong { background:var(--bad); color:#fff; }
input.note { flex:1; min-width:160px; font:inherit; padding:5px 8px; border-radius:7px; border:1px solid var(--line); background:var(--bg); color:var(--fg); }
</style></head><body>
<header><b>Misses of %(run)s</b><span id="progress"></span>
<span style="flex:1"></span><button id="copy">Copy JSON</button><button id="export">Export JSON</button></header>
<main>
<p style="color:var(--muted)">Would you keep the proposed name for this file? <b>Accept</b> = fine as is (even if worded differently from the gold),
<b>Minor edit</b> = right idea, you would fix a word, <b>Wrong</b> = misleading or useless. Keys: click a card, then 1 / 2 / 3.
Judgements are kept in this browser; export them when done.</p>
%(cards)s
</main>
<script>
const KEY = "judge:%(run)s";
const CARRIED = %(carried)s;  // earlier judgements of the same proposed names
let state = JSON.parse(JSON.stringify(CARRIED));
try { Object.assign(state, JSON.parse(localStorage.getItem(KEY) || "{}")); } catch (e) {}
const save = () => { try { localStorage.setItem(KEY, JSON.stringify(state)); } catch (e) {} };
const cards = [...document.querySelectorAll(".card")];
let current = null;
function paint(card) {
  const s = state[card.dataset.id] || {};
  card.className = "card" + (s.j ? " j-" + s.j : "");
  card.querySelectorAll("button").forEach(b => b.classList.toggle("on", b.dataset.j === s.j));
  const n = card.querySelector("input.note"); if (n && document.activeElement !== n) n.value = s.note || "";
}
function progress() {
  const c = {accept: 0, minor: 0, wrong: 0};
  Object.values(state).forEach(s => { if (s.j) c[s.j]++; });
  const done = c.accept + c.minor + c.wrong;
  document.getElementById("progress").textContent =
    `${done} / ${cards.length} judged · accept ${c.accept} · minor ${c.minor} · wrong ${c.wrong}`;
}
function judge(card, j) {
  const id = card.dataset.id;
  state[id] = Object.assign(state[id] || {}, {j});
  save(); paint(card); progress();
  const next = cards[cards.indexOf(card) + 1];
  if (next) { current = next; next.scrollIntoView({block: "center", behavior: "smooth"}); }
}
cards.forEach(card => {
  paint(card);
  card.addEventListener("click", () => { current = card; });
  card.querySelectorAll("button").forEach(b => b.addEventListener("click", e => { e.stopPropagation(); judge(card, b.dataset.j); }));
  card.querySelector("input.note").addEventListener("input", e => {
    const id = card.dataset.id; state[id] = Object.assign(state[id] || {}, {note: e.target.value}); save();
  });
});
document.addEventListener("keydown", e => {
  if (!current || e.target.tagName === "INPUT") return;
  const j = {"1": "accept", "2": "minor", "3": "wrong"}[e.key];
  if (j) judge(current, j);
});
const payload = () => JSON.stringify({run: "%(run)s", judgements: state}, null, 1);
document.getElementById("export").addEventListener("click", () => {
  const a = document.createElement("a");
  a.href = URL.createObjectURL(new Blob([payload()], {type: "application/json"}));
  a.download = "judge-%(run)s.json"; a.click();
});
document.getElementById("copy").addEventListener("click", async () => {
  try { await navigator.clipboard.writeText(payload()); document.getElementById("copy").textContent = "Copied"; }
  catch (e) { alert("Clipboard not available – use Export."); }
});
progress();
</script></body></html>
"""


def mark(text: str, other: str) -> str:
    """Highlight the name parts that differ from the other name."""
    other_parts = set(other.split(" - "))
    return " - ".join(html.escape(p) if p in other_parts else f'<span class="d">{html.escape(p)}</span>'
                      for p in text.split(" - "))


def cmd_page(a):
    rows, paths = misses(a.run)
    prev = carried(a.carry or [])
    pre = {r["id"]: {k: v for k, v in prev[pred_key(r["id"], r["pred"])].items() if k != "from"}
           for r in rows if pred_key(r["id"], r["pred"]) in prev}
    rows.sort(key=lambda r: r["id"] in pre)  # stable: new cases first, each group still by gold docType
    cards = []
    for r in rows:
        path = paths.get(r["id"])
        ext = path.suffix if path else ""
        pred, gold = proposed_name(r["pred"], ext), proposed_name(r["gold"], ext)
        link = f'<a href="{html.escape(path.as_uri())}" target="_blank">{html.escape(path.name)}</a>' if path else r["id"]
        failed = [k for k, ok in (("type", r["docType"]), ("title", r["titleOk"]), ("issuer", r["issuer"])) if not ok]
        cards.append(f"""<div class="card" data-id="{r['id']}">
<div class="meta"><span>{link}</span><span>{r['set']}</span><span>missed: {', '.join(failed)}</span>{'<span>carried over</span>' if r['id'] in pre else ''}</div>
<div class="name"><span class="lbl">proposed</span>{mark(pred, gold)}</div>
<div class="name"><span class="lbl">gold</span>{html.escape(gold)}</div>
<div class="btns"><button data-j="accept" class="accept">1 · Accept</button><button data-j="minor" class="minor">2 · Minor edit</button>
<button data-j="wrong" class="wrong">3 · Wrong</button><input class="note" placeholder="note (optional)"></div></div>""")
    OUT.mkdir(parents=True, exist_ok=True)
    out = OUT / f"{a.run}.html"
    out.write_text(PAGE % {"run": html.escape(a.run), "cards": "\n".join(cards),
                           "carried": json.dumps(pre, ensure_ascii=False).replace("</", "<\\/")})
    n = sum(1 for _ in score.score_run(a.run, SETS))
    print(f"{len(rows)} misses of {n} files ({len(pre)} judgements carried over) → {out}", file=sys.stderr)


def cmd_summary(a):
    all_rows = score.score_run(a.run, SETS)
    prev = carried(a.files)  # judgements count only where the run proposes the very name that was judged
    j = {r["id"]: prev[pred_key(r["id"], r["pred"])]["j"] for r in all_rows if pred_key(r["id"], r["pred"]) in prev}
    for s in SETS + [None]:
        rows = [r for r in all_rows if s is None or r["set"] == s]
        strict = sum(r["acceptOk"] for r in rows)
        c = Counter(j.get(r["id"]) for r in rows if not r["acceptOk"])
        n = len(rows)
        print(f"{s or 'all':8} n {n:3}  accept~ {100 * strict / n:4.0f}%  + judged accept {c['accept']:3}  minor {c['minor']:3}  "
              f"wrong {c['wrong']:3}  unjudged {c[None]:3}  →  usable as is {100 * (strict + c['accept']) / n:4.0f}%, "
              f"with minor edits {100 * (strict + c['accept'] + c['minor']) / n:4.0f}%")


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("page")
    s.add_argument("run")
    s.add_argument("--carry", nargs="*", help="earlier exports whose judgements carry over to unchanged predictions")
    s.set_defaults(f=cmd_page)
    s = sub.add_parser("summary")
    s.add_argument("run")
    s.add_argument("files", nargs="+", help="exported judgements (of this run or earlier runs)")
    s.set_defaults(f=cmd_summary)
    a = p.parse_args()
    a.f(a)


if __name__ == "__main__":
    main()
