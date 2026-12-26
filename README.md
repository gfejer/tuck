<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/icon-dark.png">
    <img src="docs/icon.png" width="128" height="128" alt="Tuck app icon: a page tucked into a folder">
  </picture>
</p>

<h1 align="center">Tuck</h1>

<p align="center"><b>Your downloads, named and filed for what they are, on your Mac and with no cloud.</b></p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-26%2B-000000?logo=apple" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Apple%20silicon-required-555555" alt="Apple silicon required">
  <img src="https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white" alt="Swift 6.2">
  <img src="https://img.shields.io/badge/license-GPLv3-blue" alt="License: GPLv3">
</p>

Tuck is a macOS menu-bar app. It watches your Downloads folder, reads each new document and proposes a name and a
folder based on what the document is: its type, what it is about, and who issued it. A small language model,
fine-tuned for this one job, does the reading, entirely on your Mac. Everything that is not a document is sorted by
format when you ask Tuck to tidy up.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/panel-dark.png">
    <img src="docs/panel.png" width="466" alt="Tuck's panel under the menu bar. It suggests a new name for scan_00231.pdf, Invoice - Electricity - Acme Energy - 2026-12-26, and the folder Invoices and Receipts, with the buttons Skip and Rename.">
  </picture>
</p>

```text
~/Downloads
  scan_00231.pdf       →  Documents/Invoices and Receipts/Invoice - Electricity - Acme Energy - 2026-12-26.pdf
  e-ticket-7Q2KDX.pdf  →  Documents/Travel/Ticket - Lisbon to Frankfurt - Lufthansa - 2026-11-22.pdf
  Untitled.docx        →  Documents/Contracts and Legal/Contract - Apartment Lease - 2026-11-25.docx
  audio (3).mp3        →  Audio/Mira Lund - Paper Boats.mp3
  Sketchpad 4.2.dmg    →  Apps and Installers/Sketchpad 4.2.dmg
  IMG_4821.HEIC        →  Images/IMG_4821.HEIC
```

The date is the day you downloaded the file. The type and the folders are named in your language, the title stays
in the document's own.

## Installing

Requires a Mac with Apple silicon and macOS 26. Tuck is free, and it is not notarized by Apple yet, so macOS asks once
whether you trust it.

1. Download the zip from [Releases](https://github.com/gfejer/tuck/releases), open it and move Tuck to Applications.
2. Open Tuck. macOS says that it cannot check the app: choose *Done*, not *Move to Trash*.
3. In *System Settings › Privacy & Security*, scroll down to *Security* and choose *Open Anyway*.
4. Choose a language and a model in the welcome window. The model is downloaded once (1 or 3.5 GB).

Tuck lives in the menu bar. If its icon does not fit there, open Tuck again and its panel appears.

*Settings › Updates* looks for a new version of Tuck and of its models, when you press the button or once a week if you
turn that on. A new model takes one click; a new version of the app you download from Releases.

Until the app has a Developer ID, macOS asks for access to the Downloads folder again after every update. You can also
[build it yourself](#building).

## Features

- **Proposes; you decide.** The proposal opens under the menu-bar icon without taking focus from your browser. Edit
  the name or the folder, then press <kbd>Enter</kbd> to rename or <kbd>Esc</kbd> to skip. Every rename can be undone.
- **Files documents by content,** in 15 folders from Invoices and Receipts to Travel (see [Folders](#folders)).
- **Tidies up the rest by format:** archives, installers, disk images, audio, code, 3D models and more. Songs and e-books
  get their name from their own tags. You see the whole list before anything moves.
- **Reads** PDF, Word, PowerPoint, Excel, OpenDocument, RTF, HTML, plain text and photographed documents. OCR runs
  only where there is no usable text layer, and broken text encodings are repaired first.
- **Waits for downloads to finish** in Safari, Chrome and Firefox.
- **Renames older files too** when you hand them over: *Services › Rename with Tuck* in Finder, or drop them on the
  menu-bar icon. Files from other folders are renamed where they are, or sorted into folders next to them.
- **Leaves alone** folders, files of a torrent client, keys and password databases, and formats it does not know.
- **Two models:** *Accurate* (3.5 GB) for Macs with 16 GB of memory, *Fast* (1 GB) for 8 GB. The model loads when a
  document arrives and is released after a few idle minutes.
- **Localized** in five languages, among them English, German, French and Spanish.

## Folders

Files are sorted by format first. Documents are then sorted by what they are about:

```text
~/Downloads
├── Documents
│   ├── Invoices and Receipts, Bank Statements, Contracts and Legal, Forms, Letters
│   ├── Personal Records, Travel, Study, Presentations, Books, Research and Articles
│   └── Manuals and Guides, Notes, Spreadsheets, Other Documents
├── Images, Audio, Video, Design, Fonts
├── Archives, Apps and Installers, Disk Images, Torrents
└── Code, Data, 3D and CAD, AI Models
```

- A folder is created when its first file arrives. Each one can be switched off or moved somewhere else.
- The names follow your language and change with it. Folders you made yourself are never renamed.
- Documents can get a subfolder per year. One per issuer is experimental, because the model gets the issuer wrong more
  often than the type.
- New documents are offered as they arrive. Other files move only when you choose *Tidy up*.

## Privacy

- **Your files never leave your Mac.** Tuck goes online only to download its model and to look for updates, and the
  weekly check is off until you turn it on. As with any download, Hugging Face and GitHub see your IP address, but
  nothing about your files. No account, no API key, no telemetry.
- The rename history, kept for undo, stays in `~/Library/Application Support/Tuck/`. The source URL of a download
  helps the naming but is never logged.
- **The model was never trained on anyone's personal files,** only on public web documents and synthetic ones.

## How it works

The model only decides what a document is: it returns the type (one of 27), the title and the issuer as JSON, under
constrained decoding. Plain code does the rest. The date comes from the download's quarantine attribute, the name
from a template you can reorder (by default `{Type} - {Title} - {Issuer} - {date}`), and the folder from the type.
Only documents and images are read; every other file is sorted by its format alone. The model contract (types, prompts,
rules) is one data file, [`naming-contract.json`](Sources/TuckCore/Resources/naming-contract.json), shared by the app
and the Python tools. More in [`docs/architecture.md`](docs/architecture.md).

## The model

The best untuned small model got about a third of the names right, so Tuck has its own.

| | |
|---|---|
| Base model | [Qwen3-4B-Instruct-2507](https://huggingface.co/Qwen/Qwen3-4B-Instruct-2507); *Fast*: Qwen3 1.7B |
| Training | QLoRA with [mlx-lm](https://github.com/ml-explore/mlx-lm) on about 5,500 public and synthetic documents, labelled by [DeepSeek](https://www.deepseek.com) V4.1-Flash |
| Runtime | [MLX-Swift](https://github.com/ml-explore/mlx-swift-lm), 6 bits, about 0.7–0.95 s per document on an M5 Pro |
| Weights | [tuck-qwen3-4b-v6-q6g32](https://huggingface.co/gfejer/tuck-qwen3-4b-v6-q6g32) and [tuck-qwen3-1.7b-v7s-q4](https://huggingface.co/gfejer/tuck-qwen3-1.7b-v7s-q4) (Apache 2.0) |

On held-out real documents the model gets type, title and issuer all right on 58% (the teacher 64%, *Fast* 47%).
The measure is strict: on the public set about 70% of proposals are usable as they are, and about 85% after a small
edit. The folder is right for 85% of the evaluation documents (*Fast* 81%). English documents come out best; most other
languages are hardly tested yet. Details: [`eval/README.md`](eval/README.md) and [`train/README.md`](train/README.md).

## Building

Requires macOS 26 on Apple silicon, Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen)
(`brew install xcodegen`).

```sh
swift build && swift test                     # TuckCore: extraction, cleaning, watcher, naming contract
cd App && xcodegen && open Tuck.xcodeproj     # the app: build and run the "Tuck" scheme
```

`Packages/TuckInference`, the MLX runtime, builds with `xcodebuild` because of MLX's Metal shaders. To try a model of
your own, choose its folder under *Settings › Model › Other model folder*. It needs MLX weights and a
`tuck-model.json` written by `eval/tools/model_descriptor.py`.

## Repository layout

```text
Sources/TuckCore/          extraction, OCR, text cleaning, metadata, download watcher, naming, filing
  Resources/naming-contract.json   the model contract shared by the app and the Python tools
Packages/TuckInference/    the MLX-Swift naming model and the `tuck-name` evaluation runner
App/                       the menu-bar app (SwiftUI + AppKit), generated with XcodeGen from project.yml
eval/, train/              evaluation and scoring; collecting documents, labelling and QLoRA configs
docs/                      architecture and decisions
```

The public evaluation set is a list of URLs and checksums; the repository holds no third-party documents.

## Roadmap

- [x] Menu-bar app with a local distilled model: proposals, folders, tidying up, undo, five languages
- [ ] Better models: the app works, the names can still improve
- [ ] Folder rules by source URL, then folder suggestions from a small embedding model
- [ ] Learning from your corrections, locally
- [ ] Developer ID signing, notarization and automatic updates
- [ ] Later: an App Store version, and perhaps other platforms through llama.cpp

## Acknowledgements

Tuck builds on [MLX](https://github.com/ml-explore/mlx) and [mlx-swift-lm](https://github.com/ml-explore/mlx-swift-lm),
[swift-transformers](https://github.com/huggingface/swift-transformers) and the [Qwen3](https://github.com/QwenLM/Qwen3)
models. Its training corpus comes from [Common Crawl](https://commoncrawl.org), the
[Digital Corpora](https://digitalcorpora.org) packaging of the CC-MAIN-2021-31 PDF corpus, and
[Wikimedia Commons](https://commons.wikimedia.org).

Built with the help of [Claude Code](https://claude.com/claude-code).

## License

Tuck is free software under the [GNU General Public License, version 3](LICENSE). It comes without any warranty.
Copyright © 2026 gfejer.

The model weights are released under Apache 2.0, like their Qwen3 base models. The libraries in the app keep their own
licenses, listed in [`ThirdPartyLicenses.txt`](App/Tuck/ThirdPartyLicenses.txt).
