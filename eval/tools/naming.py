"""Shared naming-model contract: input rendering, prompt, output parsing, deterministic rules.

Used by the baseline runner and (later) by training-data generation, so both see the exact same input format.
The data (docType vocabulary, prompts, limits, rule data) lives in naming-contract.json, which the app reads too;
the functions are ported to Swift in TuckCore (Naming.swift) – keep both in step (eval/tools/contract_parity.py).
"""
from __future__ import annotations

import json, re, string, unicodedata
from pathlib import Path
from urllib.parse import unquote, urlsplit

CONTRACT_PATH = Path(__file__).resolve().parents[2] / "Sources" / "TuckCore" / "Resources" / "naming-contract.json"
CONTRACT = json.loads(CONTRACT_PATH.read_text())

PROMPT_VERSION = CONTRACT["defaultPromptVersion"]  # see PROMPTS

# docType vocabulary (keys match eval/README.md). Descriptions are for the model.
DOC_TYPES = {t["key"]: t["description"] for t in CONTRACT["docTypes"]}

# Retired keys → their replacement. Older labels, runs and models may still produce them.
# 2026-11-20: receipt → invoice (users don't tell a receipt from an invoice either)
DOC_TYPE_ALIASES = dict(CONTRACT["docTypeAliases"])
# 2026-11-21: the app handles documents only – screenshots, photos and other pictures are left alone (not renamed,
# not moved), so there is nothing to name; a photographed document (receipt, ticket) is still a document
SKIP = frozenset(CONTRACT["skipDocTypes"])

LANG_NAMES = dict(CONTRACT["languageNames"])

# v1: full rules, for untuned models.
# v2: for fine-tuned students. The naming rules live in the weights (learned from the teacher's labels), so the
# prompt only fixes the output format, the type keys and the user language – about a fifth of v1's tokens, which
# makes training and prefill cheaper. Untuned models need v1.
# v3 (2026-11-23): v2 without the user language – it only steered screenshot descriptions, and screenshots get no
# title since the app leaves them alone (documents are titled in their own language).
# Placeholders: ${types} (one "- key: description" line per type), ${keys} (comma-separated keys), ${ulang}.
PROMPTS = tuple(CONTRACT["prompts"])


def system_prompt(user_lang: str = "hu", version: str = PROMPT_VERSION) -> str:
    return string.Template(CONTRACT["prompts"][version]).substitute(
        types="\n".join(f"- {k}: {v}" for k, v in DOC_TYPES.items()),
        keys=", ".join(DOC_TYPES),
        ulang=LANG_NAMES.get(user_lang, user_lang))


_DUP_SUFFIX = re.compile(r"(?: \(\d+\)|-\d)(?=\.[A-Za-z0-9]{1,5}$)")


def clean_file_name(name: str) -> str:
    """Browser artefacts out: URL encoding, ' (1)' / '-1' duplicate suffixes."""
    if "%" in name or "+" in name and " " not in name:
        name = unquote(name.replace("+", " "))
    return _DUP_SUFFIX.sub("", name)


def source_for_prompt(where_froms) -> str | None:
    """Host + path of the source URL; query and fragment dropped (they often carry signed tokens)."""
    if not where_froms:
        return None
    u = where_froms[0]
    if u.startswith("blob:"):
        u = u[5:]
    try:
        p = urlsplit(u)
    except ValueError:
        return None
    if not p.netloc:
        return None
    path = unquote(p.path)
    if len(path) > 120:
        path = path[:120] + "…"
    return p.netloc + path


def is_screenshot(md: dict) -> bool:
    return bool(md.get("isScreenCapture") or md.get("isScreenRecording") or md.get("exifUserComment") == "Screenshot")


def render_input(rec: dict, max_chars: int = 2000) -> str:
    """One `tuck extract` JSONL record → the model's user message."""
    md, ex = rec.get("metadata") or {}, rec.get("extracted") or {}
    lines = [f"File name: {clean_file_name(md.get('fileName') or Path(rec['path']).name)}"]
    if src := source_for_prompt(md.get("whereFroms")):
        lines.append(f"Source: {src}")
    kind = ex.get("kind") or "unknown"
    if ex.get("pageCount"):
        kind += f", {ex['pageCount']} pages"
    lines.append(f"File type: {kind}")
    dm = ex.get("metadata") or {}
    meta = [f'{k} "{v.strip()}"' for k in ("title", "subject", "author", "company") if isinstance(v := dm.get(k), str) and v.strip()]
    if meta:
        lines.append("Document metadata: " + "; ".join(meta))
    if is_screenshot(md):
        lines.append("Screenshot: yes")
    text = (ex.get("text") or "").strip()
    if text:
        cut = text[:max_chars]
        more = " (truncated)" if len(text) > max_chars else ""
        lines.append(f"Text{more}:\n\"\"\"\n{cut}\n\"\"\"")
    else:
        lines.append("Text: (none)")
    return "\n".join(lines)


def messages(rec: dict, user_lang: str = "hu", max_chars: int = 2000, version: str = PROMPT_VERSION):
    return [{"role": "system", "content": system_prompt(user_lang, version)},
            {"role": "user", "content": render_input(rec, max_chars)}]


def _nullable(v):
    if v is None:
        return None
    v = str(v).strip()
    return None if v == "" or v.lower() in ("null", "none", "n/a") else v


def parse_output(raw: str) -> tuple[dict, bool]:
    """Model text → ({docType, title, issuer}, ok). Tolerates <think> blocks, code fences, trailing text."""
    s = re.sub(r"<think>.*?</think>", "", raw, flags=re.S)
    m = re.search(r"\{.*\}", s, flags=re.S)
    obj = None
    if m:
        try:
            obj = json.loads(m.group(0))
        except json.JSONDecodeError:
            # first {...} only
            m2 = re.search(r"\{[^{}]*\}", s, flags=re.S)
            if m2:
                try:
                    obj = json.loads(m2.group(0))
                except json.JSONDecodeError:
                    pass
    if not isinstance(obj, dict):
        return {"docType": "other", "title": None, "issuer": None}, False
    dt = str(obj.get("docType") or "").strip()
    dt = DOC_TYPE_ALIASES.get(dt, dt)
    ok = dt in DOC_TYPES
    return {"docType": dt if ok else "other", "title": _nullable(obj.get("title")),
            "issuer": _nullable(obj.get("issuer"))}, ok


MAX_TITLE, MAX_ISSUER = CONTRACT["maxTitle"], CONTRACT["maxIssuer"]


def json_schema() -> dict:
    """Output schema for constrained decoding (property order = generation order)."""
    return {
        "type": "object",
        "properties": {
            "docType": {"enum": list(DOC_TYPES)},
            "title": {"anyOf": [{"type": "string", "maxLength": MAX_TITLE}, {"type": "null"}]},
            "issuer": {"anyOf": [{"type": "string", "maxLength": MAX_ISSUER}, {"type": "null"}]},
        },
        "required": ["docType", "title", "issuer"],
        "additionalProperties": False,
    }


def gbnf() -> str:
    """The same schema as a llama.cpp GBNF grammar (libllama has no JSON-schema converter in its C API)."""
    types = " | ".join(f'"\\"{k}\\""' for k in DOC_TYPES)
    return "\n".join([
        'root ::= "{" ws "\\"docType\\"" ws ":" ws doctype ws "," ws "\\"title\\"" ws ":" ws title ws ","'
        ' ws "\\"issuer\\"" ws ":" ws issuer ws "}"',
        f"doctype ::= {types}",
        f'title ::= "null" | "\\"" char{{1,{MAX_TITLE}}} "\\""',
        f'issuer ::= "null" | "\\"" char{{1,{MAX_ISSUER}}} "\\""',
        'char ::= [^"\\\\\\x7F\\x00-\\x1F] | "\\\\" (["\\\\/bfnrt] | "u" [0-9a-fA-F]{4})',
        "ws ::= [ \\t\\n]{0,8}",
        "",
    ])


SLIDE_EXTS = frozenset(CONTRACT["slideExtensions"])

# Issuer grounding. A small model readily "recognises" an issuer that the file never mentions (a frequent training
# issuer instead of the real one), so an issuer is kept only if the model's input mentions it. Generic words of an
# organization's name need not appear; well-known acronyms count as mentioned when their full name is.
_GENERIC_ISSUER_WORDS = frozenset(CONTRACT["issuerGenericWords"])
# acronym (folded) → folded fragments of its full name
ISSUER_ALIASES = {k: tuple(v) for k, v in CONTRACT["issuerAliases"].items()}


def fold(s: str) -> str:
    """Lower case without accents (ő → o), for lenient matching."""
    s = unicodedata.normalize("NFKD", s.lower())
    return "".join(c for c in s if not unicodedata.combining(c))


def issuer_grounded(issuer: str, haystack: str) -> bool:
    hay = fold(haystack)
    words = set(re.findall(r"[a-z0-9]+", hay))
    squashed = re.sub(r"[^a-z0-9]", "", hay)  # hosts and file names: "mvm.hu", "citylibrary"

    def seen(t: str) -> bool:
        if t in words:
            return True
        if len(t) >= 4 and (t in squashed or any(w.startswith(t) for w in words)):  # inflected: "Telekomtól"
            return True
        return any(f in hay for f in ISSUER_ALIASES.get(t, ()))

    toks = [t for t in re.findall(r"[a-z0-9]+", fold(issuer)) if t not in _GENERIC_ISSUER_WORDS]
    return all(seen(t) for t in toks)


def apply_rules(pred: dict, rec: dict, max_chars: int = 2000) -> dict:
    """Deterministic overrides that the app applies regardless of the model. `max_chars` must match the input the
    model saw (render_input): the issuer must be grounded in that."""
    out = dict(pred)
    out["docType"] = DOC_TYPE_ALIASES.get(out.get("docType"), out.get("docType"))
    md = rec.get("metadata") or {}
    if is_screenshot(md):
        out["docType"] = "screenshot"
        out["issuer"] = None
    if Path(md.get("fileName") or rec.get("path") or "").suffix.lower() in SLIDE_EXTS:
        out["docType"] = "presentation"
    if out["docType"] in SKIP:
        out["title"] = out["issuer"] = None
        return out
    if out.get("issuer") and not issuer_grounded(out["issuer"], render_input(rec, max_chars)):
        out["issuer"] = None
    if out.get("title"):
        out["title"] = cap_title(out["title"])
    return out


TITLE_TAIL = ",;:–—-/("


def cap_title(t: str) -> str:
    """A title that reaches the length cap was cut there (constrained decoding closes the string at maxLength): back
    to the last word boundary, so the name does not end mid-word."""
    if len(t) < MAX_TITLE:
        return t
    head = t[:MAX_TITLE]
    if not (len(t) > MAX_TITLE and t[MAX_TITLE].isspace()):
        i = max((k for k, ch in enumerate(head) if ch.isspace()), default=-1)
        if i >= MAX_TITLE // 2:
            head = head[:i]
    return head.rstrip().rstrip(TITLE_TAIL).rstrip()
