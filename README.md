# RenPlay

**RenPlay** is an open-source native iOS and iPadOS player for Ren'Py visual novels. It bundles dynamic `arm64` iOS builds of multiple Ren'Py runtime versions and renders OpenGL ES over Metal using MetalANGLE—**no JIT required**.

## How it works

| Layer | Role |
|---|---|
| **[RenPlayCore](Sources/RenPlayCore)** | Pure-Swift game library store, streaming multi-format archive extractor, RPA reader, Ren'Py version detector/selector, SMB manifest indexer, and save manager. |
| **[CRenPlayBridge](Sources/CRenPlayBridge)** | Objective-C/C bridge handling `dlopen` engine loading, `MetalANGLE` GLES-on-Metal preload, SDL2/SDL3 `UIWindowScene` swizzling, native keyboard input, multi-touch gesture recognizers, `AVPlayer` video hooks, and `PHPhotoLibrary` screenshot export. |
| **[CSMB2](Sources/CSMB2)** | Vendored `libsmb2` client providing range-read (`renplay_smb_pread`) streaming over SMBv2/v3 network shares without downloading game assets ahead of time. |
| **[RenPlay App](Sources/RenPlay)** | SwiftUI interface, game library, fullscreen asset gallery, Wi-Fi HTTP uploader, passthrough In-Game Overlay, and privacy-scrubbed AI diagnostics export. |
| **[Engine Packs](scripts/fetch_engines.sh)** | 16 prebuilt engines (`7.4.11`–`7.8.7` Py 2.7/SDL2, `8.0.3`–`8.3.7` Py 3.9/SDL2, `8.4.1`–`8.5.3` Py 3.12/SDL2, `8.6.2` Py 3.12/SDL3) plus `MetalANGLE.framework` and lazy-loaded `MobileVLCKit.framework`. |

## Features

- **Multi-version engine matching**: Automatic Ren'Py version detection from `vc_version.py`, `__init__.py`, `script_version.txt`, `lib/`, `cache/*.rpyb`, or `.rpyc` headers, with per-game engine pinning.
- **Direct archive & folder import**: Supports `.zip` (including ZIP64 and Deflate/Zstandard/LZMA), `.7z`, `.rar`, `.tar.*`, `.apk`, `.ipa` (extracting `Payload/*.app/base/game` or `Payload/*.app/game` while skipping native iOS binaries/frameworks), folder import, Files app dropzone scanning, HTTP URL download, and browser-based Wi-Fi Transfer.
- **SMB streaming**: Browse SMBv2/v3 network shares, index loose assets and `.rpa` byte ranges into `.renplay_smb_index.tsv`, verify remote accessibility before launch, and play directly over Wi-Fi without downloading full game packs.
- **Asset Gallery & media playback**: Disk- and memory-bounded thumbnailing with a 120 MB per-game LRU disk cache (purged on game removal and clearable in Storage Manager), `AVPlayer`/`AVAudioPlayer` playback for native formats, lazy `MobileVLCKit` (`libvlc`) playback for `.webm`/`.ogv`/`.mkv`/`.avi` video and `.ogg`/`.opus`/`.flac` audio, and an external player share fallback.
- **Direct save launch & Save Manager**: Resume the newest save slot from a game page or tap any save card to launch directly into that save; keep Kept Saves across delete/re-import, manage ZIP backups, and relink Save Folders.
- **Mobile controls & multi-touch gestures**: Passthrough In-Game Overlay, toggleable Quick Bar (Rollback, Keyboard, Toggle Skip, Quick Save), Virtual Mouse trackpad with vector pointer, native iOS keyboard bridge with Esc/Ctrl/Alt modifiers, and customizable multi-finger tap/swipe gestures.
- **Runtime tools & diagnostics**: Live Variable Editor/freezer, Dialogue Progress tracker, Gallery Unlocker, Device Variants overrides, Safe Mode, configurable screenshot destination (`Documents Folder` / `Photos App` / `Documents & Photos`), and **Share Diagnostics for AI**.
- **Compatibility Patches**: Enabled by default with a per-game toggle (disabled in Safe Mode). Shims Windows APIs and backslash paths, plus runtime fixes ported from [JoiPlay's Ren'Py fork](https://github.com/joiplay/renpy) for missing fonts, unknown `Preference()` actions, broken tooltips, custom narrators without `empty_window()`, uniformly indented scripts, and legacy `renpy.loadsave` aliases.

## Requirements & Sideloading

- iPhone or iPad running **iOS / iPadOS 17.0 or later**.
- Standard sideloading with a free or paid Apple Developer account (e.g. SideStore, AltStore, Sideloadly, or `xtool`). **No JIT** or debugger attachment is needed.

## Building from Source

```sh
./scripts/fetch_engines.sh
python3 scripts/check_docs_and_ai_guide.py
swift test --filter RenPlayCoreTests
xtool dev build --ipa -c release
```

See [BUILDING.md](BUILDING.md) for prerequisites, rebuilding engine frameworks with [scripts/build_engine.sh](scripts/build_engine.sh), and GitHub Actions workflows.

## Repository Map & Documentation

| File | Contents |
|---|---|
| [AGENTS.md](AGENTS.md) | Engineering architecture, target graph, and invariants for coding agents |
| [CLAUDE.md](CLAUDE.md) | Quick agent reference and verification commands |
| [BUILDING.md](BUILDING.md) | Build prerequisites, engine pack builds, and CI release pipeline |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Process lifecycle, `dlopen` runtime bridge, and Python override hooks |
| [docs/INPUT_AND_OVERLAY.md](docs/INPUT_AND_OVERLAY.md) | Virtual Mouse, multi-touch gesture filtering, keyboard bridge, and In-Game Overlay |
| [docs/STORAGE_SAVES_AND_SMB.md](docs/STORAGE_SAVES_AND_SMB.md) | Sandbox storage, save auto-load mechanics, SMB streaming, artwork validation, and screenshots |
| [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) | Third-party dependencies, licenses, and notice pointers |
| [Resources/Give-to-AI-with-logs.txt](Resources/Give-to-AI-with-logs.txt) | Bundled troubleshooting reference attached by **Share Diagnostics for AI** |

## License

GNU General Public License v3.0 or later ([COPYING](COPYING)). Bundled third-party components keep their respective upstream licenses ([THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)).
