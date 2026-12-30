<div align="center">

<img width="180" height="180" alt="HideMyData" src="HideMyData/Assets.xcassets/AppLogo.imageset/logo.png" />

### Local, AI-powered PII redaction for macOS

Built with [OpenMed](https://github.com/maziyarpanahi/openmed), [MLX-Swift](https://github.com/ml-explore/mlx-swift), and Apple Vision

![Swift](https://img.shields.io/badge/Swift-FA7343?style=for-the-badge&logo=swift&logoColor=white)
![Xcode](https://img.shields.io/badge/Xcode-007ACC?style=for-the-badge&logo=Xcode&logoColor=white)
![macOS](https://img.shields.io/badge/mac%20os-000000?style=for-the-badge&logo=apple&logoColor=white)

</div>

## Install

Grab the latest `.dmg` from the [Releases](../../releases) page, or build from source - see [Build](#build) below.

https://github.com/user-attachments/assets/353899ca-3810-4fbc-9cbf-45bdf50ec30d

## Features

- **Fully local** — model runs on-device, nothing ever leaves your machine
- **PDF and image input** — both formats share the same detection and redaction pipeline
- **OCR** — Apple Vision handles scanned PDFs, images, and rescues PDFs whose embedded fonts hide text from selection
- **AI detection** — OpenAI `privacy-filter` (MLX 8-bit) catches names, emails, phones, addresses, dates, IDs in context
- **Manually maintained regex** — IBAN, SSN, EIN, US phone and ZIP+4, personal identifiers, MAC, IPv4/v6, JWT, API keys, crypto wallets and more to come
- **Position-aware rules** — finds values from the label printed next to them, then hides every other copy in the document
- **Two redaction styles** — solid black or frosted glass blur
- **Manual editing** — add or remove redaction rectangles by hand before saving
- **Permanent on save** — pages are rasterized and rebuilt - the original text and glyphs are gone, not just hidden

## Requirements

- macOS 26 or later
- Apple Silicon (the MLX backend does not run on Intel)

## Build

```bash
open HideMyData.xcodeproj
# build & run via Xcode (⌘R)
```

On first launch, you will be prompted to download the model (~1.5 GB) from Hugging Face into `~/Library/Application Support/HideMyData/ModelCache/`.

## Test

The tests draw dummy forms, redact and export them, then check the exported pixels and read the result back with OCR. Everything in the forms is invented; never add real documents.

```bash
TEST_RUNNER_HMD_MODEL_CACHE=/path/to/ModelCache xcodebuild -project HideMyData.xcodeproj -scheme HideMyData \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= test
```

Without the model, the end-to-end tests are skipped and only the rule tests run.

## Tech Stack

Swift 6, SwiftUI, MLX-Swift, Apple Vision, PDFKit, OpenMedKit

## License

GPL-3.0
