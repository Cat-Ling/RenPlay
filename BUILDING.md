# Building RenPlay

## Prerequisites

- **Swift 6.0+** toolchain (Linux or macOS) for `RenPlayCore` tests and `xtool` cross-builds.
- **System libraries for Linux host tests** (matches [build-ipa.yml](.github/workflows/build-ipa.yml)):
  `zlib1g-dev`, `libarchive-dev`, `p7zip-full`, `xz-utils`, `zstd`, `bzip2`.
- **iOS packaging**: [xtool](https://github.com/xtool-org/xtool) with an iOS SDK installed, plus `python3` for [scripts/check_docs_and_ai_guide.py](scripts/check_docs_and_ai_guide.py).
- **Engine packs**: Prebuilt dynamic `.framework` bundles and runtime script `.zip` packs stored outside Git history on GitHub Releases and fetched via [scripts/fetch_engines.sh](scripts/fetch_engines.sh).

## Fetch Prebuilt Engines and Build the IPA

```sh
./scripts/fetch_engines.sh
python3 scripts/check_docs_and_ai_guide.py
swift test --filter RenPlayCoreTests
xtool dev build --ipa -c release
```

`fetch_engines.sh` downloads `MetalANGLE.framework`, `MobileVLCKit.framework`, `renpy7_5_3.framework` through `renpy8_6_2.framework` (15 versions: `7.5.3`, `7.6.3`, `7.7.3`, `7.8.4`, `7.8.7`, `8.0.3`, `8.1.3`, `8.2.3`, `8.3.4`, `8.3.7`, `8.4.1`, `8.5.0`, `8.5.2`, `8.5.3`, `8.6.2`), `7.5.3.zip` through `8.6.2.zip`, `engines-manifest.json`, and `TheQuestionDemo.zip` from the release tag (`engines-v1` by default, or pass a tag argument) into `BundleResources/`.

`xtool dev build --ipa -c release` packages the app according to [xtool.yml](xtool.yml) (`bundleID: com.catling.RenPlay`, `product: RenPlay`) and writes the IPA under `xtool/RenPlay.ipa`.

## Rebuilding Ren'Py Engine Frameworks

[scripts/build_engine.sh](scripts/build_engine.sh) converts official `renpy/renpy` release archives (`renpy-<ver>-renios.zip` and `renpy-<ver>-sdk.zip`) into a single dynamic iOS `.framework` plus matching pure-Python runtime zip:

1. Downloads `renpy-<ver>-renios.zip` and `renpy-<ver>-sdk.zip` with a 3-tier fallback (mirror release assets first if present, then upstream `renpy/renpy` GitHub Releases, then `renpy.org/dl/<ver>`).
2. Links upstream prebuilt static archives (`librenpython`, `libpython*`, `libSDL2`/`libSDL3`, `SDL2_image`/`SDL3_image`, `freetype`, FFmpeg libraries, `webp`, etc.) into a dynamic `renpy<major>_<minor>_<patch>.framework` exporting `renplay_launch`. Links `MetalANGLE.framework` ahead of system frameworks and passes `-Wl,-dead_strip_dylibs` so unused Apple frameworks (such as `OpenGLES` on SDL3) are stripped.
3. Injects [scripts/engine_main.py](scripts/engine_main.py) (`base/main.py`) and [scripts/99renplay_overrides.rpy](scripts/99renplay_overrides.rpy) (`base/renpy/common/99renplay_overrides.rpy`) into the runtime `.zip`.

At app runtime, [EngineLauncher.swift](Sources/RenPlay/EngineLauncher.swift) also syncs the bundled `scripts/engine_main.py` and `scripts/99renplay_overrides.rpy` directly from the app bundle into cached unpacked engine folders on launch, so Python override updates do not wait on rebuilding the binary engine release packs.

## Continuous Integration Workflows

| Workflow | Trigger | Purpose |
|---|---|---|
| [.github/workflows/build-engines.yml](.github/workflows/build-engines.yml) | Manual dispatch | Builds dynamic `.framework` + `.zip` archives on `macos-15` for configured Ren'Py tags and publishes the `engines-v*` release. |
| [.github/workflows/build-ipa.yml](.github/workflows/build-ipa.yml) | Push to `main`, `v*` tag push, or manual dispatch | Runs `check_docs_and_ai_guide.py` and `swift test --filter RenPlayCoreTests` on `ubuntu-24.04`. Skips macOS builds on doc-only `main` pushes. Stamps the version into `RenPlay-Info.plist`, fetches engine packs on `macos-15`, builds the unsigned release IPA with `xtool`, strips signatures, writes `SHA256SUMS.txt`, and publishes either a rolling `nightly` pre-release (on `main` pushes) or a versioned `v*` release with commit changelog (on tag pushes). |
