# Architecture

How Tuck gets from a finished download to a proposed name, why it is built this way, and what we ran into. Numbers were
measured on an M5 Pro in November and December 2026.

## From download to proposal

```text
download finished (FSEvents on the watched folder)
  1. what kind of file is it?      extension, file type, a look at the header   → FileKind
  2. text, for documents/images    PDF text layer, Office XML, OCR if needed    → TextExtractor
  3. what is the document?         the local model: docType, title, issuer      → NamingModel
  4. checks on the answer          the issuer must occur in the file, …         → Naming.applyRules
  5. date, name, folder            plain code                                   → FileNamer, Filing
  → proposal under the menu-bar icon → you accept or edit → rename, move, undo log
```

- **The model only decides what a document is.** Date, extension, file name cleaning and folders are plain code.
- **The model contract is data.** Types, prompts and rules live in `naming-contract.json`, read by the app and by the
  Python tools. `contract_parity.py` checks that both build the same prompt and apply the same rules, byte for byte.
- **The runtime can be swapped.** The app talks to a `NamingModel` protocol; MLX is one implementation.
- **Nothing moves without a yes.** Documents are proposed as they arrive. Other files move only through *Tidy up*.

## Decisions

| Topic | Decision | Reason |
|---|---|---|
| Model | Own fine-tuned Qwen3 4B, and a 1.7B for Macs with 8 GB | Apple's Foundation Models do not support all of Tuck's languages; the best untuned small model got about a third of the names right |
| Runtime | MLX-Swift with constrained JSON decoding | Same weights and numerics as in training and evaluation; faster than llama.cpp; constrained decoding costs nothing |
| Date in the name | The download date, at the end | The document's own date is often ambiguous. Finder cuts long names in the middle, and at the end the date puts recurring documents in order |
| Title language | The document's language, never translated | Only the type and the folders follow the language you choose |
| Photos and screenshots | Never renamed | Their descriptions were right about 30% of the time |
| Folders | By format first, documents by content | A subfolder per issuer is experimental: the folder is then right for 74% of documents instead of 85% |
| Distribution | Outside the App Store, not sandboxed | A sandboxed version would need folder access by bookmark |
| Updates | One small file in this repository, read on request; weekly only if turned on | Nothing goes online unasked, and a better model does not need a new version of the app |

## Knowing when a download is finished

Temporary names are ignored, only direct children of the folder count, and the size must stay the same for 1.5 s.

- **Safari** writes into a package, `x.pdf.download/x.pdf`, and moves the file out at the end.
- **Chrome** goes from `.com.google.Chrome.*` to `Unconfirmed 123.crdownload` to the final name.
- **Firefox** creates an empty placeholder with a random name plus `<name>.part`, then renames.
- Known gap: a program that writes straight to the final name and pauses for longer than 1.5 s looks finished.

A new download is a new path. Opening a file writes an extended attribute (`com.apple.lastuseddate#PS`) and saving
replaces the inode, and both raise events, so a known path counts as modified, not as new.

A document that is already open follows the rename: Preview and TextEdit update their window and save to the new place.

## Date and source

- The source URL is read from the `kMDItemWhereFroms` attribute itself. Spotlight is still empty right after a download.
  AirDrop, Messages and files saved from Safari's PDF viewer have none.
- The download date is the earliest of the quarantine time stamp, Safari's date and the date added. Sandboxed apps
  replace the quarantine when they save (`0083;<time saved>;Preview;`), and `0081;00000000;;` means no date.
- Screenshots carry `kMDItemIsScreenCapture`, recordings `kMDItemIsScreenRecording`. Screenshots sent from an iPhone only
  have the EXIF comment `Screenshot`.
- The app name in the quarantine is escaped (`Microsoft\x20Word`), and metadata of old `.doc` files is padded with NUL.
- URLs often carry signed tokens or user names. They help the model and are never logged.

## Reading documents

- **PDF, page by page.** The text layer wins wherever it is usable. A page is read with OCR if its text is short or
  garbage and it contains an image. Many PDFs mix both kinds of page. The first three pages are enough for a name.
- **Speed.** The text layer takes 1–40 ms for three pages, OCR 300–700 ms a page.
- **Office files** are unzipped and parsed by a small reader of our own. About half of the real `.docx` files we saw were
  scans pasted into Word, so embedded images are read when there is no text. Spreadsheets written by scripts keep their
  text inline instead of in `sharedStrings.xml`.
- **HTML** is parsed directly. `NSAttributedString` goes through WebKit and takes about 2 s.
- **PDF metadata** comes from Core Graphics. PDFKit's `documentAttributes` throws an Objective-C exception on a broken
  Info dictionary, which Swift cannot catch.

### Broken text

- **Vision OCR does not support every language.** It reads letters it does not know as similar ones: in one such
  language only about 10% of the words containing them came through intact.
- **Old PDFs** can show the wrong accented letters, because their fonts use another character set. `TextCleaner` swaps
  them back when the rest of the text makes the language clear.
- **Old TeX PDFs** put the accent before the letter as a separate character (`caf´e`). It has to be joined before Unicode
  normalization, which would turn it into a space.
- Not solved: Word ligatures exported as garbage, a scanner's own bad OCR layer, and XFA forms, where only a "requires
  Adobe Reader" notice is visible.

## Choosing the runtime

195 files, the same prompts, greedy decoding, 4-bit weights. `ok` is the share with type, title and issuer all right (the
lenient measure in [`eval/README.md`](../eval/README.md)), before fine-tuning:

| Run | ok | valid JSON | median / p95 ms | memory |
|---|---|---|---|---|
| MLX, Qwen3 1.7B | 9 | 97 | 395 / 606 | 2.4 GB |
| MLX, Qwen3 1.7B, constrained | 9 | 100 | 404 / 604 | 2.6 GB |
| llama.cpp, Qwen3 1.7B | 10 | 97 | 420 / 633 | 1.7 GB |
| llama.cpp, Qwen3 1.7B, constrained | 10 | 100 | 632 / 1028 | 1.8 GB |

MLX-Swift gives the same answer as Python's mlx-lm for about 90% of files. The llama.cpp quantization agrees on only
13–24%, so it is in effect another model and would need its own evaluation. It remains the way to other platforms.

If you use llama.cpp: free the context, the model and the backend before exit, or its Metal backend asserts. Its
memory-mapped weights do not show up in `phys_footprint`; measure the resident size.

## Updates

`updates.json` in this repository names the newest version of the app and lists the models. `App/make-update-list.py`
writes it.

- Every released version keeps reading this file at the same address. Fields may be added, but never get another meaning.
  A model that a version cannot read or run is skipped.
- A list of models replaces the present one only if it is later and downloads from the same server. Ids and paths become
  folders and files, so anything but plain names is refused, and every file is checked against its SHA-256.
- A new model is downloaded next to the old one and loaded once. Only then does it take over, and the old one is deleted.
  If it does not load, the old one stays.
- A downloaded model keeps its own entry of the list (`catalog-entry.json`), so it is recognized even when a later list
  no longer has it.
- The app does not replace itself. An updater such as Sparkle may not load in an app with an ad-hoc signature, so this
  waits for a Developer ID.

## macOS pitfalls

- The first read of a protected folder (Downloads, Documents, Desktop) blocks the calling thread until the user answers
  the permission prompt. Never do it on the main thread.
- AppKit only calls delegate methods that the Objective-C runtime can see. Declare the protocol (for example
  `NSDraggingDestination`), or the method is silently never called.
- On macOS 26 a window whose `NSHostingController` sizes itself can send AppKit into a layout loop. Size it by hand from a
  plain `NSViewController` (`FittingController`).
- When the menu bar is full, macOS hides the leftmost icons (macOS 27 puts them behind a « button), and a new icon starts
  there. An app cannot choose its place: the undocumented `NSStatusItem Preferred Position` default has no effect on
  macOS 27.3. `NSStatusItem.isVisible` stays true for a hidden icon, but the `occlusionState` of its button's window
  tells. A popover still opens where the icon would be, so opening Tuck again shows the panel.
- A menu-bar app's window reopens on the Space where it first appeared unless it has `.moveToActiveSpace`.
- `CFFIXED_USER_HOME` isolates files but not `UserDefaults`. A second copy for testing needs its own bundle identifier.
- With an ad-hoc signature macOS asks for folder access again after every build.
