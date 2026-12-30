#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 RenPlay Contributors
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Download built Ren'Py engine frameworks and Python script archives from
# GitHub Releases into BundleResources/ for xtool packaging.

set -euo pipefail

REPO="${RENPLAY_REPO:-Cat-Ling/RenPlay}"
RELEASE_TAG="${1:-engines-v1}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
FW_DIR="$ROOT_DIR/BundleResources/Frameworks"
ENG_DIR="$ROOT_DIR/BundleResources/Engines"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/renplay-fetch.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$FW_DIR" "$ENG_DIR"

echo "Downloading release '${RELEASE_TAG}' assets from ${REPO}..."
ASSETS=$(gh release view "$RELEASE_TAG" --repo "$REPO" --json assets --jq '.assets[].name')
if [ -z "$ASSETS" ]; then
    echo "Error: No assets found in release ${RELEASE_TAG} on ${REPO}" >&2
    exit 1
fi
while IFS= read -r asset; do
    [ -z "$asset" ] && continue
    echo "  Fetching ${asset}..."
    if ! curl -fsSL --retry 3 "https://github.com/${REPO}/releases/download/${RELEASE_TAG}/${asset}" -o "$TMP_DIR/$asset"; then
        gh release download "$RELEASE_TAG" --repo "$REPO" --pattern "$asset" --dir "$TMP_DIR" --clobber
    fi
done <<< "$ASSETS"

rm -rf "$FW_DIR"/*.framework
rm -f "$ENG_DIR"/*.zip "$ENG_DIR"/engines-manifest.json

if [ -f "$TMP_DIR/MetalANGLE.framework.zip" ]; then
    unzip -q -o "$TMP_DIR/MetalANGLE.framework.zip" -d "$FW_DIR"
fi

for f in "$TMP_DIR"/renpy-*-framework.zip; do
    [ -e "$f" ] || continue
    unzip -q -o "$f" -d "$FW_DIR"
done

for f in "$TMP_DIR"/renpy-*-engine.zip; do
    [ -e "$f" ] || continue
    base="$(basename "$f")"
    ver="${base#renpy-}"
    ver="${ver%-engine.zip}"
    cp "$f" "$ENG_DIR/${ver}.zip"
done

cp "$TMP_DIR/engines-manifest.json" "$ENG_DIR/engines-manifest.json"

if [ -f "$TMP_DIR/TheQuestionDemo.zip" ]; then
    cp "$TMP_DIR/TheQuestionDemo.zip" "$ROOT_DIR/BundleResources/TheQuestionDemo.zip"
    echo "Installed demo pack: BundleResources/TheQuestionDemo.zip"
fi

echo "Installed frameworks:"
ls -1 "$FW_DIR"
echo "Installed engine archives:"
ls -1 "$ENG_DIR"

# Optional dynamic MobileVLCKit.framework for Gallery playback of WebM/OGV/MKV/OGG media.
VLC_VERSION="${RENPLAY_VLCKIT_VERSION:-3.7.5}"
VLC_URL="${RENPLAY_VLCKIT_URL:-https://download.videolan.org/pub/cocoapods/prod/MobileVLCKit-3.7.5-a213fd11-6de05adc.tar.xz}"
VLC_DEST="$FW_DIR/MobileVLCKit.framework"
if [ ! -f "$VLC_DEST/MobileVLCKit" ]; then
    echo "Fetching MobileVLCKit ${VLC_VERSION}..."
    curl -fSL --retry 3 "$VLC_URL" -o "$TMP_DIR/MobileVLCKit.tar.xz"
    VLC_SLICE=$(tar -tJf "$TMP_DIR/MobileVLCKit.tar.xz" \
        | grep -E 'MobileVLCKit\.xcframework/ios-arm64[^/]*/MobileVLCKit\.framework/Info\.plist$' \
        | grep -v -- '-simulator/' \
        | sed 's|/Info\.plist$||' \
        | sed -n '1p' || true)
    if [ -n "$VLC_SLICE" ]; then
        tar -xJf "$TMP_DIR/MobileVLCKit.tar.xz" -C "$TMP_DIR" "$VLC_SLICE"
        rm -rf "$VLC_DEST"
        mv "$TMP_DIR/$VLC_SLICE" "$VLC_DEST"
        # Thin universal binary to arm64 on macOS runners to keep the IPA smaller.
        if command -v lipo >/dev/null 2>&1; then
            VLC_ARCHS="$(lipo -archs "$VLC_DEST/MobileVLCKit" 2>/dev/null || true)"
            if [[ "$VLC_ARCHS" == *" "* && "$VLC_ARCHS" == *"arm64"* ]]; then
                lipo "$VLC_DEST/MobileVLCKit" -thin arm64 -output "$VLC_DEST/MobileVLCKit.arm64" \
                    && mv "$VLC_DEST/MobileVLCKit.arm64" "$VLC_DEST/MobileVLCKit"
            fi
        fi
        echo "Installed MobileVLCKit.framework (${VLC_VERSION})"
    else
        echo "Warning: Could not locate ios-arm64 MobileVLCKit.framework slice in archive." >&2
    fi
fi
