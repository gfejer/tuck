# Training

How the naming models were made: public and synthetic documents, labelled by a large "teacher" model, used to fine-tune a
small one. **No personal files are used.** `teacher.py` refuses anything from `eval/private/`, and the evaluation sets are
only for measuring.

```text
train/
  tools/        collecting documents, labelling, building datasets, training
  configs/      one training configuration per run
  model-cards/  the cards published with the weights
  sources/ corpus/ data/ adapters/ models/    git-ignored: lists of URLs, documents, datasets, weights
```

## Steps

1. **PDFs from the web** (`cc_pdf.py`): a stratified sample of the CC-MAIN-2021-31 PDF corpus by language, length, host
   and whether the file is a scan, with extra course material. The first sample had 3,176 files from 2,540 hosts. `meta` and
   `select` build the list from a fixed seed, `fetch` downloads only the chosen files.
2. **Office files from the web** (`cc_office.py`): found through Common Crawl's columnar index, one range request per
   file. 842 files in the first round.
3. **Screenshots and images** (`shots.py`, `commons.py`): only so that the model learns what to skip.
4. **Synthetic documents** (`synth.py`): invoices, statements, tickets, contracts, letters and student papers, which are
   rare on the web. The teacher writes the content with invented people. `tuck-datagen` turns it into real files, including
   simulated scans and phone photos, so the OCR errors are real too. About 3,500 files for $3.50.
5. **Labels** (`teacher.py`): DeepSeek V4.1-Flash sees 6,000 characters, the student 2,000. For v6 each
   document was labelled twice, a third time where the two answers differed, and the majority won. The two runs differed
   for 49%, mostly in the wording of the title. Documents added for v7 were labelled once.
6. **Dataset** (`dataset.py build`): drops low-confidence labels, near duplicates and anything overlapping the evaluation
   sets. It caps each type and host, gives 30% of the files a meaningless name, and applies the app's own output rules to
   the targets.
7. **Training** (`configs/*.yaml`): QLoRA with mlx-lm, rank 16, all layers, loss on the answer only, about two epochs.
8. **Fuse and quantize:** `mlx_lm fuse --dequantize`, then `mlx_lm convert -q`, then
   `eval/tools/model_descriptor.py <model> --prompt v3`.

```sh
.venv/bin/python -m mlx_lm lora -c train/configs/qlora-qwen3-4b-v6.yaml
```

## Results

`accept~` on documents, in percent (see [`eval/README.md`](../eval/README.md)). *Own + public* has 153 documents, *held-out*
137. No prompt, rule or label was tuned on the held-out set. It did decide between the variants below, so the best number is
slightly optimistic.

| Model | own + public | held-out | median ms | size |
|---|---|---|---|---|
| Teacher, DeepSeek V4.1-Flash | – | 64 | – | – |
| **Qwen3 4B v6, 6 bits** (*Accurate*) | 54 | **58** | 833 | 3.3 GB |
| Qwen3 4B v6, 4 bits | 53 | 50 | 674 | 2.4 GB |
| Qwen3 4B v7 (more web documents), 6 bits | 54 | 54 | 818 | 3.3 GB |
| Qwen3.5 9B v6, 6 bits | 61 | 55 | 1606 | 7.3 GB |
| Qwen3 4B v4, 4 bits | 58 | 47 | 662 | 2.4 GB |
| **Qwen3 1.7B v7s, 4 bits** (*Fast*) | 50 | 47 | 331 | 1.0 GB |
| Qwen3 1.7B v2, 4 bits | 51 | 47 | 313 | 0.9 GB |

On all 195 files, screenshots and images included, fine-tuning took the 1.7B from 10 to 36 in the first run and to 45 with
better data and output rules. The best untuned model reached 35.

## What we learned

- **Better labels and rules helped, a bigger student did not.** The 9B won on our own files and not on the held-out set, at
  twice the size and half the speed.
- **Small models invent issuers.** Keeping an issuer only if the file mentions it removed 13 wrong ones and no right one.
  11% of the training targets named an issuer the student could not see, which had taught it to invent.
- **More text did not help.** 3,500 characters instead of 2,000 changed nothing on long documents and was 12% slower.
- **Quantization matters more than expected.** The 4B loses 5–8 points on the held-out set at 4 bits and none at 6. The
  1.7B loses nothing at 4 bits. At 3 bits the 1.7B loses 13–20 points and the 4B no longer works.
- **Fusing the adapter nearly doubles the speed** at the same accuracy.
- **Watch the empty think block.** The chat template of Qwen3-4B-2507 puts one in front of every answer but not into the
  generation prompt. Quantized, the model stumbles over writing it. `run_model.py` and the app put it into the prompt.
- **Titles are as long as the labels.** Prompts did not shorten them; dropping targets above 60 characters did.
- **Thinking is not worth it here.** The untuned 1.7B went from 12 to 19 and became 15 times slower.
- **The model does not know when it is wrong,** except for the issuer, where its confidence is a usable signal.
- **Check prompts against the gold labels.** Early teacher prompts contained 19 example strings that were also gold labels.
  They were replaced, and teacher scores from before that are slightly too high.
- **A learning rate of 1e-4 diverges on the 4B;** 5e-5 is stable.

## Teacher

DeepSeek's terms explicitly allow training other models on its output. V4.1-Flash with little thinking was as good as V4-Pro
on the public set (73 and 69) for a quarter of the price, about $0.53 per 1,000 files. Only public and synthetic documents
are sent to it.

## Practical notes

- `data.commoncrawl.org` answers 403 to too many parallel requests; four threads with back-off work. Cut WARC records by
  their `Content-Length`.
- Wikimedia rate-limits full-size files; use the 1280 px thumbnails from the API.
- DeepSeek limits parallel requests when the balance is low.
- The 4B takes about 6.5 hours to train on an M5 Pro, the 1.7B about 4.
