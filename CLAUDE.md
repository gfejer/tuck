# Tuck

A macOS menu-bar app that names and files downloads by content with a small local model, without a cloud. Documents are
read by the model; every other file is sorted by format. Read [`docs/architecture.md`](docs/architecture.md) first: it has
the decisions, the reasons and the pitfalls we already hit.

## Rules

- macOS 26+, Swift 6, SwiftUI, and AppKit where it is needed.
- **Fully local.** User data never goes to the network. The app downloads only the model and, when the user asks or has
  turned on the weekly check, `updates.json`. No API keys, no telemetry. File names and source URLs are not logged.
- The model returns `docType`, `title` and `issuer`, nothing else. The date is the download date, computed in code, and the
  file name comes from a template.
- The type and the folder names follow the user's language. The title stays in the document's language.
- Screenshots, photos and other images are never renamed (`skipDocTypes`).
- Files of a torrent client, folders, keys and password databases are never moved. Folders the user made are never renamed.
- Nothing is moved or renamed without the user's approval, and every change can be undone.
- Personal data (names, paths, URLs, labels of private files) only ever goes into `eval/private/`, which is git-ignored.
- Training never uses `eval/`, and no gold label may appear in a prompt.

## Layout and commands

- `Package.swift`: `TuckCore` (extraction, metadata, cleaning, naming, filing) and the `tuck` command-line tool.
  Test with `swift test`.
  - `tuck extract <path>` prints text and metadata as JSONL.
  - `tuck tidy [--names] <folder>` shows what *Tidy up* would do and moves nothing.
- `Sources/TuckCore/Resources/naming-contract.json`: types, prompts and rules, shared with `eval/tools/naming.py`. After
  changing the contract, `naming.py` or `Naming.swift`, run
  `swift build && python3.12 eval/tools/contract_parity.py`. The two must agree byte for byte.
- `Packages/TuckInference/`: the MLX-Swift model and `tuck-name`, the evaluation runner. MLX's Metal shaders need
  `xcodebuild`, run in the package folder:
  `xcodebuild -scheme tuck-name -destination platform=macOS -derivedDataPath .build/xcode -configuration Release
  -skipMacroValidation build`
- `App/`: the app. XcodeGen makes the project from `project.yml`; run `cd App && xcodegen` after adding a file.
  - Build: `xcodebuild -project App/Tuck.xcodeproj -scheme Tuck -configuration Debug -derivedDataPath App/.build
    -skipMacroValidation build`
  - `App/make-test-build.sh` packs a Release zip in `App/dist/`.
  - `App/third-party-licenses.sh` refreshes the license list after a dependency changes.
- `App/Tuck/ModelCatalog.json`: the downloadable models, written by `eval/tools/model_catalog.py`. The weights are on
  Hugging Face at `gfejer/tuck-<id>`, tag `v1`. New weights get a new id and repository; tagged files are never replaced.
- `updates.json`: what the app reads when it looks for updates, live as soon as it is on `main`. Written by
  `App/make-update-list.py` after a release (`--app <version>`) or a new model was published. Released versions keep
  reading it: only add fields.
- `eval/`, `train/`: see their READMEs. Python is 3.12, in `.venv`.
- After installing a new Xcode: `sudo xcodebuild -license`, then `xcodebuild -downloadComponent MetalToolchain`. Without it
  MLX's shaders do not compile.

## Conventions

- Everything in the repository is in English, except the Hungarian localization, test data and language-specific rules.
- No text is hard-coded in the interface. Strings live in String Catalogs, in English, Hungarian, German, French, Spanish.
- To test a second copy of the app, give it another bundle identifier (see *macOS pitfalls* in the architecture document).
