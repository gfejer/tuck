---
license: apache-2.0
base_model: Qwen/Qwen3-1.7B
library_name: mlx
pipeline_tag: text-generation
language:
- en
tags:
- mlx
- document-classification
- file-naming
- distillation
---

# Tuck naming model: Qwen3 1.7B (4-bit MLX, fast)

The fast model of **Tuck**, a macOS menu-bar app that renames and files downloaded documents by their content,
entirely on the user's Mac. It is meant for Macs with 8 GB of memory; the default, more accurate model is
[tuck-qwen3-4b-v6-q6g32](https://huggingface.co/<owner>/tuck-qwen3-4b-v6-q6g32). It replaces
[tuck-qwen3-1.7b-v2-q4](https://huggingface.co/<owner>/tuck-qwen3-1.7b-v2-q4): as accurate, with shorter titles.
Given what can be read from a file
(name, source URL, metadata, the first 2,000 characters of text), the model answers with three fields:

```json
{"docType": "invoice", "title": "Electricity supply", "issuer": "Example Energy"}
```

The app builds the file name and the folder from these fields with plain code (the date is the download date, never
the model's). Tuck is free and open source: [github.com/gfejer/tuck](https://github.com/gfejer/tuck).

| | |
|---|---|
| Base model | [Qwen/Qwen3-1.7B](https://huggingface.co/Qwen/Qwen3-1.7B) (Apache 2.0) |
| Fine-tuning | QLoRA with [mlx-lm](https://github.com/ml-explore/mlx-lm) on the 4-bit base: rank 16, all 28 layers, all attention and MLP projections, about 2 epochs of 7,506 examples |
| Shipped form | Adapter fused, quantized to 4 bits, 0.97 GB |
| Languages | English documents come out best; most other languages are hardly tested yet. Titles stay in the document's language |
| Held-out accuracy | 47% of documents with type, title and issuer all right (the 4B model: 58%, the teacher: 64%) |
| Speed, memory | About 0.3 s per document (median, M5 Pro), 1.8 GB at peak |

## Usage

The model only works with the prompt it was trained on. `tuck-model.json` describes how to frame it (chat markers,
prompt version, input length); the empty think block is already part of `afterUser`.

```python
import json
from pathlib import Path
from huggingface_hub import snapshot_download
from mlx_lm import load, generate

model_dir = Path(snapshot_download("<owner>/tuck-qwen3-1.7b-v7s-q4"))
model, tokenizer = load(str(model_dir))
d = json.loads((model_dir / "tuck-model.json").read_text())

system = ('Name the downloaded file. Reply with ONLY a JSON object: '
          '{"docType": "<key>", "title": <string or null>, "issuer": <string or null>}\n'
          'docType keys: invoice, statement, contract, ticket, booking, certificate, form, letter, guide, lecture, '
          'notes, exercise, exam, homework, essay, presentation, book, article, whitepaper, datasheet, manual, spec, '
          'spreadsheet, screenshot, photo, image, other.')
user = '''File name: download.pdf
Source: billing.example-energy.com/documents/download
File type: pdf, 2 pages
Text:
"""
Example Energy Ltd.
Invoice no. EE-2026-104233
Billing period: 1 October 2026 - 31 October 2026
Electricity supply, residential tariff
Total amount due: 48.20 EUR
"""'''

c = d["chat"]
prompt = c["beforeSystem"] + system + c["beforeUser"] + user + c["afterUser"]
print(generate(model, tokenizer, prompt=prompt, max_tokens=d["maxTokens"]))
```

The input lines, in order: `File name:` (browser duplicate suffixes such as ` (1)` removed), `Source:` (host and
path of the download URL, without query), `File type:` (`pdf, N pages`, `docx`, `xlsx`, …), `Document metadata:`
(title, subject, author, company when present), then `Text:` with up to 2,000 characters in triple quotes (marked
`Text (truncated):` when cut), or `Text: (none)`. In the app, decoding is greedy and constrained to the JSON schema
(`title` at most 80 characters, `issuer` at most 60).

## Training

- **Data:** about 7,500 documents. Real public documents: PDFs from the CC-MAIN-2021-31 corpus
  ([Digital Corpora](https://digitalcorpora.org)) and Office files from [Common Crawl](https://commoncrawl.org)
  (many from school and university sites). Synthetic documents written by the teacher model (invoices, receipts,
  statements, tickets, bookings, letters, contracts, forms, course material), some as simulated scans and photos.
  Screenshots of public web pages and a few [Wikimedia Commons](https://commons.wikimedia.org) photos. About a third
  of the documents are in English. Part of the data was run through Apple Vision OCR, so the model has seen real OCR
  noise.
- **Short titles:** labels with a title over 60 characters were left out (except articles, books and papers, whose
  real titles are long), so that the model does not copy the teacher's occasional sentence-long titles.
- **Labels:** distilled from DeepSeek V4.1-Flash (whose terms allow distillation); for part of the documents, a
  majority vote of three runs.
- **No user data:** the author's personal files are used only for evaluation, never for training or labelling.
- **Settings:** learning rate 1e-4, cosine decay, 80 warm-up steps, batch 8, 1,880 steps, loss on the answer only.

## Evaluation

290 real documents with reviewed gold labels: personal files, public documents, and a held-out set of 137 public
documents that was never used for tuning. A document counts as right when the type matches, the title matches
leniently, and the issuer matches. On the held-out set this model gets 47% right; on the personal and public files,
50% – the same as the earlier fast model. Its titles are shorter: on the personal files, 8% of titles are over 50
characters (the earlier model: 15%; the reviewed labels: 6%).

## Limitations

- Built for the Tuck prompt and input format; it is not a general chat model.
- English documents come out best. Most other languages are hardly tested yet, so expect more mistakes there.
- Less accurate than the 4B model, mostly in the issuer. Titles can be too generic or too detailed, and the
  issuer is sometimes the site the file came from rather than the organization that issued it. The app drops an
  issuer that the document never mentions.
- The `screenshot`, `photo` and `image` types are still in the vocabulary, but the app leaves images alone.

## License

Apache 2.0, like the base model. Built with [Qwen3](https://github.com/QwenLM/Qwen3),
[MLX](https://github.com/ml-explore/mlx) and [mlx-lm](https://github.com/ml-explore/mlx-lm).
