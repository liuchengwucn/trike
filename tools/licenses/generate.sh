#!/bin/bash
# Regenerates App/Trike/Licenses/LICENSES.md, the file Settings → Acknowledgements → License Texts
# shows. Run it on the Mac from anywhere in the repository after bumping libghostty-spm (and so the
# Ghostty commit it builds) or anything in Tailnet/go, then review the diff:
#
#   bash tools/licenses/generate.sh
#
# Needs only what the Mac already has: bash, curl, tar, awk, sed and go. Xcode must have resolved the
# Swift packages once (an app build), so the libghostty-spm checkout and the GhosttyKit.xcframework
# artifact are in DerivedData; set SOURCE_PACKAGES to another SourcePackages folder if needed.
#
# What it reads:
# - tools/licenses/intro.md: the lists at the top of the file (code, fonts, color themes) through
#   the "# License texts" heading. Maintained by hand: update versions, commits and the Go module
#   list there. The script warns when Tailnet/go's iOS build list has modules intro.md lacks.
# - tools/licenses/outro.md: the license texts of the bundled fonts and themes and the shared
#   Apache 2.0 and OFL texts (from the font and theme releases; they change only with those).
# - libghostty-spm's checkout (its LICENSE, bash-preexec's license) and DisplayLink's checkout.
# - GhosttyKit.xcframework's Headers/Licenses/ghostty/LICENSE (Ghostty's own license).
# - The Go module cache (`go list -m` in Tailnet/go) and GOROOT: every Go license and PATENTS file.
# - Upstream license files of the libraries and fonts built into libghostty, at the versions
#   pinned below (from Ghostty's build.zig.zon and pkg/*/build.zig.zon at GHOSTTY_COMMIT; check
#   them there when the commit changes). Downloads go to a temp dir; only license files are read.
set -euo pipefail

GHOSTTY_COMMIT=e92100b9874c33aa8a1d6b27304a19758ca42e04
FREETYPE_TAG=VER-2-13-2
LIBPNG_TAG=v1.6.43
ZLIB_TAG=v1.3.1
ONIGURUMA_TAG=v6.9.9
HIGHWAY_COMMIT=66486a10623fa0d72fe91260f96c892e41aceb06
WUFFS_TARBALL=https://deps.files.ghostty.org/wuffs-7411f488fe2e2c205c3d3b3d28638b7356522930.tar.gz
LIBXEV_COMMIT=819ffa180ca20e31c7eded74e2e1aceb1eab557f
ZIG_OBJC_COMMIT=3352c12a868f8787ab71bf2ca6eab9fcfb635c52
Z2D_COMMIT=8787d71bac42d9aab00428ccb37a4fd453418761
UUCODE_COMMIT=1fb73433bba5d93366c57f23ff2e9d7939746500
ZIG_TAG=0.17.1

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HERE="$ROOT/tools/licenses"
OUT="$ROOT/App/Trike/Licenses/LICENSES.md"
GH=https://raw.githubusercontent.com
TMP="$(mktemp -d)"

if [ -z "${SOURCE_PACKAGES:-}" ]; then
  SOURCE_PACKAGES="$(ls -d "$HOME"/Library/Developer/Xcode/DerivedData/Trike-*/SourcePackages 2>/dev/null | head -1)"
fi
CHECKOUTS="$SOURCE_PACKAGES/checkouts"
XCF_LICENSES="$SOURCE_PACKAGES/artifacts/libghostty-spm/libghostty/GhosttyKit.xcframework/ios-arm64/Headers/Licenses"
for need in "$CHECKOUTS/libghostty-spm/LICENSE" "$CHECKOUTS/DisplayLink/LICENSE" "$XCF_LICENSES/ghostty/LICENSE"; do
  [ -f "$need" ] || { echo "error: $need not found; build the app once or set SOURCE_PACKAGES" >&2; exit 1; }
done

# fetch <name> <url>: downloads one file into $TMP.
fetch() { curl -sSfL -m 60 "$2" -o "$TMP/$1"; }
# The text between a FreeType driver README's "License" heading and its "Credits" heading.
readme_license() {
  awk '/^License$/ { on = 1; getline; getline; next } /^Credits$/ { on = 0 } on' "$1" |
    awk '{ line[NR] = $0 } NF { last = NR } END { for (i = 1; i <= last; i++) print line[i] }'
}

fetch ftl "$GH/freetype/freetype/$FREETYPE_TAG/docs/FTL.TXT"
fetch bdf-readme "$GH/freetype/freetype/$FREETYPE_TAG/src/bdf/README"
fetch pcf-readme "$GH/freetype/freetype/$FREETYPE_TAG/src/pcf/README"
readme_license "$TMP/bdf-readme" > "$TMP/bdf"
readme_license "$TMP/pcf-readme" > "$TMP/pcf"
fetch libpng "$GH/pnggroup/libpng/$LIBPNG_TAG/LICENSE"
fetch zlib "$GH/madler/zlib/$ZLIB_TAG/LICENSE"
fetch oniguruma "$GH/kkos/oniguruma/$ONIGURUMA_TAG/COPYING"
fetch simdutf "$GH/ghostty-org/ghostty/$GHOSTTY_COMMIT/pkg/simdutf/vendor/LICENSE-MIT"
fetch highway "$GH/google/highway/$HIGHWAY_COMMIT/LICENSE-BSD3"
fetch stb_image.h "$GH/ghostty-org/ghostty/$GHOSTTY_COMMIT/src/stb/stb_image.h"
sed -n '/ALTERNATIVE A/,/^-------/p' "$TMP/stb_image.h" | sed '$d' > "$TMP/stb"
fetch libxev "$GH/mitchellh/libxev/$LIBXEV_COMMIT/LICENSE"
fetch zig-objc "$GH/mitchellh/zig-objc/$ZIG_OBJC_COMMIT/LICENSE"
fetch z2d "$GH/vancluever/z2d/$Z2D_COMMIT/LICENSE"
fetch uucode "$GH/jacobsandlund/uucode/$UUCODE_COMMIT/LICENSE.md"
fetch uucode-hoehrmann "$GH/jacobsandlund/uucode/$UUCODE_COMMIT/licenses/LICENSE_Bjoern_Hoehrmann"
fetch uucode-unicode "$GH/jacobsandlund/uucode/$UUCODE_COMMIT/licenses/LICENSE_unicode"
fetch zig "https://codeberg.org/ziglang/zig/raw/tag/$ZIG_TAG/LICENSE"
# Wuffs's commit is not on GitHub; read LICENSE-MIT out of the tarball Ghostty builds from.
fetch wuffs.tgz "$WUFFS_TARBALL"
tar -xOzf "$TMP/wuffs.tgz" "$(tar -tzf "$TMP/wuffs.tgz" | grep -E '^[^/]+/LICENSE-MIT$')" > "$TMP/wuffs"

# Go: module directories from Tailnet/go's module graph, GOROOT for Go itself (Homebrew keeps
# LICENSE one level above GOROOT).
cd "$ROOT/Tailnet/go"
mod() { go list -m -f '{{.Dir}}' "$1"; }
GOROOT_DIR="$(go env GOROOT)"
GO_LICENSE="$GOROOT_DIR/LICENSE"
[ -f "$GO_LICENSE" ] || GO_LICENSE="$GOROOT_DIR/../LICENSE"
TAGS="$(sed -n 's/^TAGS="\(.*\)"$/\1/p' "$ROOT/Tailnet/build.sh")"
GOOS=ios GOARCH=arm64 CGO_ENABLED=1 go list -tags="$TAGS" -deps \
  -f '{{if not .Standard}}{{with .Module}}{{.Path}}{{end}}{{end}}' . golang.org/x/mobile/bind/seq |
  sort -u | grep -vE '^(trike/tailnet|tailscale\.com)$' | while read -r m; do
    grep -qF -- "$m" "$HERE/intro.md" || echo "warning: $m is in the iOS build but not in intro.md" >&2
  done
COMPRESS="$(mod github.com/klauspost/compress)"

block() { printf '```\n'; cat "$1"; [ -n "$(tail -c1 "$1")" ] && printf '\n'; printf '```\n\n'; }
sec() {
  local title=$1 intro=$2; shift 2
  printf '## %s\n\n' "$title"
  if [ -n "$intro" ]; then printf '%s\n\n' "$intro"; fi
  for f in "$@"; do block "$f"; done
}

{
  cat "$HERE/intro.md"
  sec "MIT License (Ghostty)" "" "$XCF_LICENSES/ghostty/LICENSE"
  sec "MIT License (libghostty-spm)" "" "$CHECKOUTS/libghostty-spm/LICENSE"
  sec "MIT License (bash-preexec, in libghostty-spm's shell integration)" "" \
    "$CHECKOUTS/libghostty-spm/Sources/GhosttyTerminal/Resources/Ghostty/shell-integration/bash/LICENSE-bash-preexec.md"
  sec "MIT License (DisplayLink)" "" "$CHECKOUTS/DisplayLink/LICENSE"
  sec "The FreeType License (FreeType, in libghostty)" "" "$TMP/ftl"
  sec "FreeType's BDF driver (in libghostty)" "From \`src/bdf/README\` in FreeType 2.13.2:" "$TMP/bdf"
  sec "FreeType's PCF driver (in libghostty)" "From \`src/pcf/README\` in FreeType 2.13.2:" "$TMP/pcf"
  sec "PNG Reference Library License version 2 (libpng, in libghostty)" "" "$TMP/libpng"
  sec "zlib License (zlib and FreeType's gzip module, in libghostty)" "" "$TMP/zlib"
  sec "BSD 2-Clause License (Oniguruma, in libghostty)" "" "$TMP/oniguruma"
  sec "MIT License (simdutf, in libghostty)" "" "$TMP/simdutf"
  sec "BSD 3-Clause License (Highway, in libghostty)" "" "$TMP/highway"
  sec "MIT License (Wuffs, in libghostty)" "" "$TMP/wuffs"
  sec "MIT License (stb_image, in libghostty)" "From the end of \`stb_image.h\`:" "$TMP/stb"
  sec "MIT License (libxev, in libghostty)" "" "$TMP/libxev"
  sec "MIT License (zig-objc, in libghostty)" "" "$TMP/zig-objc"
  sec "Mozilla Public License 2.0 (z2d, in libghostty)" "" "$TMP/z2d"
  sec "uucode (in libghostty)" "\`LICENSE.md\`, then the two files in its \`licenses/\` folder:" \
    "$TMP/uucode" "$TMP/uucode-hoehrmann" "$TMP/uucode-unicode"
  sec "MIT License (the Zig standard library and compiler-rt, in libghostty)" "" "$TMP/zig"
  sec "BSD 3-Clause License and patent grant (Tailscale)" "" \
    "$(mod tailscale.com)/LICENSE" "$(mod tailscale.com)/PATENTS"
  sec "BSD 3-Clause License and patent grant (Go; golang.org/x/crypto, exp, mobile, net, oauth2, sync, sys, term, text, time)" \
    "Each of these ships the same \`LICENSE\` and \`PATENTS\` files (golang.org/x/oauth2 only the \`LICENSE\`):" \
    "$GO_LICENSE" "$GOROOT_DIR/PATENTS"
  sec "BSD 3-Clause License (filippo.io/edwards25519)" "" "$(mod filippo.io/edwards25519)/LICENSE"
  sec "BSD 3-Clause License (github.com/go-json-experiment/json)" "" "$(mod github.com/go-json-experiment/json)/LICENSE"
  sec "BSD 3-Clause License (github.com/hdevalence/ed25519consensus)" "" "$(mod github.com/hdevalence/ed25519consensus)/LICENSE"
  sec "BSD 3-Clause License (github.com/tailscale/peercred)" "" "$(mod github.com/tailscale/peercred)/LICENSE"
  sec "BSD 3-Clause License (go4.org/netipx)" "" "$(mod go4.org/netipx)/LICENSE"
  sec "BSD 2-Clause License (github.com/huin/goupnp)" "" "$(mod github.com/huin/goupnp)/LICENSE"
  sec "github.com/klauspost/compress" \
    "Its \`LICENSE\`, then \`internal/snapref/LICENSE\` and \`zstd/internal/xxhash/LICENSE.txt\`:" \
    "$COMPRESS/LICENSE" "$COMPRESS/internal/snapref/LICENSE" "$COMPRESS/zstd/internal/xxhash/LICENSE.txt"
  sec "MIT License (github.com/fxamacker/cbor/v2)" "" "$(mod github.com/fxamacker/cbor/v2)/LICENSE"
  sec "MIT License (github.com/gaissmai/bart)" "" "$(mod github.com/gaissmai/bart)/LICENSE"
  sec "MIT License (github.com/x448/float16)" "" "$(mod github.com/x448/float16)/LICENSE"
  sec "MIT License (github.com/tailscale/wireguard-go)" "" "$(mod github.com/tailscale/wireguard-go)/LICENSE"
  sec "gvisor.dev/gvisor" "" "$(mod gvisor.dev/gvisor)/LICENSE"
  cat "$HERE/outro.md"
} > "$TMP/LICENSES.md"

mv "$TMP/LICENSES.md" "$OUT"
echo "wrote $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes)"
