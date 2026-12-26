#!/usr/bin/env python3
"""Teacher labels for the training set: a large model (DeepSeek API, OpenAI-compatible) labels extracted files with
the same fields as the gold set, following the rules in eval/README.md.

  python3 train/tools/teacher.py label --input EXTRACTED.jsonl --out OUT.jsonl [--model deepseek-v4-pro]
      [--thinking off|low|high] [--chars 6000] [--workers 32] [--limit N]   (default: deepseek-flash, low)

  Teacher check on the public eval set (scored like any other run):
  python3 train/tools/teacher.py label --input eval/public/extracted.jsonl --out eval/public/runs/teacher-pro.jsonl
  python3 eval/tools/score.py teacher-pro --set public

Relabel after a prompt change, with a majority vote over independent runs (the teacher is not deterministic):
  python3 train/tools/teacher.py label --input X/extracted.jsonl --out X/labels-t8-r1.jsonl --ids IDS.txt   (r2, r3 …)
  python3 train/tools/teacher.py vote --out X/labels.jsonl X/labels-t8-r1.jsonl X/labels-t8-r2.jsonl …

Input: `tuck extract` JSONL. Output: one line per file in the run format of eval/tools/run_model.py (`pred` after the
deterministic rules, so score.py works), plus `teacher` (all fields the teacher returned) and `usage`.
Resumable: ids already in OUT are skipped. Needs DEEPSEEK_API_KEY.

Never run this on eval/private/ (personal files must not leave the machine) – the tool refuses such paths.
"""
from __future__ import annotations

import argparse, json, os, re, sys, threading, time, urllib.error, urllib.request
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "eval" / "tools"))
import naming  # noqa: E402

API = "https://api.deepseek.com/chat/completions"
TEACHER_VERSION = "t8"  # t3: shorter, more general screenshot descriptions; t4: receipt merged into invoice, slides;
# t5, t6 (2026-11-21): photo/image descriptions from Vision labels – dropped the same day; t7: documents only –
# screenshots, photos and images get no title (the app leaves them alone), no titleEn; t8 (2026-11-23): invoice title
# = category, issuer forms and the university-identifiable rule, course-material and spreadsheet boundaries
# (the wording of one example was changed after the labelling runs)
# USD per 1M tokens: (cache hit, cache miss, output) at peak; off-peak is half (api-docs.deepseek.com, 2026-11).
PRICES = {"deepseek-v4-pro": (0.044, 1.32, 3.96), "deepseek-flash": (0.006, 0.30, 1.20)}
PEAK_UTC = [(1, 4), (6, 10)]  # weekdays

DISPLAY = {  # Hungarian display names – the teacher needs them to judge whether a title repeats the type
    "invoice": "Számla", "statement": "Kivonat", "contract": "Szerződés", "ticket": "Jegy",
    "booking": "Foglalás", "certificate": "Igazolás", "form": "Űrlap", "letter": "Levél", "guide": "Tájékoztató",
    "lecture": "Előadás", "notes": "Jegyzet", "exercise": "Feladatsor", "exam": "Dolgozat", "homework": "Házi feladat",
    "essay": "Esszé", "presentation": "Prezentáció", "book": "Könyv", "article": "Cikk", "whitepaper": "Ismertető",
    "datasheet": "Adatlap", "manual": "Kézikönyv", "spec": "Specifikáció", "spreadsheet": "Táblázat",
    "screenshot": "Képernyőkép", "photo": "Fotó", "image": "Kép", "other": "Egyéb",
}

SYSTEM = """You label downloaded files to create training data for a small on-device model that names files. You see what the small model will see: file name, source URL (if any), file type, document metadata and the extracted text (PDF text layer, or OCR of scanned pages and images). Reply with ONLY a JSON object.

The app builds the new file name from a template: "{download date} {DocType} - {title} - {issuer}.{ext}", for example
  "2026-11-18 Számla - Villamos energia - MVM.pdf", "2026-11-18 Dolgozat - Kémia 2 – 1. ZH - SZTE.pdf", "2026-11-18 Cikk - Attention Is All You Need.pdf".
The date comes from the download, the type name from docType (shown in the user's language). So the title and issuer must read well in that template.

## Output
{"docType": "<key>", "title": "<string>" or null, "issuer": "<string>" or null, "lang": "<ISO 639-1>" or null, "genre": "<few words>", "confidence": "high" | "medium" | "low"}

## docType – exactly one key
{types}

Boundaries:
- invoice covers every bill and proof of purchase: invoices (számla, Rechnung, facture, díjbekérő), utility and telecom bills, till slips and receipts (nyugta), payment confirmations ("Payment received").
- letter vs guide: a letter or notice is addressed to a recipient (Tisztelt …, Dear …, official decision/határozat, notification). A guide is general information for anyone (leaflet, how-to, bill explainer, conditions notice/hirdetmény, rules, curriculum, course requirements, regulations meant to be followed).
- Course material: lecture = the teacher's slides or notes that explain the subject; exercise = problems or tasks to do (problem set, worksheet, lab sheet, speaking or writing prompts, a coursebook unit with tasks); exam = a test paper (midterm/ZH, final, school-leaving/érettségi, language exam, mock or practice test), past papers and their solutions included; homework = a student's own solved or submitted work (solutions, report, code documentation, thesis by the user); notes = material written to learn from: lecture notes, summaries, vocabulary lists, worked-out exam topics or essay questions (tételek), an exam-preparation summary with worked solutions; essay = one piece of writing by a student: essay, literary or art analysis (elemzés), composition, creative writing or a story written for school; presentation = slides an individual made for a talk, also when exported to PDF (title page, then short bullet points page by page); a slide file (pptx, key, odp) is always a presentation.
- spec = requirements specification, project brief, tender specification, and the specification of a homework or project assignment – even when the student wrote it; the solved homework itself is homework.
- Teacher-made information is a guide, not notes: course requirements, topic lists for a test, assessment criteria, guidelines for analysing a text.
- article = newspaper, magazine, blog or scientific paper, newsletter, published thesis or study by someone else; book = a whole book, textbook or reading chapter; whitepaper = product or company brochure, catalog, marketing material, flyer; manual = user manual, installation guide, technical documentation, schematic.
- spreadsheet = a table of data, whatever the file type: xlsx/csv/ods, measurement data in a text file, a spreadsheet printed to PDF, a list kept as a table.
- form = a form to fill in or a filled-in form (application, declaration, tax form, registration sheet); the instructions for filling it in (kitöltési útmutató) are a guide.
- ticket = an e-ticket, boarding pass or itinerary, also when it shows the price paid.
- Things outside the list (meeting minutes, laws, municipal decisions, court rulings, annual or financial reports, price lists, menus, timetables, event programmes, posters): pick the closest key if one fits naturally (a price list or timetable published for customers → guide; an event poster → whitepaper; a municipal decision sent to a person → letter), otherwise "other". Put the precise kind into "genre".

## title
A short content title, at most ~60 characters (a published paper or book title may be longer – keep it).
- Language: the document's own language. Never translate it.
- Capitalization: a document that has its own title (paper, book, article, report, form name) keeps it as written; otherwise write a descriptive title in sentence case (Hungarian: only the first word and proper nouns capitalized).
- Never repeat the document type or the issuer: invoice from MVM → "Villamos energia", not "Villamosenergia-számla" or "MVM áramszámla"; a guide → "Családi pótlék igénylése", not "Tájékoztató a családi pótlék igényléséről".
- What the title should say, by type: invoice → what the bill is for, as a short category of 1–4 words ("Villamos energia", "Mobil-előfizetés", "Nyomtatópatronok", "Garden tools", "Vízvezeték-szerelés"): several items → their common category, never a list of the items; a single product → its plain name without brand codes, model or part numbers, sizes or quantities ("microSD card", not "SanDisk Ultra 64GB SDSQUNR-064G-GN3MN"); normal capitalization even if the bill is printed in capitals. A till receipt for ordinary shopping or a restaurant bill where the store name says it all → null. statement → the account ("Bankszámla", "Lakáshitel", "Savings account"). ticket → route or event ("Budapest – Szeged", "Lyon – Turin", "Sziget Fesztivál"). booking → place or service ("Hotel Lido, Siófok", "Fogorvosi időpont"). contract → subject ("Gépjármű-adásvételi szerződés" is fine when that is the document's own title; "Software license agreement"). certificate → what it certifies ("Hallgatói jogviszony", "Angol középfokú nyelvvizsga"). form → the form's name ("W-8BEN", "Lakcímbejelentő lap"). letter → the matter ("Parkolási pótdíj"). Course material → subject plus which part ("Kémia 2 – 1. ZH", "Analízis 2 – 5. gyakorlat", "Matematika érettségi 2019 május"); the subject as the document writes it, never guessed. article/book → its title.
- No dates, invoice or order numbers, IDs, or file-name debris ("(1)", "final_v2", "scan0001") – unless they are the content (exam year/session, a form's code like "W-8BEN", the model a manual or datasheet is about).
- A file name that names a topic (not a code or a date) is often the user's own title for the file: use it when the text agrees or offers nothing better ("Present perfect practice.docx" with gap-fill sentences → "Present perfect practice").
- A course or subject name may be in the title. The name of a private person never (not the student, not the customer, not the author of notes).
- Screenshot ("Screenshot: yes" or a screen capture of an app or web page), photo or image: title null – the app leaves these files alone. A photographed or scanned document (receipt, ticket, letter, handwritten notes) is not a photo: label it as that document.
- If the text is unreadable (handwriting, garbage text layer), give what a person would name it from the file name and source; lower the confidence.

## issuer
The short, everyday name of the organization that issued the document: "MVM", "SZTE", "Telekom", "Vodafone", "ATO", "Debreceni Egyetem", "Ferencváros" – without legal suffixes (Zrt., Kft., Inc., GmbH…), without "Nyrt.", without department names unless that is how people refer to it.
- The name as people say it, the way the organization writes it in its logo or header: "Hetzner", not "Hetzner Online GmbH, Gunzenhausen"; no city, branch, address or OCR noise ("Kovács Gumiszerviz", not "KOVÁCS GUMISZERVIZ ÉS AUTÓJAVÍTÓ BT. SZEGED"); normal capitalization unless the brand itself is written in capitals (MVM, OTP).
- Only when an organization actually issued it: invoice, statement, certificate, contract, ticket, booking, letter, official guide or form, university exam or course material, datasheet, manual, whitepaper.
- University exam, exercise sheet, lecture or course page → the university, but only when the document or its source identifies it (a header or logo text, a university course code, a source host such as math.elte.hu or inf.u-szeged.hu). Not identifiable → null; do not guess it from the subject name.
- null for: worksheets by a school teacher, own notes, own homework and its specification (even when the header names the university), essays, presentations, scientific papers and articles (the journal is not the issuer), books, templates between private persons.
- A private person is never an issuer. If the issuing organization is not identifiable, null.
- An official guide or form → the authority named in the document (a tax office, a ministry, the municipality). The website, portal or bank the file was downloaded from is not the issuer unless the document itself comes from it; if the document names no organization, null.
- For invoices and receipts the issuer is the seller (not the buyer, not the payment provider).

## Other fields
- lang: main language of the document text (ISO 639-1: "hu", "en", "de"…); null for an image without text.
- genre: a few English words for the precise kind ("utility bill", "meeting minutes", "lab sheet", "municipal decree", "event poster").
- confidence: "high" if the content clearly supports all fields, "medium" if a field is a judgement call, "low" if the text is unreadable, too short or the type is a guess.

OCR text of Hungarian documents often has ő/ű replaced by ó/ö/o and ú/ü/u ("Fizetendó", "Müszaki"), and old PDFs may show õ/û or ı/ő instead of ő/ű. Always write correct Hungarian in your output ("Fizetendő", "Műszaki").

## Examples
{examples}"""

EXAMPLES = [
    ("""File name: szamla_2026_10.pdf
Source: www.mvm.hu/ugyfelszolgalat/szamlak
File type: pdf, 4 pages
Text:
\"\"\"
MVM Next Energiakereskedelmi Zrt. ... Villamosenergia-számla ... Számla sorszáma: 3001234567 ... Elszámolási időszak: 2026.09.01-2026.09.30 ... Fizetendő összeg: 12 345 Ft ...
\"\"\"""",
     {"docType": "invoice", "title": "Villamos energia", "issuer": "MVM", "lang": "hu", "genre": "utility bill", "confidence": "high"}),
    ("""File name: zh1_2023osz_megoldas.pdf
Source: www.chem.u-szeged.hu/oktatas/kemia2
File type: pdf, 3 pages
Text:
\"\"\"
Szegedi Tudományegyetem ... Kémia 2 ... 1. zárthelyi dolgozat ... 2023. október 12. ... Megoldások ... 1. feladat ...
\"\"\"""",
     {"docType": "exam", "title": "Kémia 2 – 1. ZH megoldás", "issuer": "SZTE", "lang": "hu", "genre": "midterm with solutions", "confidence": "high"}),
    ("""File name: analizis_zh2_2022.pdf
File type: pdf, 2 pages
Text:
\"\"\"
Analízis 1 – 2. zárthelyi dolgozat, 2022. december 1. Munkaidő: 90 perc. Név: … Neptun-kód: … 1. Számítsa ki a következő határértéket …
\"\"\"""",
     {"docType": "exam", "title": "Analízis 1 – 2. ZH 2022", "issuer": None, "lang": "hu", "genre": "midterm (university not identifiable)", "confidence": "high"}),
    ("""File name: hf_spec_v2.docx
File type: docx
Text:
\"\"\"
Webfejlesztés – beadandó feladat specifikációja. Hallgató: Szabó Anna. 1. Feladat: könyvtári kölcsönzés-nyilvántartó program. A program nyilvántartja a könyveket és az olvasókat … 2. Bemenet … 3. Kimenet …
\"\"\"""",
     {"docType": "spec", "title": "Könyvtári kölcsönzés-nyilvántartó", "issuer": None, "lang": "hu", "genre": "homework specification by the student", "confidence": "high"}),
    ("""File name: meresek.txt
File type: txt
Text:
\"\"\"
Idő (s);Hőmérséklet (°C);Nyomás (kPa) 0;21,4;101,2 10;23,9;101,5 20;27,1;101,9 30;30,6;102,4 …
\"\"\"""",
     {"docType": "spreadsheet", "title": "Hőmérséklet- és nyomásmérés", "issuer": None, "lang": "hu", "genre": "measurement data table", "confidence": "high"}),
    ("""File name: Screenshot 2026-11-18 at 20.41.54.png
File type: image
Screenshot: yes
Text:
\"\"\"
Pull requests · Fix flaky upload test #482 · All checks have failed · 1 failing check · ci / test (macos-15) Failing after 3m · Merge pull request
\"\"\"""",
     {"docType": "screenshot", "title": None, "issuer": None, "lang": "en", "genre": "code review page", "confidence": "high"}),
    ("""File name: IMG_4021.jpeg
File type: image
Text: (none)""",
     {"docType": "photo", "title": None, "issuer": None, "lang": None, "genre": "photo", "confidence": "medium"}),
    ("""File name: 07_eloadas_rekurzio.pdf
File type: pdf, 38 pages
Document metadata: author "Kovács Péter"
Text:
\"\"\"
Algoritmusok és adatszerkezetek – 7. előadás: Rekurzió ... Tartalom ... Faktoriális ... Fibonacci ...
\"\"\"""",
     {"docType": "lecture", "title": "Algoritmusok és adatszerkezetek – Rekurzió", "issuer": None, "lang": "hu", "genre": "lecture slides", "confidence": "high"}),
    ("""File name: receipt.pdf
Source: dashboard.stripe.com/receipts/payment/…
File type: pdf, 1 pages
Text:
\"\"\"
Receipt from Notion Labs, Inc. Receipt #2841-1934 Amount paid $10.00 Date paid Nov 3, 2026 Payment method Visa – 4242 Summary Notion Plus (monthly) $10.00
\"\"\"""",
     {"docType": "invoice", "title": "Notion Plus subscription", "issuer": "Notion", "lang": "en", "genre": "payment receipt", "confidence": "high"}),
    ("""File name: INV-20431.pdf
File type: pdf, 1 pages
Text:
\"\"\"
GREENLEAF GARDEN SUPPLIES LTD 14 Mill Road, Leeds INVOICE INV-20431 Bill to: … QTY DESCRIPTION 2 FISKARS PRUNING SHEARS P92 1 GARDENA HOSE REEL 2635-20 3 TERRACOTTA POT 30CM Subtotal £74.20 VAT £14.84 Total £89.04
\"\"\"""",
     {"docType": "invoice", "title": "Garden tools", "issuer": "Greenleaf Garden Supplies", "lang": "en", "genre": "shop invoice", "confidence": "high"}),
    ("""File name: hirdetmeny_lakossagi_szamlak_20260901.pdf
Source: www.otpbank.hu/static/portal/sw/file/
File type: pdf, 12 pages
Text:
\"\"\"
OTP Bank Nyrt. Hirdetmény a lakossági bankszámlák díjairól, jutalékairól és költségeiről Hatályos: 2026. szeptember 1-től ...
\"\"\"""",
     {"docType": "guide", "title": "Lakossági bankszámlák díjai", "issuer": "OTP Bank", "lang": "hu", "genre": "bank fee schedule", "confidence": "high"}),
    ("""File name: jegyzokonyv_2021_06_24.pdf
Source: www.example-kozseg.hu/onkormanyzat/testuleti-ulesek
File type: pdf, 9 pages
Text:
\"\"\"
JEGYZŐKÖNYV Készült Példafalva Község Önkormányzata Képviselő-testületének 2021. június 24-én megtartott nyilvános üléséről ...
\"\"\"""",
     {"docType": "other", "title": "Képviselő-testületi ülés jegyzőkönyve", "issuer": "Példafalva Önkormányzata", "lang": "hu", "genre": "meeting minutes", "confidence": "medium"}),
]


def system_prompt() -> str:
    types = "\n".join(f"- {k} ({DISPLAY[k]}): {v}" for k, v in naming.DOC_TYPES.items())
    ex = "\n\n".join(f"Input:\n{i}\nOutput:\n{json.dumps(o, ensure_ascii=False)}" for i, o in EXAMPLES)
    return SYSTEM.replace("{types}", types).replace("{examples}", ex)


# ------------------------------------------------------------------------------------------------------- calling

def is_peak(t: datetime) -> bool:
    return t.weekday() < 5 and any(lo <= t.hour < hi for lo, hi in PEAK_UTC)


def call(model: str, thinking: str, user: str, key: str) -> tuple[str, dict, float]:
    body = {"model": model, "messages": [{"role": "system", "content": system_prompt()}, {"role": "user", "content": user}],
            "response_format": {"type": "json_object"}, "max_tokens": 4000 if thinking != "off" else 400, "stream": False}
    if thinking == "off":
        body["thinking"] = {"type": "disabled"}
    else:
        body["thinking"] = {"type": "enabled"}
        body["reasoning_effort"] = thinking
    return post(body, key)


def post(body: dict, key: str, tries: int = 5) -> tuple[str, dict, float]:
    """One chat completion with retries → (content, usage, ms). Blank content (JSON mode failure) is retried."""
    data = json.dumps(body).encode()
    err = None
    for attempt in range(tries):
        t0 = time.perf_counter()
        try:
            req = urllib.request.Request(API, data=data, headers={"Authorization": f"Bearer {key}",
                                                                  "Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=600) as r:
                resp = json.loads(r.read())
            text = resp["choices"][0]["message"].get("content") or ""
            if text.strip():
                return text, resp.get("usage") or {}, (time.perf_counter() - t0) * 1000
            err = "empty content"
        except urllib.error.HTTPError as e:
            err = f"HTTP {e.code}: {e.read()[:200]!r}"
            if e.code in (400, 401, 402, 403, 422):
                raise RuntimeError(err) from None
        except Exception as e:  # timeouts, connection resets
            err = repr(e)
        time.sleep(min(60, 2 ** attempt * 2))
    raise RuntimeError(err)


def cost(usage: dict, model: str, peak: bool) -> float:
    hit, miss, out = PRICES[model]
    f = 1.0 if peak else 0.5
    return f * (usage.get("prompt_cache_hit_tokens", 0) * hit + usage.get("prompt_cache_miss_tokens", 0) * miss
                + usage.get("completion_tokens", 0) * out) / 1e6


def parse(raw: str) -> tuple[dict | None, bool]:
    try:
        obj = json.loads(raw)
    except json.JSONDecodeError:
        return None, False
    if not isinstance(obj, dict):
        return None, False
    ok = obj.get("docType") in naming.DOC_TYPES
    for k in ("title", "issuer", "lang"):
        obj[k] = naming._nullable(obj.get(k))
    if not ok:
        obj["docType"] = "other"
    return obj, ok


def cmd_label(a):
    inp = Path(a.input).resolve()
    out = Path(a.out).resolve()
    private = (ROOT / "eval" / "private").resolve()
    if private in inp.parents or private in out.parents:
        sys.exit("refusing: eval/private/ holds personal files that must never be sent to an external service")
    key = os.environ.get("DEEPSEEK_API_KEY")
    if not key:
        sys.exit("DEEPSEEK_API_KEY is not set")

    only = {l.split()[0] for l in Path(a.ids).open() if l.strip()} if a.ids else None
    recs = []
    for line in inp.open():
        r = json.loads(line)
        rid = Path(r["path"]).parent.name
        if only is None or rid in only:
            recs.append((rid, r))
    # The output is append-only; a relabel appends a newer row for the id, and readers keep the last row per id.
    last = {}
    if out.exists():
        last = {l["id"]: l for l in map(json.loads, out.open())}
    redo = set(a.redo_doctype or [])
    done = {i for i, l in last.items()
            if not ((l.get("teacher") or {}).get("docType") in redo and l.get("teacherVersion") != TEACHER_VERSION)}
    todo = [(rid, r) for rid, r in recs if rid not in done]
    if a.limit:
        todo = todo[: a.limit]
    print(f"{len(todo)} to label ({len(done)} already in {out.name}), model {a.model}, thinking {a.thinking}",
          file=sys.stderr)
    out.parent.mkdir(parents=True, exist_ok=True)
    lock = threading.Lock()
    stats = {"n": 0, "fail": 0, "usd": 0.0, "hit": 0, "miss": 0, "out": 0}

    def one(rid, r):
        user = naming.render_input(r, a.chars)
        peak = is_peak(datetime.now(timezone.utc))
        raw, usage, ms = call(a.model, a.thinking, user, key)
        obj, ok = parse(raw)
        model_pred = {k: (obj or {}).get(k) for k in ("docType", "title", "issuer")} if obj else \
            {"docType": "other", "title": None, "issuer": None}
        row = {"id": rid, "pred": naming.apply_rules(model_pred, r, a.chars), "modelPred": model_pred, "parseOk": ok, "raw": raw,
               "teacher": obj, "ms": round(ms, 1), "usage": usage, "usd": round(cost(usage, a.model, peak), 6),
               "model": a.model, "thinking": a.thinking, "chars": a.chars, "teacherVersion": TEACHER_VERSION}
        return row

    t0 = time.perf_counter()
    with out.open("a") as f, ThreadPoolExecutor(a.workers) as ex:
        futs = {ex.submit(one, rid, r): rid for rid, r in todo}
        for fut in as_completed(futs):
            with lock:
                try:
                    row = fut.result()
                except Exception as e:
                    stats["fail"] += 1
                    print(f"\nFAIL {futs[fut]}: {e}", file=sys.stderr)
                    continue
                f.write(json.dumps(row, ensure_ascii=False) + "\n")
                f.flush()
                stats["n"] += 1
                stats["usd"] += row["usd"]
                u = row["usage"]
                stats["hit"] += u.get("prompt_cache_hit_tokens", 0)
                stats["miss"] += u.get("prompt_cache_miss_tokens", 0)
                stats["out"] += u.get("completion_tokens", 0)
                print(f"\r{stats['n']}/{len(todo)}  failed {stats['fail']}  ${stats['usd']:.3f}", end="",
                      file=sys.stderr, flush=True)
    n = max(1, stats["n"])
    print(f"\ndone in {time.perf_counter() - t0:.0f} s: {stats['n']} labeled, {stats['fail']} failed, "
          f"${stats['usd']:.3f} (${stats['usd'] / n * 1000:.2f} per 1000), tokens/file: cache hit {stats['hit'] // n}, "
          f"miss {stats['miss'] // n}, out {stats['out'] // n}", file=sys.stderr)


def vote_key(v) -> str:
    return " ".join(re.sub(r"[^\w]+", " ", naming.fold(v)).split()) if isinstance(v, str) else ""


def cmd_vote(a):
    """Field-by-field majority over the runs: docType first, then title and issuer among the runs that agree on it.
    Ties go to the earlier run. The voted row is appended to OUT (readers keep the last row per id)."""
    runs = [{l["id"]: l for l in map(json.loads, Path(r).open())} for r in a.runs]
    stats = Counter()
    with Path(a.out).open("a") as f:
        for rid in runs[0]:
            rows = [r[rid] for r in runs if rid in r and r[rid].get("parseOk") and isinstance(r[rid].get("teacher"), dict)]
            if not rows:
                stats["no usable run"] += 1
                continue
            dt = Counter(l["teacher"]["docType"] for l in rows).most_common(1)[0][0]
            same = [l for l in rows if l["teacher"]["docType"] == dt]
            t = {"docType": dt}
            for k in ("title", "issuer"):
                best = Counter(vote_key(l["teacher"].get(k)) for l in same).most_common(1)[0][0]
                t[k] = next(l["teacher"].get(k) for l in same if vote_key(l["teacher"].get(k)) == best)
            base = next((l for l in same if vote_key(l["teacher"].get("title")) == vote_key(t["title"])), same[0])
            teacher = {**base["teacher"], **t}
            agree = sum(all(vote_key(l["teacher"].get(k)) == vote_key(t[k]) for k in ("title", "issuer"))
                        and l["teacher"]["docType"] == dt for l in rows)
            stats[f"{agree}/{len(rows)} agree"] += 1
            row = {**{k: v for k, v in base.items() if k not in ("pred", "raw")},  # pred/raw belong to one run only
                   "teacher": teacher, "modelPred": t, "votes": len(rows), "agree": agree,
                   "usd": round(sum(l.get("usd", 0) for l in rows), 6)}
            f.write(json.dumps(row, ensure_ascii=False) + "\n")
    print(dict(sorted(stats.items())), file=sys.stderr)


def cmd_merge(a):
    """Append a run's rows to the labels file for ids without a current-version label (single-run labeling of new
    files; voted relabels are appended by `vote`)."""
    out = Path(a.out)
    last = {l["id"]: l for l in map(json.loads, out.open())} if out.exists() else {}
    rows = {l["id"]: l for l in map(json.loads, Path(a.run).open())}  # the run's last row per id
    todo = [r for i, r in rows.items()
            if r.get("teacherVersion") == TEACHER_VERSION and last.get(i, {}).get("teacherVersion") != TEACHER_VERSION]
    with out.open("a") as f:
        for r in todo:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    print(f"{len(todo)} rows appended to {out.name} ({len(rows) - len(todo)} already had a {TEACHER_VERSION} label)",
          file=sys.stderr)


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("label")
    s.add_argument("--input", required=True)
    s.add_argument("--out", required=True)
    s.add_argument("--model", default="deepseek-flash", choices=list(PRICES))
    s.add_argument("--thinking", default="low", choices=["off", "low", "high"])
    s.add_argument("--chars", type=int, default=6000)
    s.add_argument("--workers", type=int, default=32)
    s.add_argument("--limit", type=int)
    s.add_argument("--ids", help="text file: label only these ids (one per line)")
    s.add_argument("--redo-doctype", nargs="*", help="relabel files whose last label has this docType and an older "
                                                     "teacher version (after a rule change)")
    s.set_defaults(f=cmd_label)
    s = sub.add_parser("vote", help="majority vote over relabel runs, appended to the labels file")
    s.add_argument("--out", required=True)
    s.add_argument("runs", nargs="+")
    s.set_defaults(f=cmd_vote)
    s = sub.add_parser("merge", help="append a run's labels for ids without a current-version label")
    s.add_argument("--out", required=True)
    s.add_argument("run")
    s.set_defaults(f=cmd_merge)
    s = sub.add_parser("prompt", help="print the system prompt")
    s.set_defaults(f=lambda a: print(system_prompt()))
    a = p.parse_args()
    a.f(a)


if __name__ == "__main__":
    main()
