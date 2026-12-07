#!/usr/bin/env bash
# Local macOS equivalent of .github/workflows/buildpatched.yml ("BUILD IPA (PATCHED)").
# Usage: Tools/build-local.sh [path-or-url-to-decrypted-spotify.ipa]
# Without an IPA argument only the .deb is built (same as leaving ipa_url empty).
set -euo pipefail

[ "$(uname)" = "Darwin" ] || { echo "This script must run on macOS." >&2; exit 1; }

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

IPA_ARG="${1:-}"
export THEOS="${THEOS:-$HOME/theos}"
export SWIFTPROTOBUF_VERSION="${SWIFTPROTOBUF_VERSION:-1.29.0}"
WORK="$REPO/.build-local"
mkdir -p "$WORK"

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

# ── Tools ────────────────────────────────────────────────────────────
step "Checking build tools"
command -v xcodebuild >/dev/null || { echo "Install Xcode first (CI uses 26.1.1)." >&2; exit 1; }
command -v brew >/dev/null || { echo "Install Homebrew first: https://brew.sh" >&2; exit 1; }
for f in make dpkg ldid wget; do
  brew list --formula "$f" >/dev/null 2>&1 || brew install "$f"
done
export PATH="$(brew --prefix make)/libexec/gnubin:$PATH"

if ! command -v cyan >/dev/null; then
  python3 -m pip install --upgrade --break-system-packages \
    git+https://github.com/asdfzxcvbn/pyzule-rw.git
  export PATH="$(python3 -m site --user-base)/bin:$PATH"
fi

if ! command -v ipapatch >/dev/null; then
  SUFFIX=macos-arm64; [ "$(uname -m)" = "x86_64" ] && SUFFIX=macos-amd64
  sudo curl -fsSL "https://github.com/asdfzxcvbn/ipapatch/releases/latest/download/ipapatch.${SUFFIX}" \
    -o /usr/local/bin/ipapatch
  sudo chmod +x /usr/local/bin/ipapatch
fi
ipapatch --help >/dev/null

if [ ! -d "$THEOS/bin" ]; then
  step "Cloning Theos into $THEOS"
  git clone --recursive https://github.com/theos/theos.git "$THEOS"
fi
git submodule update --init --recursive

# ── Framework + .deb ─────────────────────────────────────────────────
step "Building EeveeSwiftProtobuf.framework"
chmod +x Tools/SwiftProtobufBuild/build-eeveeswiftprotobuf.sh
Tools/SwiftProtobufBuild/build-eeveeswiftprotobuf.sh

step "Building .deb (rootless)"
THEOS_PACKAGE_SCHEME=rootless make package FINALPACKAGE=1
DEB_PATH=$(find packages -name "com.eevee.spotify_*.deb" | head -1)
[ -n "$DEB_PATH" ] || { echo "deb not produced" >&2; exit 1; }
export DEB_PATH
echo "deb: $DEB_PATH"

if [ -z "$IPA_ARG" ]; then
  echo; echo "No IPA given: done (deb only). Pass an IPA path/URL to build the patched IPA."
  exit 0
fi

# ── IPA ──────────────────────────────────────────────────────────────
step "Fetching vanilla IPA"
IPA="$WORK/spotify.ipa"
if [[ "$IPA_ARG" =~ ^https?:// ]]; then
  wget "$IPA_ARG" --no-verbose -O "$IPA"
else
  cp "$IPA_ARG" "$IPA"
fi
ft=$(file --mime-type -b "$IPA")
[[ "$ft" == "application/x-ios-app" || "$ft" == "application/zip" ]] \
  || { echo "Not a valid IPA: $ft" >&2; exit 1; }

step "Building zxPluginsInject.dylib"
chmod +x Tools/build-zxpi.sh
Tools/build-zxpi.sh

step "Fetching OpenSpotifySafariExtension"
EXT_DIR="$WORK/OpenSpotifySafariExtension"
rm -rf "$EXT_DIR"
git clone --depth 1 https://github.com/BillyCurtis/OpenSpotifySafariExtension.git "$EXT_DIR"
OPENSPOTIFY_APPEX="$EXT_DIR/OpenSpotifySafariExtension.appex"
[ -e "$OPENSPOTIFY_APPEX" ] || { echo "appex not found in repo" >&2; exit 1; }

step "Injecting deb + framework into IPA (cyan)"
mkdir -p Outputs/IPAS
DEB_EXTRACT="$WORK/deb-extract"
rm -rf "$DEB_EXTRACT"; mkdir -p "$DEB_EXTRACT"
dpkg-deb -R "$DEB_PATH" "$DEB_EXTRACT"
DYLIB_SRC=$(find "$DEB_EXTRACT" -name 'EeveeSpotify.dylib' | head -1)
BUNDLE_SRC=$(find "$DEB_EXTRACT" -type d -name 'EeveeSpotify.bundle' | head -1)
FRAMEWORK_SRC=$(find "$DEB_EXTRACT" -type d -name 'EeveeSwiftProtobuf.framework' | head -1)
SPOT_VERSION=$(unzip -p "$IPA" 'Payload/Spotify.app/Info.plist' \
  | plutil -extract CFBundleShortVersionString raw - 2>/dev/null || echo "unknown")
EEVEE_VERSION=$(grep -E '^Version:' control | awk '{print $2}')
OUT_IPA="$REPO/Outputs/IPAS/EeveeSpotify-${EEVEE_VERSION}-${SPOT_VERSION}.ipa"
INJECT=("$DYLIB_SRC")
[ -n "$FRAMEWORK_SRC" ] && INJECT+=("$FRAMEWORK_SRC")
[ -n "$BUNDLE_SRC" ]    && INJECT+=("$BUNDLE_SRC")
cyan -i "$IPA" -o "$OUT_IPA" -f "${INJECT[@]}" -c 9 -m 15.0 -du
export OUT_IPA

step "LC-injecting zxPluginsInject (ipapatch)"
ipapatch --input "$OUT_IPA" --inplace --noconfirm --dylib packages/zxPluginsInject.dylib

step "Pixie download manager (Spotify 9.2.0 / 9.2.2 only)"
case "$SPOT_VERSION" in
  9.2.0|9.2.2)
    export PIXIE_TARGET="targets/spotify-$SPOT_VERSION.json"
    python3 NativeDownloads/tools/port/regenerate_headers.py
    python3 NativeDownloads/tools/validate_eevee_9192.py
    EEVEE_DYLIB=$(find "$DEB_EXTRACT" -name 'EeveeSpotify.dylib' | head -1)
    PIXIE_OUT="$WORK/pixie/$(basename "$OUT_IPA")"
    mkdir -p "$(dirname "$PIXIE_OUT")"
    python3 NativeDownloads/tools/build_eevee_9192.py "$OUT_IPA" \
      --eevee-dylib "$EEVEE_DYLIB" --output "$PIXIE_OUT" > "$WORK/pixie-report.json"
    mv -f "$PIXIE_OUT" "$OUT_IPA"
    unzip -l "$OUT_IPA" | grep -q SpotifyAudioProbe.dylib \
      || { echo "SpotifyAudioProbe.dylib missing from IPA" >&2; exit 1; }
    ;;
  *)
    echo "warning: Pixie supports 9.2.0 / 9.2.2 only (this IPA is $SPOT_VERSION); skipping."
    LYRICS_IPA="$WORK/$(basename "$OUT_IPA")"
    python3 NativeDownloads/tools/package_lyrics_viewer.py "$OUT_IPA" --output "$LYRICS_IPA"
    mv -f "$LYRICS_IPA" "$OUT_IPA"
    ;;
esac

step "Injecting OpenSpotifySafariExtension + stripping Watch app"
REPACK="$WORK/repack"
rm -rf "$REPACK"; mkdir -p "$REPACK"
(
  cd "$REPACK"
  unzip -q "$OUT_IPA"
  mkdir -p Payload/Spotify.app/PlugIns
  rm -rf Payload/Spotify.app/PlugIns/OpenSpotifySafariExtension.appex
  cp -R "$OPENSPOTIFY_APPEX" Payload/Spotify.app/PlugIns/OpenSpotifySafariExtension.appex
  rm -rf Payload/Spotify.app/com.apple.WatchPlaceholder Payload/Spotify.app/Watch
  rm -f "$OUT_IPA"
  zip -qry "$OUT_IPA" Payload
)
rm -rf "$REPACK"

step "Staging alternate app icons"
chmod +x Tools/alt-icons.sh
Tools/alt-icons.sh "$OUT_IPA"

echo
echo "Done. IPA: $OUT_IPA"
echo "Deb: $DEB_PATH"
