#!/usr/bin/env python3
"""Synthetic documents for the types that public web data lacks: personal paperwork (invoices, receipts,
statements, tickets, bookings, certificates, letters, contracts), student documents (problem sets, exams, notes,
homework, essays, slides, spreadsheets) and screenshots of apps.

  .venv/bin/python train/tools/synth.py plan [--batch g1] [--n 1600] [--seed 1]  → train/sources/synth-plan[-<batch>].jsonl
  .venv/bin/python train/tools/synth.py generate [--batch g1] [--model deepseek-flash] [--limit N] [--workers 32]
                                                                          → train/corpus/synth/gen/<id>.json
  .venv/bin/python train/tools/synth.py render [--limit N]               → train/corpus/synth/files/<id>/<name>

The teacher writes the document as HTML (→ PDF through WebKit's print path, optionally a simulated scan or phone
photo of the printout, or a screenshot) or as structured content for real docx/pptx/xlsx files. The files then go
through the same `tuck extract` as everything else, so the model sees exactly the app's input format, including
OCR noise. The generator's intended label is kept only as a cross-check: training labels come from the separate
labeling pass (teacher.py) on the extracted text, the same way as for real files.
All personal data in the documents is invented by the generator.
"""
from __future__ import annotations

import argparse, json, os, plistlib, random, subprocess, sys, threading, time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import teacher  # noqa: E402  (API call, pricing)

TRAIN = Path(__file__).resolve().parents[1]
ROOT = TRAIN.parent
PLAN = TRAIN / "sources" / "synth-plan.jsonl"
OUT = TRAIN / "corpus" / "synth"
GEN = OUT / "gen"
FILES = OUT / "files"
DATAGEN = ROOT / ".build" / "release" / "tuck-datagen"

# Batches: g1 = the first, broad set (CATALOG weights); g2 = more of the types the first student (v1) got wrong most on
# the eval set or saw least in training, with extra app-screenshot situations. Each batch has its own plan file and
# id prefix, so batches add up in the same gen/ and files/ directories.
BATCHES = {
    "g1": {"prefix": "syn", "weights": None, "extra": {}},
    # g3 (2026-11-23, v6): more course material (~17% of the v4 training data), plus
    # teacher-made information (guide) and data tables in every form they arrive in
    "g3": {"prefix": "syn3", "weights": {
        "exercise": 120, "exam": 80, "notes": 100, "homework": 50, "spec": 70, "essay": 70, "lecture": 50,
        "presentation": 40, "guide": 60, "spreadsheet": 60},
        "formats": {"spreadsheet": [("xlsx", 0.45), ("csv", 0.35), ("pdf", 0.2)],
                    "presentation": [("pptx", 0.5), ("pdf", 0.5)], "lecture": [("pptx", 0.3), ("pdf", 0.7)]},
        "extra": {
            "exercise": ["language-class handout with vocabulary or grammar tasks (gap fill, word formation)",
                         "speaking exam practice: topics with questions to talk about",
                         "a unit of an English coursebook with reading, vocabulary and discussion tasks",
                         "a worksheet for a video or a reading, with true/false or open questions",
                         "university practice sheet (gyakorlat) with definitions and problems, typeset in LaTeX",
                         "homework problem sheet from a university course page, with a submission deadline"],
            "exam": ["university midterm (ZH) typeset in LaTeX: course name, date, time limit, Neptun code box, problems",
                     "language exam mock test (Cambridge, ECL, Origó, LanguageCert, ISESOL) with numbered parts",
                     "high school test paper (témazáró) with points per task"],
            "notes": ["worked-out answers to a list of essay questions for an exam",
                      "vocabulary list for a language exam (synonyms, phrasal verbs, collocations)",
                      "a student's summary of algorithms, formulas or definitions before a test",
                      "exam preparation summary with worked solutions, made by a tutor or a student",
                      "notes copied together from websites about a topic, with the links"],
            "spec": ["a student's specification of their programming homework: goal of the program, input, output, data structures",
                     "a group project assignment with requirements, milestones and grading",
                     "thesis or project topic description (szakdolgozat-kiírás, témakiírás)"],
            "essay": ["analysis of a painting, building or other artwork for school", "creative writing for literature class "
                      "(a short story, a diary entry of a character, an alternative ending)", "a book report (olvasónapló)",
                      "a reflective essay for a university course"],
            "lecture": ["university lecture slides made with LaTeX beamer, exported to PDF"],
            "presentation": ["a student's presentation exported to PDF: title page with name and class, then bullet points"],
            "spreadsheet": ["readings logged by a sensor or device (time series)", "GPS track points exported from a device",
                            "lab measurement data with a few columns", "a reading list or book list kept as a table",
                            "a class grade book", "a sports or training log"],
        }},
    "g2": {"prefix": "syn2", "weights": {
        "screenshot": 300, "receipt": 120, "invoice": 120, "exam": 80, "exercise": 80, "notes": 70, "homework": 60,
        "lecture": 50, "presentation": 40, "certificate": 50, "letter": 40, "form": 40, "ticket": 40, "statement": 30,
        "booking": 30, "contract": 20, "spreadsheet": 30},
        "extra": {"screenshot": [
            "a code editor (VS Code, Xcode, IntelliJ, PyCharm) with a project open", "a terminal with a command and its output (ssh, git, pip, brew, docker, make)",
            "a spreadsheet app (Excel, Numbers, Google Sheets) with data", "a flight search or booking page (Google Flights, Skyscanner, Wizz Air, Ryanair)",
            "a product page of a webshop", "a parcel tracking page (GLS, MPL, DPD, Foxpost, Packeta)", "an online banking account overview",
            "a team chat (Slack, Teams, Discord) channel", "a video call (Zoom, Teams, Meet) with shared slides", "a file manager (Finder, Explorer) listing",
            "an AI chat assistant conversation", "a GitHub repository, issue or pull request page", "a Stack Overflow question",
            "an LMS page (Moodle, Canvas, Teams assignment) with a deadline", "a math tool (WolframAlpha, Desmos, GeoGebra, MATLAB) with a result or plot",
            "a circuit simulator or CAD tool (LTspice, Multisim, Fusion 360, KiCad)", "a slide editor (Keynote, PowerPoint, Google Slides)",
            "a design tool (Figma, Photoshop, Canva)", "a news article page", "a stock, crypto or currency chart",
            "a social media post or tweet", "a login, two-factor or captcha prompt", "a PDF viewer showing a page of a document",
            "a smartphone app screen (food delivery, ride hailing, fitness, banking)", "an online form being filled in (government portal, application)",
            "a music or podcast player", "a game launcher or store page (Steam, Epic)", "a dictionary or translator page",
        ], "receipt": [
            "electronics or clothing store receipt (MediaMarkt, Euronics, H&M, Decathlon)", "bakery, market or kiosk receipt",
            "hardware or garden store receipt (OBI, Praktiker, Bauhaus)", "online order payment receipt e-mail (Apple, Google Play, Steam, Airbnb)",
            "taxi, Bolt or Uber ride receipt", "vending machine, car wash or parking garage receipt",
        ]}},
}

# docType → (weight, {lang: share}, [(format, share)], [scenario hints])
# Formats: pdf (born-digital), scan (scanned printout → image-only PDF), photo (phone photo of paper → JPEG),
# screenshot (app/web UI → PNG), html (web page or e-mail saved as .html), docx, pptx, xlsx.
CATALOG = {
    "invoice": (150, {"hu": 0.6, "en": 0.27, "de": 0.13}, [("pdf", 0.8), ("scan", 0.1), ("photo", 0.1)], [
        "utility bill: electricity, gas, water, district heating, waste collection (e.g. MVM, E.ON, Főtáv, FV, FKF; abroad: EDF, British Gas, Vattenfall)",
        "telecom or internet bill: mobile, home internet, TV (e.g. Telekom, Yettel, One, Digi; abroad: Vodafone, O2, Deutsche Telekom)",
        "online shop invoice for a product (e.g. eMAG, Alza, Media Markt, Libri, IKEA, Decathlon, Amazon, Apple Store)",
        "subscription or software invoice (e.g. Spotify, Netflix, Microsoft 365, Adobe, JetBrains, GitHub, a web hosting company)",
        "invoice from a small business or freelancer for a service (car repair, plumber, translation, web design, tutoring, accounting), made with an invoicing app (e.g. Számlázz.hu, Billingo)",
        "food delivery or ride invoice (Wolt, foodora, Bolt, Uber)",
        "pro forma invoice (díjbekérő) or advance invoice for a course, camp, membership or event",
        "insurance premium invoice or car-related invoice (tyre change, service, parking)",
    ]),
    "receipt": (120, {"hu": 0.6, "en": 0.3, "de": 0.1}, [("photo", 0.5), ("pdf", 0.35), ("html", 0.15)], [
        "till receipt from a supermarket or drugstore (Spar, Tesco, Lidl, Aldi, Penny, dm, Rossmann; abroad: Sainsbury's, REWE, Carrefour) – Hungarian ones in the NAV cash register format (NYUGTA, AP number, ÁFA codes)",
        "fuel station receipt (MOL, OMV, Shell)",
        "restaurant or café bill",
        "online payment confirmation (SimplePay, Barion, PayPal, Stripe receipt e-mail) for a purchase or donation",
        "pharmacy receipt", "parking or public transport payment confirmation",
    ]),
    "statement": (70, {"hu": 0.65, "en": 0.35}, [("pdf", 0.85), ("scan", 0.15)], [
        "monthly bank account statement (OTP, K&H, Erste, MBH, Raiffeisen, UniCredit, CIB, Granit; abroad: Revolut, Wise, Barclays, N26)",
        "credit card statement", "savings or securities account statement", "loan account statement",
        "annual pension or health fund statement (nyugdíjpénztár, egészségpénztár)",
    ]),
    "ticket": (80, {"hu": 0.55, "en": 0.45}, [("pdf", 0.7), ("screenshot", 0.15), ("photo", 0.15)], [
        "train ticket (MÁV, GYSEV, ÖBB, Deutsche Bahn, Trenitalia) with route and seat",
        "long-distance bus ticket (Volánbusz, FlixBus, RegioJet)",
        "flight boarding pass or e-ticket (Wizz Air, Ryanair, Lufthansa, KLM)",
        "concert, festival, theatre or sports ticket (Jegy.hu, Tixa, InterTicket, Eventim, Ticketmaster)",
        "cinema ticket (Cinema City)", "museum or zoo admission ticket", "public transport pass (BKK monthly pass)",
    ]),
    "booking": (70, {"hu": 0.55, "en": 0.45}, [("pdf", 0.55), ("html", 0.25), ("screenshot", 0.2)], [
        "hotel booking confirmation (Booking.com, Szallas.hu, a hotel's own e-mail)",
        "Airbnb reservation", "doctor's or lab appointment confirmation (private clinic, EESZT, Medicover, Doktor24)",
        "car rental reservation", "restaurant table reservation", "government office appointment (kormányablak, okmányiroda)",
        "course or exam registration confirmation (language exam, driving test)",
    ]),
    "certificate": (70, {"hu": 0.7, "en": 0.3}, [("pdf", 0.6), ("scan", 0.4)], [
        "student status certificate (hallgatói jogviszony-igazolás) from a university's Neptun system",
        "language exam certificate (ECL, Origó, BME, IELTS, Cambridge)", "school-leaving certificate (érettségi bizonyítvány) or school report",
        "medical certificate or fitness for work/sport (alkalmassági, orvosi igazolás)", "vaccination certificate",
        "employer's certificate (munkáltatói igazolás) or income certificate", "course completion certificate (online course, training, ECDL)",
        "certificate of residence, tax residency or no criminal record (erkölcsi bizonyítvány)",
    ]),
    "letter": (80, {"hu": 0.75, "en": 0.25}, [("pdf", 0.5), ("scan", 0.4), ("docx", 0.1)], [
        "letter from the tax authority (NAV) about a tax return, a payment notice or a decision",
        "municipal decision (önkormányzati határozat) on a benefit, a permit or a local tax",
        "bank or insurance notice to a customer (change of terms, claim decision, card renewal)",
        "school or university notice to a student or parent (admission decision, exam results, disciplinary)",
        "employer letter (job offer, salary change, termination)", "landlord or housing association letter (common cost change)",
        "court or police notification, fine for a traffic offence", "a utility company's letter about a meter reading or debt",
    ]),
    "contract": (60, {"hu": 0.75, "en": 0.25}, [("docx", 0.4), ("pdf", 0.4), ("scan", 0.2)], [
        "employment contract (munkaszerződés)", "apartment rental contract", "mobile or internet service contract",
        "car sale contract (gépjármű adásvételi szerződés)", "service or freelance contract (megbízási/vállalkozási szerződés)",
        "student work agreement through a school cooperative (diákszövetkezet)", "loan or credit agreement", "NDA",
    ]),
    "form": (50, {"hu": 0.7, "en": 0.3}, [("pdf", 0.5), ("docx", 0.3), ("scan", 0.2)], [
        "application form (scholarship, dormitory, course, job)", "tax or benefit form (filled in or blank)",
        "registration or enrolment form (school, sports club, camp)", "parental consent form for a school trip",
        "change of data request (address, bank account)", "complaint or warranty claim form",
    ]),
    "exercise": (90, {"hu": 0.72, "en": 0.28}, [("pdf", 0.5), ("docx", 0.4), ("scan", 0.1)], [
        "university problem set for a course (mathematics, physics, programming, electronics, economics)",
        "high school worksheet (math, physics, chemistry, biology, history, Hungarian literature, grammar, English)",
        "lab sheet or measurement guide", "practice tasks before a test", "homework assignment sheet with tasks and deadline",
    ]),
    "exam": (70, {"hu": 0.72, "en": 0.28}, [("pdf", 0.5), ("scan", 0.4), ("docx", 0.1)], [
        "university midterm (ZH) or final exam paper, possibly with solutions", "high school test paper (témazáró, dolgozat)",
        "school-leaving exam (érettségi) paper of a given subject, year and session",
        "language exam practice paper", "entrance or competition exam (OKTV, felvételi)",
    ]),
    "notes": (80, {"hu": 0.75, "en": 0.25}, [("docx", 0.55), ("pdf", 0.35), ("photo", 0.1)], [
        "a student's lecture notes on a topic", "worked-out exam topics (tételek kidolgozva)", "summary or cheat sheet before an exam",
        "notes from a book or reading", "personal to-do or planning notes", "meeting notes",
    ]),
    "homework": (70, {"hu": 0.72, "en": 0.28}, [("docx", 0.5), ("pdf", 0.45), ("xlsx", 0.05)], [
        "solved problem set handed in by a student", "lab report (mérési jegyzőkönyv)", "programming assignment documentation",
        "group project report", "thesis chapter or seminar paper of the student",
    ]),
    "essay": (50, {"hu": 0.8, "en": 0.2}, [("docx", 0.7), ("pdf", 0.3)], [
        "literary analysis (verselemzés, novellaelemzés)", "argumentative essay", "history essay", "university course essay",
        "application or motivation letter-style essay",
    ]),
    "presentation": (70, {"hu": 0.72, "en": 0.28}, [("pptx", 0.8), ("pdf", 0.2)], [
        "a student's presentation for class (kiselőadás) on a topic", "project presentation of a team",
        "a talk at a club or company meeting", "thesis defence slides",
    ]),
    "lecture": (40, {"hu": 0.7, "en": 0.3}, [("pptx", 0.45), ("pdf", 0.55)], [
        "university lecture slides of a course (week N)", "teacher's slides for a high school lesson", "a teacher's lecture notes handout",
    ]),
    "guide": (0, {"hu": 0.75, "en": 0.25}, [("pdf", 0.6), ("docx", 0.4)], [
        "topic list and requirements for a high school test (témazáró követelmények)",
        "guidelines and criteria for analysing a poem or writing an essay", "course requirements and grading rules of a university subject (tárgykövetelmény)",
        "exam schedule and room assignment for a course", "a teacher's information sheet for a class trip or project week",
    ]),
    "spec": (30, {"hu": 0.6, "en": 0.4}, [("docx", 0.5), ("pdf", 0.5)], [
        "project assignment description (feladatkiírás) for a course or thesis", "software requirements specification",
        "a client's brief for a website or app",
    ]),
    "spreadsheet": (40, {"hu": 0.65, "en": 0.35}, [("xlsx", 1.0)], [
        "measurement data from a lab", "household budget", "grade book or attendance list", "inventory or price list",
        "timetable or shift schedule", "survey results",
    ]),
    "screenshot": (160, {"hu": 0.55, "en": 0.45}, [("screenshot", 1.0)], [
        "a chat conversation (Messenger, WhatsApp, Discord, Teams, iMessage)", "an error dialog or crash message on macOS or Windows",
        "a terminal or code editor with an error or test output", "a game screen (Minecraft, chess, a strategy game)",
        "a banking app transfer confirmation", "an e-mail inbox or an open e-mail", "a calendar week view",
        "a university portal page (Neptun course list, Moodle quiz result, exam schedule)", "map directions or a route planner",
        "a shopping cart or order confirmation page", "a video player page", "system settings or an app's preferences",
        "a social media post with comments", "a flight or train search result", "a spreadsheet or chart",
        "a weather forecast", "an online exam or quiz result", "a recipe page", "a timetable or class schedule",
    ]),
}

SYSTEM = """You write realistic documents that will be turned into real files (PDF, scans, photos, screenshots, docx, pptx, xlsx) to train a small model that names downloaded files. Make each document look like the real thing a person in that country would receive, download or make – real layout conventions, real-world terminology, plausible numbers, dates in 2024–2026, the usual boilerplate. Use real company and institution names when they fit (they are the issuers the model must learn), but invent all personal data (names, addresses, IDs, account numbers). Write correct, natural language in the requested language (Hungarian with all accents: ő, ű, á, é…).

Reply with ONLY a JSON object:
{
  "fileName": "<the name the file would have on disk: often unhelpful, as real ones are – e.g. 'szamla_3001234567.pdf', 'Document (2).pdf', 'scan0004.pdf', 'Dokumentum1.docx', 'IMG_2231.jpg', 'Kepernyofoto…'; must end with the right extension>",
  "sourceUrl": "<plausible download URL if it came from a website, web mail or portal, else null>",
  "author": "<document metadata author or null>",
  "docTitle": "<document metadata title or null – often null or junk like 'Microsoft Word - Dokumentum1'>",
  "content": <format-specific, see below>,
  "label": {"docType": "<key>", "title": "<string or null>", "issuer": "<string or null>"}
}

content by format:
- pdf, scan, photo, html: a complete HTML document (string) with inline CSS. For pdf/scan/photo: A4 print layout (body width ~ 180mm; use page-break-before for later pages; tables, logos as styled text). For photo: a single paper page or a small receipt (narrow, ~80mm wide, monospace for till receipts). For html: a web page or e-mail as saved from a browser.
- screenshot: a complete HTML document (string) that renders the screen at the given viewport size: realistic UI chrome (window title bar, app sidebar, browser tabs and address bar, or macOS menu bar), with the content. No images; draw everything with HTML/CSS and text.
- docx: {"header": str|null, "footer": str|null, "blocks": [{"h": 1-3, "text": str} | {"p": str} | {"list": [str]} | {"table": [[str]]}]}
- pptx: {"slides": [{"title": str, "bullets": [str], "notes": str|null}]}
- xlsx: {"sheets": [{"name": str, "rows": [[str|number]]}]}
- csv: {"separator": ";" or "," or "\t", "rows": [[str|number]]} – a data table saved as text (.csv or .txt)

label – how the file should be named, following these rules: docType from {types}; title = short content title in the document's language (screenshots: a short Hungarian description of what is visible – the app or site and the subject, 2–6 words), never repeating the type or the issuer, no dates or IDs unless they are the content (exam year), no private person's name; issuer = short everyday name of the issuing organization (no legal suffix) or null for personal/student documents, papers and screenshots.

Length: 1–3 pages of real content for documents (receipts and tickets shorter, contracts and notes longer), 6–14 slides, 20–80 spreadsheet rows. Do not write placeholders like "Lorem ipsum" or "[Name]"."""


def plan_path(batch: str) -> Path:
    return PLAN if batch == "g1" else PLAN.with_name(f"synth-plan-{batch}.jsonl")


def plan(n: int, seed: int, batch: str = "g1") -> list[dict]:
    rng = random.Random(seed)
    b = BATCHES[batch]
    weights = b["weights"] or {dt: w for dt, (w, *_) in CATALOG.items()}
    total = sum(weights.values())
    rows = []
    for dt, (_, langs, formats, hints) in CATALOG.items():
        k = round(n * weights.get(dt, 0) / total)
        hints = hints + b["extra"].get(dt, [])
        formats = b.get("formats", {}).get(dt, formats)
        for i in range(k):
            lang = rng.choices(list(langs), list(langs.values()))[0]
            fmt = rng.choices([f for f, _ in formats], [s for _, s in formats])[0]
            spec = {"id": f"{b['prefix']}-{dt[:4]}-{i:04d}", "docType": dt, "lang": lang, "format": fmt,
                    "hint": rng.choice(hints), "variety": rng.randint(1, 10**6), "batch": batch}
            if fmt == "screenshot":
                spec["viewport"] = rng.choice([[1440, 900], [1280, 800], [1512, 982], [900, 640], [700, 520], [1100, 760]])
                spec["uiLang"] = lang
            rows.append(spec)
    rng.shuffle(rows)
    return rows


def cmd_plan(a):
    rows = plan(a.n, a.seed, a.batch)
    path = plan_path(a.batch)
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    c = Counter((r["docType"]) for r in rows)
    print(f"{len(rows)} specs → {path}\n{dict(c)}\n{dict(Counter(r['format'] for r in rows))}\n"
          f"{dict(Counter(r['lang'] for r in rows))}", file=sys.stderr)


LANG = {"hu": "Hungarian", "en": "English", "de": "German"}


def user_prompt(s: dict) -> str:
    lines = [f"Document type: {s['docType']}", f"Situation: {s['hint']}", f"Language: {LANG[s['lang']]}",
             f"Format: {s['format']}"]
    if s["format"] == "screenshot":
        lines.append(f"Viewport: {s['viewport'][0]}×{s['viewport'][1]} CSS px; UI language: {LANG[s['uiLang']]}")
    if s["format"] in ("scan", "photo"):
        lines.append("It will be printed and scanned/photographed, so keep it to what is on paper.")
    lines.append(f"Variation seed: {s['variety']} – pick a different issuer, person, place, subject and details than "
                 f"the most obvious choice; make this one distinct.")
    return "\n".join(lines)


def cmd_generate(a):
    key = os.environ.get("DEEPSEEK_API_KEY") or sys.exit("DEEPSEEK_API_KEY is not set")
    specs = [json.loads(l) for l in plan_path(a.batch).open()]
    gen = Path(a.gen_dir)
    gen.mkdir(parents=True, exist_ok=True)
    todo = [s for s in specs if not (gen / f"{s['id']}.json").exists()]
    if a.limit:
        todo = todo[: a.limit]
    sys_prompt = SYSTEM.replace("{types}", ", ".join(teacher.naming.DOC_TYPES))
    lock, usd, n_ok, n_bad = threading.Lock(), [0.0], [0], [0]

    def one(s):
        body = {"model": a.model, "messages": [{"role": "system", "content": sys_prompt},
                                              {"role": "user", "content": user_prompt(s)}],
                "response_format": {"type": "json_object"}, "max_tokens": 12000, "stream": False,
                "thinking": {"type": "disabled"}}
        for attempt in range(3):  # Flash occasionally returns broken JSON for long HTML strings
            raw, usage, ms = teacher.post(body, key)
            try:
                obj = json.loads(raw)
            except json.JSONDecodeError as e:
                err = e
                continue
            if isinstance(obj, dict) and "content" in obj and "fileName" in obj:
                break
            err = ValueError("missing fields")
        else:
            raise err
        peak = teacher.is_peak(teacher.datetime.now(teacher.timezone.utc))
        obj["_spec"], obj["_usage"], obj["_model"], obj["_version"] = s, usage, a.model, s.get("batch", "g1")
        (gen / f"{s['id']}.json").write_text(json.dumps(obj, ensure_ascii=False, indent=1))
        return teacher.cost(usage, a.model, peak)

    with ThreadPoolExecutor(a.workers) as ex:
        futs = {ex.submit(one, s): s for s in todo}
        for fut in as_completed(futs):
            with lock:
                try:
                    usd[0] += fut.result()
                    n_ok[0] += 1
                except Exception as e:
                    n_bad[0] += 1
                    print(f"\nFAIL {futs[fut]['id']}: {str(e)[:160]}", file=sys.stderr)
                print(f"\r{n_ok[0] + n_bad[0]}/{len(todo)} failed {n_bad[0]} ${usd[0]:.3f}", end="", file=sys.stderr, flush=True)
    print(f"\ndone: {n_ok[0]} ok, {n_bad[0]} failed, ${usd[0]:.3f}", file=sys.stderr)


# ---------------------------------------------------------------------------------------------------------- render

def write_docx(c: dict, path: Path, author, title):
    import docx
    d = docx.Document()
    sec = d.sections[0]
    if c.get("header"):
        sec.header.paragraphs[0].text = c["header"]
    if c.get("footer"):
        sec.footer.paragraphs[0].text = c["footer"]
    for b in c.get("blocks", []):
        if "h" in b:
            d.add_heading(str(b.get("text", "")), level=max(1, min(3, int(b["h"]))))
        elif "p" in b:
            d.add_paragraph(str(b["p"]))
        elif "list" in b:
            for item in b["list"]:
                d.add_paragraph(str(item), style="List Bullet")
        elif "table" in b and b["table"]:
            rows = b["table"]
            cols = max(len(r) for r in rows)
            t = d.add_table(rows=len(rows), cols=cols)
            t.style = "Table Grid"
            for i, r in enumerate(rows):
                for j, v in enumerate(r):
                    t.cell(i, j).text = str(v)
    d.core_properties.author = author or ""
    d.core_properties.title = title or ""
    d.save(path)


def write_pptx(c: dict, path: Path, author, title):
    from pptx import Presentation
    p = Presentation()
    for i, s in enumerate(c.get("slides", [])):
        layout = p.slide_layouts[0 if i == 0 and not s.get("bullets") else 1]
        sl = p.slides.add_slide(layout)
        sl.shapes.title.text = str(s.get("title", ""))
        if s.get("bullets") and len(sl.placeholders) > 1:
            tf = sl.placeholders[1].text_frame
            tf.text = str(s["bullets"][0])
            for b in s["bullets"][1:]:
                tf.add_paragraph().text = str(b)
        if s.get("notes"):
            sl.notes_slide.notes_text_frame.text = str(s["notes"])
    p.core_properties.author = author or ""
    p.core_properties.title = title or ""
    p.save(path)


def write_xlsx(c: dict, path: Path, author, title):
    import openpyxl
    wb = openpyxl.Workbook()
    wb.remove(wb.active)
    for sh in c.get("sheets", []) or [{"name": "Sheet1", "rows": []}]:
        ws = wb.create_sheet(str(sh.get("name") or "Sheet1")[:31])
        for r in sh.get("rows", []):
            ws.append([v if isinstance(v, (int, float)) else str(v) for v in r])
    wb.properties.creator = author or ""
    wb.properties.title = title or ""
    wb.save(path)


def set_plist_xattr(path: Path, name: str, value):
    blob = plistlib.dumps(value, fmt=plistlib.FMT_BINARY)
    subprocess.run(["xattr", "-wx", f"com.apple.metadata:{name}", blob.hex(), str(path)], check=True)


def fix_ext(name: str, ext: str) -> str:
    name = name.replace("/", "_").strip() or "document"
    stem = name.rsplit(".", 1)[0] if "." in name[-6:] else name
    return f"{stem}{ext}"


def cmd_render(a):
    gens = sorted(Path(a.gen_dir).glob("*.json"))
    files = Path(a.files_dir)
    todo = [g for g in gens if not (files / g.stem).exists()]
    if a.limit:
        todo = todo[: a.limit]
    tmp = OUT / "tmp"
    tmp.mkdir(parents=True, exist_ok=True)
    jobs, finish = [], {}
    ok = bad = 0
    for g in todo:
        obj = json.loads(g.read_text())
        s, c = obj["_spec"], obj.get("content")
        fmt = s["format"]
        rng = random.Random(s["variety"])
        try:
            if fmt in ("docx", "pptx", "xlsx"):
                dst = files / s["id"] / fix_ext(obj["fileName"], "." + fmt)
                dst.parent.mkdir(parents=True, exist_ok=True)
                {"docx": write_docx, "pptx": write_pptx, "xlsx": write_xlsx}[fmt](c, dst, obj.get("author"), obj.get("docTitle"))
                finish[str(dst)] = (obj, dst, fmt)
                ok += 1
                continue
            if fmt == "csv":
                ext = ".txt" if str(obj["fileName"]).lower().endswith(".txt") else ".csv"
                dst = files / s["id"] / fix_ext(obj["fileName"], ext)
                dst.parent.mkdir(parents=True, exist_ok=True)
                sep = c.get("separator") or ";"
                dst.write_text("\n".join(sep.join(str(v) for v in row) for row in c["rows"]) + "\n")
                finish[str(dst)] = (obj, dst, fmt)
                ok += 1
                continue
            html = tmp / f"{s['id']}.html"
            html.write_text(c if isinstance(c, str) else json.dumps(c))
            if fmt == "html":
                dst = files / s["id"] / fix_ext(obj["fileName"], ".html")
                dst.parent.mkdir(parents=True, exist_ok=True)
                dst.write_text(html.read_text())
                finish[str(dst)] = (obj, dst, fmt)
                ok += 1
            elif fmt == "screenshot":
                w, h = s["viewport"]
                out = tmp / f"{s['id']}.png"
                jobs.append({"kind": "screenshot", "html": str(html), "out": str(out), "width": w, "height": h, "scale": 2})
                finish[str(out)] = (obj, None, fmt)
            else:
                pdf = tmp / f"{s['id']}.pdf"
                jobs.append({"kind": "pdf", "html": str(html), "out": str(pdf)})
                if fmt == "pdf":
                    finish[str(pdf)] = (obj, None, fmt)
                else:
                    out = tmp / f"{s['id']}-{fmt}.{'pdf' if fmt == 'scan' else 'jpg'}"
                    jobs.append({"kind": "scan", "pdf": str(pdf), "out": str(out), "dpi": rng.choice([120, 150, 200]),
                                 "seed": s["variety"], "pages": 3})
                    finish[str(out)] = (obj, None, fmt)
        except Exception as e:
            bad += 1
            print(f"FAIL {s['id']}: {e}", file=sys.stderr)
    if jobs:
        jp = tmp / "jobs.jsonl"
        jp.write_text("".join(json.dumps(j) + "\n" for j in jobs))
        proc = subprocess.run([str(DATAGEN), "render", str(jp)], capture_output=True, text=True)
        for line in proc.stdout.splitlines():
            res = json.loads(line)
            if res["out"] not in finish:
                continue
            obj, _, fmt = finish[res["out"]]
            if not res["ok"]:
                bad += 1
                print(f"FAIL {obj['_spec']['id']}: {res.get('error')}", file=sys.stderr)
                del finish[res["out"]]
                continue
            ext = Path(res["out"]).suffix
            dst = files / obj["_spec"]["id"] / fix_ext(obj["fileName"], ext)
            dst.parent.mkdir(parents=True, exist_ok=True)
            Path(res["out"]).rename(dst)
            finish[res["out"]] = (obj, dst, fmt)
            ok += 1
    for obj, dst, fmt in finish.values():
        if dst is None or not dst.exists():
            continue
        if obj.get("sourceUrl") and fmt not in ("scan", "photo", "screenshot"):
            teacher_url = str(obj["sourceUrl"])
            subprocess.run(["xattr", "-wx", "com.apple.metadata:kMDItemWhereFroms",
                            plistlib.dumps([teacher_url], fmt=plistlib.FMT_BINARY).hex(), str(dst)], check=True)
        if fmt == "screenshot" and random.Random(obj["_spec"]["variety"]).random() < 0.8:
            set_plist_xattr(dst, "kMDItemIsScreenCapture", True)
            set_plist_xattr(dst, "kMDItemScreenCaptureType", "window")
    print(f"done: {ok} ok, {bad} failed", file=sys.stderr)


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("plan")
    s.add_argument("--batch", default="g1", choices=list(BATCHES))
    s.add_argument("--n", type=int, default=1600)
    s.add_argument("--seed", type=int, default=1)
    s.set_defaults(f=cmd_plan)
    s = sub.add_parser("generate")
    s.add_argument("--batch", default="g1", choices=list(BATCHES))
    s.add_argument("--model", default="deepseek-flash", choices=list(teacher.PRICES))  # chosen 2026-11-19
    s.add_argument("--limit", type=int)
    s.add_argument("--workers", type=int, default=32)
    s.add_argument("--gen-dir", default=str(GEN))
    s.set_defaults(f=cmd_generate)
    s = sub.add_parser("render")
    s.add_argument("--limit", type=int)
    s.add_argument("--gen-dir", default=str(GEN))
    s.add_argument("--files-dir", default=str(FILES))
    s.set_defaults(f=cmd_render)
    a = p.parse_args()
    a.f(a)


if __name__ == "__main__":
    main()
