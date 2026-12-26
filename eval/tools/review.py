#!/usr/bin/env python3
"""Review / correct gold labels in the browser – local server, 127.0.0.1 only.

  python3 eval/tools/review.py [--set private|public|holdout] [--port 8765] [--no-open]

Input: <set>/manifest.jsonl, <set>/extracted.jsonl, and <set>/gold.jsonl if present, otherwise <set>/proposed.jsonl.
Output: <set>/gold.jsonl (the "Save" button; every record has "reviewed": true|false).
The original file opens at /file/<id> (PDFs and images in the browser).
"""
import argparse, json, mimetypes, re, webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote

EVAL = Path(__file__).resolve().parents[1]
README = EVAL / "README.md"


def load_jsonl(p: Path):
    return [json.loads(l) for l in p.open()] if p.exists() else []


def doc_types():
    """docType vocabulary from the README table: [(key, display name)]."""
    out, on = [], False
    for line in README.read_text().splitlines():
        if line.startswith("### docType"):
            on = True
        elif on and (m := re.match(r"\| `(\w+)` \| ([^|]+) \|", line)):
            out.append((m.group(1), m.group(2).strip()))
    return out


def build(set_dir: Path):
    man = load_jsonl(set_dir / "manifest.jsonl")
    ext = {Path(r["path"]).parent.name: r for r in load_jsonl(set_dir / "extracted.jsonl")}
    gold_path = set_dir / "gold.jsonl"
    labels = {r["id"]: r for r in load_jsonl(gold_path if gold_path.exists() else set_dir / "proposed.jsonl")}
    items = []
    for m in man:
        x = ext.get(m["id"], {})
        md, ex = x.get("metadata", {}), x.get("extracted") or {}
        wf = md.get("whereFroms") or []
        host = None
        if wf:
            u = wf[0][5:] if wf[0].startswith("blob:") else wf[0]
            host = re.sub(r"^https?://([^/]+).*", r"\1", u)
        date = ((md.get("quarantine") or {}).get("date") or md.get("addedToDirectory") or "")[:10]
        items.append({
            "id": m["id"], "file": m["file"], "origPath": m.get("origPath") or m.get("url"), "currentFolder": m.get("goldFolder", ""),
            "kind": ex.get("kind"), "pages": ex.get("pageCount"), "host": host, "date": date,
            "meta": {k: v for k, v in (ex.get("metadata") or {}).items() if k in ("title", "author", "subject", "company")},
            "text": (ex.get("text") or "")[:3000],
            "label": labels.get(m["id"], {"id": m["id"]}),
        })
    return items


PAGE = r"""<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Tuck gold review</title><style>
:root{--bg:#f6f6f4;--card:#fff;--fg:#1d1d1f;--mut:#6b6b70;--line:#e2e2e0;--acc:#2f6fdb;--ok:#2e8b57;--warn:#b8641a}
@media (prefers-color-scheme:dark){:root{--bg:#161618;--card:#202023;--fg:#ececee;--mut:#9a9aa0;--line:#333338;--acc:#6ea1ff;--ok:#5cc28a;--warn:#e8a25c}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.4 -apple-system,system-ui,sans-serif}
header{position:sticky;top:0;z-index:2;background:var(--bg);border-bottom:1px solid var(--line);padding:10px 16px;display:flex;gap:12px;align-items:center;flex-wrap:wrap}
header b{font-size:15px}button{font:inherit;padding:6px 12px;border-radius:7px;border:1px solid var(--line);background:var(--card);color:var(--fg);cursor:pointer}
button.primary{background:var(--acc);border-color:var(--acc);color:#fff}select,input{font:inherit;color:var(--fg);background:var(--bg);border:1px solid var(--line);border-radius:6px;padding:4px 6px;width:100%}
main{max-width:1100px;margin:0 auto;padding:12px 16px 80px}.card{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:12px 14px;margin:10px 0}
.card.reviewed{border-left:4px solid var(--ok)}.top{display:flex;justify-content:space-between;gap:8px;flex-wrap:wrap}.path{color:var(--mut);font-size:12px;word-break:break-all}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:8px;margin-top:8px}label{font-size:11px;color:var(--mut);display:block}
.name{margin-top:8px;font-family:ui-monospace,Menlo,monospace;font-size:12.5px;background:var(--bg);padding:6px 8px;border-radius:6px;word-break:break-all}
.notes{color:var(--warn);font-size:12px;margin-top:6px}details{margin-top:6px}pre{white-space:pre-wrap;font-size:12px;max-height:260px;overflow:auto;background:var(--bg);padding:8px;border-radius:6px}
.chips span{font-size:11px;background:var(--bg);border:1px solid var(--line);border-radius:10px;padding:1px 7px;margin-right:4px}a{color:var(--acc)}
#status{color:var(--mut)}
</style></head><body><header><b>Tuck gold review</b><span id="count"></span>
<label style="display:flex;gap:4px;align-items:center;font-size:13px;color:var(--fg)"><input type="checkbox" id="hide" style="width:auto"> unreviewed only</label>
<button class="primary" id="save">Save → gold.jsonl</button><span id="status"></span></header><main id="list"></main>
<datalist id="folders"></datalist>
<script>
const ITEMS = __ITEMS__, TYPES = __TYPES__;
const TYPE_NAME = Object.fromEntries(TYPES);
const esc = s => String(s ?? "").replace(/[&<>"]/g, c => ({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;"}[c]));
function fileName(it){
  const l = it.label, ext = it.file.split(".").pop().toLowerCase();
  const parts = [TYPE_NAME[l.docType] || "?", l.title, l.issuer].filter(Boolean);
  return `${it.date || "????-??-??"} ${parts.join(" - ")}.${ext}`;
}
function folders(){
  const s = new Set(ITEMS.map(i => i.label.folder).concat(ITEMS.map(i => i.currentFolder)).filter(Boolean));
  document.getElementById("folders").innerHTML = [...s].sort().map(f => `<option value="${esc(f)}">`).join("");
}
function render(){
  const hide = document.getElementById("hide").checked;
  const list = document.getElementById("list");
  list.innerHTML = ITEMS.map((it, i) => {
    const l = it.label; if (hide && l.reviewed) return "";
    const opts = TYPES.map(([k, n]) => `<option value="${k}" ${k === l.docType ? "selected" : ""}>${n} (${k})</option>`).join("");
    const chips = [it.kind, it.pages && it.pages + " p.", it.host, it.currentFolder && "now: " + it.currentFolder].filter(Boolean)
      .map(c => `<span>${esc(c)}</span>`).join("");
    const meta = Object.entries(it.meta).map(([k, v]) => `${k}: ${v}`).join(" · ");
    return `<div class="card ${l.reviewed ? "reviewed" : ""}" data-i="${i}">
      <div class="top"><div><b>${i}. ${esc(it.file.split("/").pop())}</b> <a href="/file/${it.id}" target="_blank">open</a>
      <div class="path">${esc(it.origPath)}</div></div><div class="chips">${chips}</div></div>
      <div class="grid">
        <div><label>docType</label><select data-k="docType">${opts}</select></div>
        <div style="grid-column:span 2"><label>title</label><input data-k="title" value="${esc(l.title)}"></div>
        <div><label>issuer</label><input data-k="issuer" value="${esc(l.issuer)}"></div>
        <div><label>lang</label><input data-k="lang" value="${esc(l.lang)}"></div>
        <div><label>folder</label><input data-k="folder" list="folders" value="${esc(l.folder)}"></div>
        <div style="grid-column:span 2"><label>altTitles (separated by ;)</label><input data-k="altTitles" value="${esc((l.altTitles || []).join("; "))}"></div>
        <div style="grid-column:span 2"><label>altIssuers (separated by ;)</label><input data-k="altIssuers" value="${esc((l.altIssuers || []).join("; "))}"></div>
        <div style="grid-column:span 2"><label>notes</label><input data-k="notes" value="${esc(l.notes)}"></div>
        <div><label>&nbsp;</label><button data-ok>${l.reviewed ? "✓ reviewed" : "Looks good ✓"}</button></div>
      </div>
      <div class="name">${esc(fileName(it))}</div>
      ${l.notes ? `<div class="notes">${esc(l.notes)}</div>` : ""}
      <details><summary>text (${it.text.length} chars)${meta ? " · " + esc(meta) : ""}</summary><pre>${esc(it.text)}</pre></details></div>`;
  }).join("");
  const n = ITEMS.filter(i => i.label.reviewed).length;
  document.getElementById("count").textContent = `${n} / ${ITEMS.length} reviewed`;
}
document.getElementById("list").addEventListener("change", e => {
  const card = e.target.closest(".card"), k = e.target.dataset.k; if (!card || !k) return;
  const l = ITEMS[card.dataset.i].label; let v = e.target.value.trim();
  if (k === "altTitles" || k === "altIssuers") l[k] = v ? v.split(";").map(s => s.trim()).filter(Boolean) : [];
  else l[k] = v === "" ? null : v;
  l.reviewed = true; dirty(); render();
});
document.getElementById("list").addEventListener("click", e => {
  if (!e.target.matches("[data-ok]")) return;
  const l = ITEMS[e.target.closest(".card").dataset.i].label; l.reviewed = !l.reviewed; dirty(); render();
});
document.getElementById("hide").addEventListener("change", render);
let unsaved = false; const status = document.getElementById("status");
function dirty(){ unsaved = true; status.textContent = "unsaved"; }
window.addEventListener("beforeunload", e => { if (unsaved) e.preventDefault(); });
document.getElementById("save").addEventListener("click", async () => {
  const body = ITEMS.map(i => JSON.stringify({...i.label, id: i.id})).join("\n") + "\n";
  const r = await fetch("/save", {method: "POST", body});
  status.textContent = r.ok ? "saved " + new Date().toLocaleTimeString() : "ERROR: " + r.status;
  if (r.ok) unsaved = false;
});
folders(); render();
</script></body></html>"""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--set", default="private", choices=["private", "public", "holdout"])
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--no-open", action="store_true")
    args = ap.parse_args()
    set_dir = EVAL / args.set
    items = build(set_dir)
    paths = {it["id"]: set_dir / it["file"] for it in items}
    page = PAGE.replace("__ITEMS__", json.dumps(items, ensure_ascii=False).replace("</", "<\\/")) \
               .replace("__TYPES__", json.dumps(doc_types(), ensure_ascii=False))

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):  # keep file names out of the terminal log
            pass

        def send(self, code, body: bytes, ctype="text/html; charset=utf-8"):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path == "/":
                return self.send(200, page.encode())
            if self.path.startswith("/file/") and (p := paths.get(unquote(self.path[6:]))) and p.exists():
                return self.send(200, p.read_bytes(), mimetypes.guess_type(p.name)[0] or "application/octet-stream")
            self.send(404, b"not found", "text/plain")

        def do_POST(self):
            if self.path != "/save":
                return self.send(404, b"", "text/plain")
            body = self.rfile.read(int(self.headers["Content-Length"])).decode()
            rows = [json.loads(l) for l in body.splitlines() if l.strip()]
            if {r["id"] for r in rows} != set(paths):
                return self.send(400, b"id mismatch", "text/plain")
            with open(set_dir / "gold.jsonl", "w") as f:
                for r in rows:
                    f.write(json.dumps(r, ensure_ascii=False) + "\n")
            self.send(200, b"ok", "text/plain")

    srv = ThreadingHTTPServer(("127.0.0.1", args.port), H)
    url = f"http://127.0.0.1:{args.port}/"
    print(f"{len(items)} items → {url}  (Ctrl+C to stop)")
    if not args.no_open:
        webbrowser.open(url)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
