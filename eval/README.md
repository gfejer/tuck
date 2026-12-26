# Evaluation

How the naming models are compared: accuracy per field, names accepted as they are, latency and memory.

```text
eval/
  tools/     selecting files, running models, scoring
  public/    52 public documents: manifest (URL + SHA-256) and gold labels
  private/   your own files, never committed (git-ignored)
  holdout/   a held-out set, only for comparing finished models (git-ignored)
```

`private/` holds personal files, their text and URLs that may contain signed tokens. It is never committed and never sent
to a service. No gold label may appear in a prompt.

## Running it

```sh
python3.12 -m venv .venv && .venv/bin/pip install mlx-lm
swift build -c release

python3 eval/tools/fetch_public.py fetch                                        # download the public files, check hashes
.build/release/tuck extract eval/public/files > eval/public/extracted.jsonl     # their text and metadata

.venv/bin/python eval/tools/run_model.py --model mlx-community/Qwen3-1.7B-4bit --set public
python3 eval/tools/score.py Qwen3-1.7B-4bit --set public [--by lang|docType|skip] [--errors]
```

- A model of ours needs the prompt it was trained with: `--prompt v3`. The long prompt v1 is for untuned models.
- Runs are saved to `<set>/runs/<name>.jsonl`, with timings and memory in `<name>.meta.json`.
- After a change to the rules, `reapply.py <run>` applies them to a saved run without running the model again.
- `prompts.py` exports finished prompts for other runtimes and imports their raw output, so that everything is scored alike.
- `contract_parity.py` compares the Python and the Swift implementation of the model contract.
- `fetch_public.py add <url>` adds a file. It reports `CHANGED` when the content behind a URL is no longer the same.

To measure on your own files, describe a sample in `eval/private/select_own.json` (see `select_own.py`), extract the text,
and label it with `python3 eval/tools/review.py`, a page served only on this Mac.

A held-out set can be built from a Common Crawl that training did not use (`holdout.py`). Ours has 140 files and is not
published, so that it stays unseen.

## Gold labels

```json
{"id": "own-1a2b3c4d5e", "docType": "invoice", "title": "Electricity supply", "issuer": "Example Energy",
 "lang": "en", "altTitles": ["Electricity bill"], "altIssuers": [], "notes": ""}
```

| Field | Meaning |
|---|---|
| `docType` | One of the types below |
| `title` | A short title in the document's language, or `null` when type and issuer say enough |
| `issuer` | The organization that issued the document, by its short everyday name, or `null`. Never a person. A university only if the document or its URL identifies it |
| `altTitles`, `altIssuers` | Answers that are just as good |
| `lang` | Main language |
| `folder` | Optional: where you would file it. Not scored |

Rules for titles: do not repeat the type; no dates, serial numbers or remains of the file name unless they are the point;
no names of private people; up to about 60 characters. If the content cannot be read, the label is what a person would say
from the file name and the source.

## Scores

- **docType:** exact match. For screenshots, photos and images it is enough to recognize that the file should be skipped.
- **`title=`** matches a label after removing case, accents and punctuation. **`title~`** is lenient: token F1 of at least
  0.6, or character similarity of at least 0.85.
- **issuer:** match without legal forms (Ltd, Inc., GmbH). A shorter form and an acronym of the full name also count.
- **`accept=`** and **`accept~`:** type, title and issuer all right, with the strict or the lenient title.

`accept~` is the number to compare, on documents only (`--by skip`). It is stricter than a person: of one early run it
accepted 41%, while a review by hand accepted 54% as they were and 86% after a small edit. Differences below about 5 points
are within the noise between two training runs.

## Document types

| Key | Used for |
|---|---|
| `invoice` | invoice, bill, pro forma invoice, receipt, payment confirmation |
| `statement` | bank or balance statement |
| `contract` | contract, agreement, terms and conditions |
| `ticket`, `booking` | travel or event ticket, boarding pass; confirmation of a stay or an appointment |
| `certificate` | certificate, diploma, official confirmation |
| `form` | a form, filled in or not |
| `letter` | letter, official notice |
| `guide` | information sheet, instructions, requirements, curriculum |
| `lecture`, `notes` | lecture notes by the teacher; one's own notes or summaries |
| `exercise`, `exam`, `homework` | problem set; test or exam; submitted work |
| `essay` | essay, analysis |
| `presentation` | every slide file |
| `book`, `article` | book, textbook or chapter; news, blog or research article |
| `whitepaper`, `datasheet` | brochure, catalogue, product overview; technical data of a part |
| `manual`, `spec` | user manual, technical documentation; requirements, project brief |
| `spreadsheet` | table, measurements |
| `screenshot`, `photo`, `image` | recognized so that Tuck can leave the name alone |
| `other` | nothing above fits |
