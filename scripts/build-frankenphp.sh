#!/usr/bin/env bash
# Build FrankenPHP for macOS x86_64 — the one target upstream stopped publishing.
#
# ─── Why this build exists ───────────────────────────────────────────────────
#
# FrankenPHP 1.13.2 (21 Oct 2026) is the security release that embeds PHP 8.5.12,
# the fix for CVE-2026-109618/109619 ("PHP2Shell", unauthenticated RCE). The same
# release moved its static builds to static-php-cli v3 and dropped the Intel Mac
# asset: "Binaries are only published for Apple Silicon. There is no
# `frankenphp-mac-x86_64` asset anymore. On Intel Macs, build from source with
# `build-static.sh`." rexenv pins one FrankenPHP version for both Mac arches, so
# without this build an Intel Mac either keeps 1.12.4 (PHP 8.5.8, vulnerable) or
# loses FrankenPHP. The owner chose this build (23 Oct 2026).
#
# Pinned to 1.13.3 (23 Oct 2026, same PHP 8.5.12): its fixes include `SIGILL` in the
# musl Linux binaries on CPUs without SHA-NI (`hash('sha256')`), and rexenv pins
# those, so the whole set moves together. Intel Mac still has no upstream asset.
#
# **It is upstream's own build, run here — not a re-derivation.** The tag is
# checked out at a pinned commit and its `build-static.sh` + `craft.yml` run
# unmodified; the only thing this script supplies is a PINNED spc. The gates then
# hold the result to upstream's arm64 asset of the same release, the same rule
# build-php.sh keeps: their build, never a subset of it.
#
# Usage: scripts/build-frankenphp.sh <outdir>
set -euo pipefail

OUT="${1:?output dir required}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

# ─── Pins ────────────────────────────────────────────────────────────────────
# 1.14.2 (17 Dec 2026) embeds PHP 8.6.1 — php.net's security release of that day — and
# Caddy v2.11.9, and fixes 13 FrankenPHP advisories (1.14.1 three more); read off upstream's
# own arm64 binary on 21 Dec 2026 ("FrankenPHP v1.14.2 PHP 8.6.1 Caddy v2.11.9"). Since
# 1.14.0 upstream's static builds embed PHP 8.6, not 8.5 (owner ruling 21 Dec 2026: follow
# upstream to 8.6). Was 1.13.6 / 6775138789d2 (PHP 8.5.13), 1.13.3 / ae3d5b949d09 before.
FRANKENPHP_VERSION="1.14.2"
FRANKENPHP_COMMIT="8a98937b7884166142b1afa02639fc14145cc34e"   # tag v1.14.2 (annotated tag 33ef8d1f), php/frankenphp
EXPECT_PHP="8.6.1"

# static-php-cli v3. Upstream's script takes the NIGHTLY, which moves daily and has
# no versioned copies (dl.static-php.dev/v3/spc-bin/ holds `nightly/` only). A tool
# that builds a pinned artifact is itself pinned to bytes here, and the bytes are
# mirrored into the release beside the artifact so the build is reproducible from
# our URLs once the nightly has moved on. Hashed from a full download, 23 Oct 2026
# (nightly of 22 Oct 16:53 UTC — upstream's 1.13.x builds used their own day's).
SPC_URL="https://dl.static-php.dev/v3/spc-bin/nightly/spc-macos-x86_64"
# Re-pinned 21 Dec 2026 to the nightly of 20 Dec 08:59 UTC (hashed from a full download);
# the 30 Nov bytes (ad0b3f6f…) are in release frankenphp-1.13.6-1, the 22 Oct bytes
# (e0c4daef…) in frankenphp-1.13.3-1.
SPC_SHA256="cb7ea753dace0efac2961d3e2813c853eae544b29d4a24f53cb57c63ea1896c4"

# The floor every macOS binary rexenv ships declares, and what upstream's arm64
# 1.13.x declares (`minos 12.0`, measured).
export MACOSX_DEPLOYMENT_TARGET="12.0"

say() { printf '\n\033[1m▸ %s\033[0m\n' "$*"; }

[ "$(uname -s)" = Darwin ] || { echo "::error::macOS only"; exit 1; }
[ "$(uname -m)" = x86_64 ] || { echo "::error::this builds the x86_64 binary; run it on an Intel runner or under arch -x86_64"; exit 1; }

say "toolchain"
clang --version | head -1
go version 2>/dev/null || echo "go: none on PATH (spc fetches its own)"

# ─── Source ──────────────────────────────────────────────────────────────────
say "frankenphp v${FRANKENPHP_VERSION} (${FRANKENPHP_COMMIT:0:12})"
WORK="$(pwd)/fp-work"
rm -rf "$WORK"
git clone --quiet --depth 1 --branch "v${FRANKENPHP_VERSION}" https://github.com/php/frankenphp.git "$WORK"
HEAD="$(git -C "$WORK" rev-parse HEAD)"
[ "$HEAD" = "$FRANKENPHP_COMMIT" ] || { echo "::error::v${FRANKENPHP_VERSION} is $HEAD, pinned $FRANKENPHP_COMMIT — the tag moved"; exit 1; }

# ─── spc, pinned ─────────────────────────────────────────────────────────────
say "static-php-cli v3 (pinned nightly)"
mkdir -p "$WORK/dist"
curl -fsSL --retry 5 -o "$WORK/dist/spc" "$SPC_URL"
echo "$SPC_SHA256  $WORK/dist/spc" | shasum -a 256 -c - \
  || { echo "::error::spc nightly changed since it was pinned — re-pin it deliberately (hash, run, record)"; exit 1; }
chmod +x "$WORK/dist/spc"
cp "$WORK/dist/spc" "$OUT/spc-macos-x86_64"

# ─── nm, without its stderr ──────────────────────────────────────────────────
# spc v3 builds the list of symbols libphp exports by running
# `nm -g --defined-only -P libphp.a` and parsing what comes back — but its shell
# helper (StaticPHP\Runtime\Shell\Shell::passthru) captures stdout AND stderr into
# ONE buffer, 8 KiB chunk by chunk. nm's warnings landed in the middle of symbol
# lines, so the exported-symbols list held fragments ("T", "_", "ects_new",
# "nd_get_parameter_attribute_str") and the final link died:
#   Undefined symbols for architecture x86_64: "ects_new", referenced from: <initial-undefines>
# (run 39921883089, after PHP and every library had built). A wrapper first on
# PATH hands spc nm's stdout only. Nothing else about the build changes.
# OUTSIDE the checkout: an untracked file in it made Go stamp `vcs.modified=true`
# into the binary (frankenphp-1.13.2-1), where upstream's says false.
NM_SHIM="$(pwd)/fp-nm-shim"
rm -rf "$NM_SHIM" && mkdir -p "$NM_SHIM"
printf '#!/bin/sh\nexec /usr/bin/nm "$@" 2>/dev/null\n' > "$NM_SHIM/nm"
chmod +x "$NM_SHIM/nm"
export PATH="$NM_SHIM:$PATH"
DIRTY="$(git -C "$WORK" status --porcelain)"
[ -z "$DIRTY" ] || { echo "::error::the checkout is not clean before the build:"; echo "$DIRTY"; exit 1; }

# ─── Homebrew's headers stay out of the compile ──────────────────────────────
# On an Intel Mac Homebrew lives in /usr/local, and /usr/local/include is on clang's
# DEFAULT search path, ahead of spc's buildroot. So a library spc builds from source
# is compiled against Homebrew's headers of the same library and linked against
# spc's own archive. That was silent while both were OpenSSL 3. With spc's OpenSSL
# 4.1 (no ENGINE API) it broke curl: run 46571577222 compiled lib/vtls/openssl.c
# against /usr/local/include/openssl (3.x, ENGINE declared — the path is in that
# run's cmake log) and the link failed on _ENGINE_by_id and nine more. Apple
# silicon never sees this: /opt/homebrew is not a default path.
# On a runner the directory is moved aside for the build (brew's tools are
# executables; nothing spc compiles may read a header from there). Anywhere else
# this script touches nothing outside its work dir, and refuses instead.
if [ -d /usr/local/include ] && [ -n "$(ls -A /usr/local/include 2>/dev/null)" ]; then
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    say "moving /usr/local/include aside ($(ls /usr/local/include | wc -l | tr -d ' ') entries)"
    sudo mv /usr/local/include /usr/local/include.rexenv-off
  elif [ -e /usr/local/include/openssl ]; then
    echo "::error::/usr/local/include/openssl exists (Homebrew on an Intel Mac): spc's curl would be compiled against it. brew unlink openssl@3 (and any other library spc builds), then re-run."
    exit 1
  fi
fi

# ─── Build: upstream's script, unmodified ────────────────────────────────────
# RELEASE stays unset: with it, build-static.sh uploads to upstream's release with
# --clobber — never something this repo does to anyone's release, its own included.
say "build-static.sh"
unset RELEASE EMBED PHP_VERSION PHP_EXTENSIONS PHP_EXTENSION_LIBS XCADDY_ARGS MIMALLOC DEBUG_SYMBOLS
# The one input this script does set: the Caddy plugins' VERSIONS. craft.yml names them
# bare (`--with github.com/dunglas/mercure/caddy`), and xcaddy resolves a bare module to
# whatever is newest on the proxy that minute. Run 46675509505 (1 Dec 2026) built the
# pinned v1.13.6 commit hours after mercure v1.1.7 came out and linked that instead of
# the v1.1.6 upstream's own 1.13.6 asset carries — 19 module versions moved and three
# modules (gorilla/mux, nlnwa/whatwg-url, unrolled/secure) were gone; the same commit
# built that morning had matched all 175. The list stays craft.yml's; each version is
# the one the pinned checkout's caddy/go.mod requires, which is what upstream linked.
XCADDY_MODULES="$(sed -n 's/^ *SPC_CMD_VAR_FRANKENPHP_XCADDY_MODULES: *"\(.*\)" *$/\1/p' "$WORK/craft.yml")"
[ -n "$XCADDY_MODULES" ] || { echo "::error::craft.yml names no xcaddy modules (SPC_CMD_VAR_FRANKENPHP_XCADDY_MODULES)"; exit 1; }
XCADDY_ARGS=""
for m in $XCADDY_MODULES; do
  [ "$m" = "--with" ] && continue
  case "$m" in -*|*@*) echo "::error::unexpected xcaddy argument in craft.yml: $m"; exit 1 ;; esac
  v="$(awk -v m="$m" '$1==m && $2 ~ /^v/ {print $2; exit}' "$WORK/caddy/go.mod")"
  [ -n "$v" ] || { echo "::error::caddy/go.mod requires no version of $m"; exit 1; }
  XCADDY_ARGS="$XCADDY_ARGS --with $m@$v"
done
export XCADDY_ARGS="${XCADDY_ARGS# }"
say "xcaddy modules: $XCADDY_ARGS"
( cd "$WORK" && FRANKENPHP_VERSION="$FRANKENPHP_VERSION" OUTPUT_DIR="$WORK/dist" bash ./build-static.sh )
BIN="$WORK/dist/frankenphp-mac-x86_64"
[ -x "$BIN" ] || { echo "::error::build-static.sh produced no $BIN"; exit 1; }
# spc's doctor may `brew install` a tool during the build, and linking a keg recreates
# /usr/local/include. A library header back in there means part of the build may have
# read it — say so rather than ship it.
if [ "${GITHUB_ACTIONS:-}" = "true" ] && [ -d /usr/local/include ]; then
  BACK="$(ls /usr/local/include 2>/dev/null | tr '\n' ' ')"
  echo "headers Homebrew linked during the build: ${BACK:-none}"
  for h in openssl curl nghttp2 nghttp3 ngtcp2 zlib.h brotli zstd.h libxml2 unicode sqlite3.h; do
    [ ! -e "/usr/local/include/$h" ] || { echo "::error::/usr/local/include/$h came back during the build — a library spc builds may have been compiled against Homebrew's copy"; exit 1; }
  done
fi
# The symbol list the shim exists for. The link passing already proves ld found every
# entry (a log fragment is an "Undefined symbols" error, run 39921883089); what this
# rejects is stderr text that happens to name a real symbol — a line with whitespace.
# Entries that are not plain C identifiers ($, ., blank) are legitimate and only
# printed: run 39933030958 had 10 of them and linked fine.
DYNSYM="$WORK/dist/buildroot/lib/libphp.a.dynsym"
if [ -f "$DYNSYM" ]; then
  SYMS="$(cat "$DYNSYM")"
  BAD="$(grep -E '[[:space:]]' <<<"$SYMS" || true)"
  [ -z "$BAD" ] || { echo "::error::log text in $DYNSYM:"; echo "$BAD" | head -20; exit 1; }
  ODD="$(grep -vE '^_[A-Za-z_][A-Za-z0-9_]*$' <<<"$SYMS" || true)"
  [ -z "$ODD" ] || { echo "non-identifier entries (informational):"; echo "$ODD" | cat -vet | head -20; }
  echo "libphp exports $(grep -c . <<<"$SYMS") symbols, none with whitespace"
fi

# ─── Gates ───────────────────────────────────────────────────────────────────
say "gates"
# 1. The version it claims, with the PHP that carries the fix.
VER="$("$BIN" version)"
echo "$VER"
grep -q "^FrankenPHP v${FRANKENPHP_VERSION} PHP ${EXPECT_PHP} " <<<"$VER" \
  || { echo "::error::expected FrankenPHP v${FRANKENPHP_VERSION} with PHP ${EXPECT_PHP}"; exit 1; }

# 2. Mach-O x86_64, the floor survived, and only system libraries — what rexenv's
#    macos_floor_check and its relink step accept.
FILE="$(file "$BIN")"
grep -q 'x86_64' <<<"$FILE" || { echo "::error::not x86_64: $FILE"; exit 1; }
MINOS="$(otool -l "$BIN" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}')"
[ "$MINOS" = "$MACOSX_DEPLOYMENT_TARGET" ] || { echo "::error::minos=$MINOS want $MACOSX_DEPLOYMENT_TARGET"; exit 1; }
DYLIBS="$(otool -L "$BIN" | tail -n +2 | awk '{print $1}')"
NONSYS="$(grep -vE '^(/usr/lib/|/System/)' <<<"$DYLIBS" || true)"
[ -z "$NONSYS" ] || { echo "::error::links non-system dylibs: $NONSYS"; exit 1; }

# 3. It serves PHP: a real request through the embedded runtime, not --version.
PORT=58080
DOC="$(mktemp -d)"
echo '<?php echo "FP_OK:", PHP_VERSION, ":", (int)extension_loaded("pdo_pgsql");' > "$DOC/index.php"
"$BIN" php-server --root "$DOC" --listen "127.0.0.1:$PORT" >/tmp/fp-server.log 2>&1 &
FP_PID=$!
trap 'kill $FP_PID 2>/dev/null || true' EXIT
for _ in $(seq 1 30); do curl -fsS "http://127.0.0.1:$PORT/" >/tmp/fp-out 2>/dev/null && break; sleep 1; done
grep -q "FP_OK:${EXPECT_PHP}:1" /tmp/fp-out 2>/dev/null \
  || { echo "::error::php-server did not answer as PHP ${EXPECT_PHP} with pdo_pgsql"; cat /tmp/fp-server.log; exit 1; }
kill $FP_PID 2>/dev/null || true
trap - EXIT
echo "php-server: served PHP ${EXPECT_PHP} with pdo_pgsql"

# 4. What parity with upstream's arm64 asset is measured against — written here,
#    compared in the workflow's verify job (an Intel runner cannot run arm64).
"$BIN" php-cli -n -r '$e = get_loaded_extensions(); sort($e); echo implode("\n", $e), "\n";' > "$OUT/extensions-x86_64.txt"
"$BIN" php-cli -n -r '$f = get_defined_functions()["internal"]; sort($f); echo implode("\n", $f), "\n";' > "$OUT/functions-x86_64.txt"
"$BIN" build-info > "$OUT/build-info-x86_64.txt"
# 5. Provenance stamped in the binary, as upstream's reads: the pinned commit, a clean
#    tree, and the module labelled as the release it is.
BI="$(cat "$OUT/build-info-x86_64.txt")"
grep -qx "build	vcs.revision=${FRANKENPHP_COMMIT}" <<<"$BI" || { echo "::error::vcs.revision is not $FRANKENPHP_COMMIT"; exit 1; }
grep -qx 'build	vcs.modified=false' <<<"$BI" || { echo "::error::built from a modified tree (vcs.modified)"; exit 1; }
# The module's LABEL is not provenance. xcaddy requires the newest release on the module
# proxy and then replaces it with the local tree, so the label is whatever upstream had
# released by build time: run 46656979790 built the pinned v1.13.6 commit and read
# `dep github.com/dunglas/frankenphp v1.14.0` (out since 21 Nov 2026) — with all 175
# module versions equal to upstream's own 1.13.6 asset. What says which code was built
# is the replacement beside it, and vcs.revision above. So: both frankenphp modules
# must be replaced by THIS checkout, and a label that is not the pinned release is
# printed, not refused.
for mod in "github.com/dunglas/frankenphp:$WORK" "github.com/dunglas/frankenphp/caddy:$WORK/caddy"; do
  name="${mod%%:*}"; dir="${mod#*:}"
  REPL="$(awk -F'\t' -v m="$name" '$1=="dep" && $2==m {getline n; print n}' <<<"$BI")"
  [ "$(awk -F'\t' '{print $1"|"$2"|"$3}' <<<"$REPL")" = "=>|${dir}|(devel)" ] \
    || { echo "::error::$name is not replaced by the pinned checkout ($dir): '$REPL'"; exit 1; }
  LABEL="$(awk -F'\t' -v m="$name" '$1=="dep" && $2==m {print $3}' <<<"$BI")"
  [ "$LABEL" = "v${FRANKENPHP_VERSION}" ] || echo "note: $name is labelled $LABEL (the newest release when this was built); the code is the pinned v${FRANKENPHP_VERSION} checkout"
done
echo "extensions: $(grep -c . "$OUT/extensions-x86_64.txt") · functions: $(grep -c . "$OUT/functions-x86_64.txt")"

# ─── Licences ────────────────────────────────────────────────────────────────
# We are the distributor of these bytes, and they carry three kinds of code: the C
# libraries spc built (their sources are on disk), PHP itself, and every Go module
# Caddy and FrankenPHP link (named, with versions, by the binary's own build-info).
say "licences"
LIC="$OUT/licenses"
mkdir -p "$LIC"
cp "$(cd "$(dirname "$0")/.." && pwd)/licenses/PHP-3.01.txt" "$LIC/"
SRC_ROOT="$WORK/dist/source"
[ -d "$SRC_ROOT" ] || SRC_ROOT="$(find "$WORK/dist" -maxdepth 2 -type d -name source | head -1)"
[ -n "$SRC_ROOT" ] && [ -d "$SRC_ROOT" ] || { echo "::error::cannot find spc's source directory under $WORK/dist"; exit 1; }
missing=""
for d in "$SRC_ROOT"/*/; do
  name="$(basename "$d")"
  for f in LICENSE LICENSE.txt LICENSE.TXT LICENSE.md LICENCE LICENCE.txt COPYING COPYING.txt \
           COPYRIGHT Copyright copyright LICENSE-MIT LICENSE.MIT NOTICE doc/COPYING.LGPL doc/COPYING \
           README/LICENSE.md; do
    if [ -f "$d$f" ]; then cp "$d$f" "$LIC/${name}.$(basename "$f")"; continue 2; fi
  done
  if [ "$name" = sqlite ]; then
    printf '%s\n' "SQLite is in the public domain: https://sqlite.org/copyright.html" \
      "The amalgamation ships no licence file; this note stands in for one." > "$LIC/sqlite.PUBLIC-DOMAIN.txt"
    continue
  fi
  missing="$missing $name"
done
# Go modules: fetched by the exact versions build-info names, through the module
# proxy, which verifies them against sum.golang.org.
command -v go >/dev/null || { echo "::error::Go is needed to collect the Go modules' licences"; exit 1; }
GOLIC="$LIC/go"
mkdir -p "$GOLIC"
# The two frankenphp modules are taken at the PINNED release, whatever their label says
# (see gate 5): the licence that ships is the one of the code that was built.
GOMODS="$(awk -F'\t' -v v="v${FRANKENPHP_VERSION}" '$1=="dep" && $3 ~ /^v/ { if ($2 ~ /^github.com\/dunglas\/frankenphp(\/caddy)?$/) print $2"@"v; else print $2"@"$3 }' "$OUT/build-info-x86_64.txt")"
while read -r m; do
  [ -n "$m" ] || continue
  # A failed download is named, with go's own words, after three tries. Under
  # `set -o pipefail` it used to end the script inside this substitution with nothing
  # printed: run 46732617494 died 22 s into this loop and its log does not say on which
  # module or why (all 175 download from a Linux container).
  dir=""; err=""
  for try in 1 2 3; do
    if json="$(cd "$(mktemp -d)" && GOFLAGS=-mod=mod go mod download -json "$m" 2>&1)"; then
      dir="$(sed -n 's/.*"Dir": "\(.*\)".*/\1/p' <<<"$json")"; err=""; break
    fi
    err="$json"; sleep $((try * 5))
  done
  [ -z "$err" ] || { echo "::error::go mod download $m failed three times:"; echo "$err"; exit 1; }
  safe="$(tr '/@' '__' <<<"$m")"
  for f in LICENSE LICENSE.txt LICENSE.md LICENCE COPYING NOTICE LICENSE-APACHE LICENSE-MIT UNLICENSE; do
    if [ -n "$dir" ] && [ -f "$dir/$f" ]; then cp "$dir/$f" "$GOLIC/${safe}.${f}"; continue 2; fi
  done
  missing="$missing $m"
done <<<"$GOMODS"
echo "collected $(find "$LIC" -type f | wc -l | tr -d ' ') licence files ($(grep -c . <<<"$GOMODS") Go modules)"
if [ -n "$missing" ]; then
  echo "::error::no licence file found for:$missing"
  echo "::error::we distribute these bytes — find the licence, or record WHY one ships without it."
  exit 1
fi

# ─── Package ─────────────────────────────────────────────────────────────────
say "package"
cp "$BIN" "$OUT/frankenphp-mac-x86_64"
tar -C "$OUT" -czf "$OUT/licenses-frankenphp-${FRANKENPHP_VERSION}-mac-x86_64.tar.gz" licenses && rm -rf "$LIC"
( cd "$OUT" && shasum -a 256 frankenphp-mac-x86_64 licenses-frankenphp-*.tar.gz spc-macos-x86_64 | tee SHA256SUMS )
ls -lh "$OUT"
