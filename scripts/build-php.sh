#!/usr/bin/env bash
# Build PHP 8.x (cli + fpm) as a statically-dep-linked Mach-O — or, on a Linux
# runner, a fully static musl ELF — via static-php-cli, with the extension set static-php.dev's "bulk" builds carry **plus the one it
# is missing: `pdo_pgsql`**.
#
# ─── Why this build exists at all ────────────────────────────────────────────
#
# rexenv took its 8.x binaries from static-php.dev's bulk builds, which is a good
# deal: somebody else's CI, a wide extension set, a new patch within days. It has
# one hole, and the hole is not small.
#
# **The bulk builds have `pgsql` and no `pdo_pgsql`** — and their PDO advertises
# `pgsql` anyway. Measured 9 Sep 2026 against real clusters (PostgreSQL 16.14,
# 17.10, 18.6) with the shipped 8.3 and 8.4:
#
#   php -m                          → pgsql, no pdo_pgsql
#   extension_loaded('pdo_pgsql')   → false   (on all seven versions rexenv ships)
#   PDO::getAvailableDrivers()      → mysql, pgsql, sqlite   ← says otherwise
#   pg_connect(...)                 → connects, queries, fine
#   new PDO('pgsql:...')            → TCP accepted, startup packet NEVER SENT;
#                                     the server closes it on authentication_timeout
#                                     ("server closed the connection unexpectedly")
#   the same call from Homebrew PHP  → connects instantly, same server
#
# So a driver that announces itself and then stalls for a minute. Laravel's
# `pgsql` connection and any PDO-based app go through exactly that call, which is
# why rexenv refuses to create a PostgreSQL-backed site today
# (rexenv `core::php::PDO_PGSQL_IN_BUNDLED_PHP`, ledger #545).
#
# And it is fixable here: an spc build of the same PHP with `pdo_pgsql` in the
# extension list produces `extension_loaded('pdo_pgsql') === true` and a working
# connection — built and measured locally on 9 Sep 2026 (PHP 8.3.33, arm64,
# 161 s: `ok 42` out of a real PostgreSQL 18.6). This script is that experiment
# turned into an artifact, which is why the PostgreSQL gate below is a REAL
# CONNECTION and not a module-list check: the module list is what lied.
#
# The Linux lanes (23 Oct 2026) exist for the same reason the macOS ones do, plus
# one: static-php.dev's bulk Linux builds have the same `pdo_pgsql` hole, AND they
# stopped at 8.5.8 / 8.4.23 / 8.3.32 / 8.2.32 — so when the 21 Oct critical release
# (CVE-2026-109618/109619, unauthenticated RCE through FPM) landed, there was no
# Linux build of any fixed patch to pin. The OS is read from `uname`, exactly as in
# build-php74.sh, and the artifact name carries it.
#
# Usage: scripts/build-php.sh <version> <aarch64|x86_64> <outdir> [prebuilt]
set -euo pipefail
case "$(uname -s)" in
  Darwin) OS_NAME=macos ;;
  Linux)  OS_NAME=linux ;;
  *) echo "::error::unsupported build host: $(uname -s)"; exit 1 ;;
esac

PHP_VERSION="${1:?php version required, e.g. 8.3.33}"
ARCH="${2:?arch required: aarch64 or x86_64}"
OUT="${3:?output dir required}"
# spc's pre-built dependency archives. On by default (a source build of ICU alone
# dominates the run); the toggle exists so a dependency can be ruled out as a
# failure cause without editing this file, exactly as in build-php74.sh.
PREBUILT="${4:-true}"

case "$PHP_VERSION" in
  8.*) ;;
  *) echo "::error::this script builds 8.x — 7.4 has its own (patched source, C23 flags): scripts/build-php74.sh"; exit 1 ;;
esac

# ─── Pins ────────────────────────────────────────────────────────────────────
# static-php-cli, pinned to bytes: the tool that builds a pinned artifact should
# itself be pinned. Same version and digests as the 7.4 build — one tool, one pin.
SPC_VERSION="2.8.5"
SPC_SHA256_macos_aarch64="acf2f25d56d0cbf8e65aa82e5054fef555f7be7c5c38046c6e0819f266d83225"
SPC_SHA256_macos_x86_64="e8b798048f62ca4960764196543b60ae703f7174aa418824cf542aeec1d2cd6a"
SPC_SHA256_linux_aarch64="675a3840dcdc4ed041fe20eaa54310ce019a9984c1c03951df9ec66df5795213"
SPC_SHA256_linux_x86_64="523ba4279c54c7a377156c0dd3a36adf92ee64b01e9a7f5e9e2ec084b8e458e5"

# The oldest macOS these binaries run on. 12.0 is spc's own macOS default and the
# floor every PHP rexenv already ships was built at — measured, not assumed, and
# asserted per artifact below so a runner-image change is a build failure here
# rather than a discovery on somebody's older Mac.
export MACOSX_DEPLOYMENT_TARGET="12.0"
[ "$OS_NAME" = macos ] || unset MACOSX_DEPLOYMENT_TARGET

# PostgreSQL used by the connect gate. A real server, because the thing this
# build exists to fix is invisible to every check that does not open a socket.
PG_BREW_FORMULA="postgresql@16"
# Overridable for a laptop where 55432 is taken (a Docker container held it on
# 20 Dec 2026 and the gate died on "could not bind" after a full build).
PG_GATE_PORT="${PG_GATE_PORT:-55432}"

case "$ARCH" in
  aarch64) MAC_ARCH=arm64 ;;
  *)       MAC_ARCH="$ARCH" ;;
esac

# ─── Compiler flags: the C23 default vs PHP 8.0/8.1's sources ────────────────
#
# The runner's clang defaults to `-std=gnu23`, which REMOVED K&R function
# definitions. PHP 8.0 and 8.1 still contain them — measured, not predicted, on
# run 34346526410, where both minors died on both arches while 8.2-8.5 built
# clean:
#
#   ext/bcmath/libbcmath/src/init.c:65: error: unknown type name 'num'
#   ext/libxml/libxml.c:431: error: expected ')'
#
# `-std=gnu17` for those two, applied to PHP'S OWN compile only. NOT via
# SPC_DEFAULT_C_FLAGS, which spc feeds to every library it builds: the moment a
# C++ dependency appears (libjxl, through imagick → ImageMagick) that fails with
# `invalid argument '-std=gnu17' not allowed with 'C++'`. build-php74.sh learned
# that one the expensive way; this is the same lesson, not a new one.
#
# The value RESTATES spc's own default for these versions (from the failing make
# line in that run) because the loader fills UNSET variables only — setting this
# replaces the default rather than extending it, so anything left out is lost.
# Everything this script reads from the repository is resolved to an ABSOLUTE
# path HERE, before the first `cd`. The parity gate below took its reference as
# `$(dirname $0)/../docs/...`, which is correct where the script starts and
# meaningless after `cd "$WORK"` — so in CI the file was "not found" and the gate
# printed a warning and passed. It was green on the laptop only because it was
# invoked by absolute path. A guard whose input path can go missing is a guard
# that reports success when it has checked nothing.
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PHP_MINOR="${PHP_VERSION%.*}"
PARITY_REF="$REPO_ROOT/docs/bulk-modules-${PHP_MINOR}.txt"
PHP_LICENSE="$REPO_ROOT/licenses/PHP-3.01.txt"

# swoole's own floor. spc pins the swoole source to `v6.*` (config/source.json),
# and swoole 6 refuses to compile below 8.2 — "require PHP version 8.2 or later",
# which is what killed both old minors on run 34351885411 once the C23 flag had
# cleared the first wall. Upstream's bulk 8.0/8.1 DO carry swoole, so dropping it
# would be a parity loss; they carry an older release, and so do these.
# swoole's floor is per RELEASE, not "6 needs 8.2" — which is what I assumed from
# one error message and what cost 8.1 a build. spc pins swoole to `v6.*`, and the
# 6.2.x it resolved refuses to compile below PHP 8.2 ("require PHP version 8.2 or
# later"). **6.1.7 compiles on 8.1 and is what upstream's own 8.1 build uses** —
# read out of their artifact (`phpversion("swoole")`), not guessed. Pinning 5.1.7
# there instead cost 24 functions: swoole 5 has no `stdext`, so
# `swoole_str_*` / `swoole_array_*` were missing, which the function gate caught.
SWOOLE_5="https://github.com/swoole/swoole-src/archive/refs/tags/v5.1.7.tar.gz"
SWOOLE_61="https://github.com/swoole/swoole-src/archive/refs/tags/v6.1.7.tar.gz"
# 8.2 and later pin swoole too. spc's `v6.*` is "the newest 6.x on the day", so the
# same workflow builds a different swoole every time upstream tags one: v6.2.3 (after
# the 10 Sep 2026 builds) calls `sw_usleep()` in src/core/misc.cc and declares it
# nowhere, so 8.3.33 died there on BOTH arm64 and x86_64 (run 37474234647, 6 Oct 2026).
# 6.2.2 is what every published 8.2–8.5 carries (`phpversion("swoole")` on php-8x-4…7).
# Moving it is a deliberate bump, with its own build, never a side effect of a date.
SWOOLE_62="https://github.com/swoole/swoole-src/archive/refs/tags/v6.2.2.tar.gz"
# One --custom-url FLAG PER SOURCE. Comma-joining them makes spc treat the whole
# string as a single URL: it fetched
# "…/v5.1.7.tar.gz,php-src:file:///…patched.tar.gz" and 404'd, having reported it
# as "Downloading source swoole from custom url".
#
# Same shape for protobuf: spc pins PECL protobuf 5.34.1, whose sources use
# Zend API that PHP 8.0 does not have (`ext/protobuf/map.c:613: expected
# identifier`, then a wall of undeclared arginfo symbols). Upstream's bulk 8.0
# carries protobuf too, on an older release — so, again, an older release here
# rather than a dropped extension.
PROTOBUF_3="https://pecl.php.net/get/protobuf-3.25.3.tgz"
CUSTOM_URL_ARGS=()
case "$PHP_VERSION" in
  8.0.*) CUSTOM_URL_ARGS+=(--custom-url="swoole:$SWOOLE_5" --custom-url="protobuf:$PROTOBUF_3") ;;
  8.1.*) CUSTOM_URL_ARGS+=(--custom-url="swoole:$SWOOLE_61") ;;
  *)     CUSTOM_URL_ARGS+=(--custom-url="swoole:$SWOOLE_62") ;;
esac

# The PECL extensions spc takes from `pecl.php.net/get/<name>` — "whatever PECL
# serves today" — are pinned for the same reason swoole is, and this one was not a
# near miss: the first local build of 8.5.13 (30 Nov 2026) came out with
# `phpversion("redis")` = 6.4.0RC2, a BETA (PECL's own allreleases.xml: 6.4.0RC2
# `beta`, 6.3.0 `stable`), and opentelemetry 1.5.0 for 1.4.2. Functions, constants,
# modules and configure flags were identical to php-8x-9's 8.5.12, so every gate
# passed; one new class (`RedisBlessScanIterator`) is what gave it away. A security
# patch must not carry a release candidate of something else as a side effect.
#
# These are the versions EVERY published 8.x of ours carries, read out of the
# artifacts (`phpversion()` on 8.0.30, 8.1.34, 8.2.35, 8.3.36, 8.4.27, 8.5.12).
# Moving one is a deliberate bump with its own build, never the date's.
PECL="https://pecl.php.net/get"
CUSTOM_URL_ARGS+=(
  --custom-url="redis:$PECL/redis-6.3.0.tgz"
  --custom-url="apcu:$PECL/apcu-5.1.28.tgz"
  --custom-url="ext-imagick:$PECL/imagick-3.8.1.tgz"
)
case "$PHP_VERSION" in
  8.0.*) ;;  # upstream's bulk 8.0 has no opentelemetry (docs/bulk-modules-8.0.txt)
  *)     CUSTOM_URL_ARGS+=(--custom-url="opentelemetry:$PECL/opentelemetry-1.4.2.tgz") ;;
esac
case "$PHP_VERSION" in
  8.0.*|8.1.*|8.2.*|8.3.*) ;;  # imap is still bundled in php-src there
  *)     CUSTOM_URL_ARGS+=(--custom-url="ext-imap:$PECL/imap-1.0.3.tgz") ;;
esac

# PHP 8.0 needs one more: `ext/libxml/libxml.c:431` writes
# `int compression ATTRIBUTE_UNUSED)`, and ATTRIBUTE_UNUSED is a libxml2 macro
# that libxml2 2.12 took out of the public headers (we build against 2.15). PHP
# 8.1 rewrote those signatures; 8.0, EOL since Nov 2023, never got the change.
# Supplying the macro is the whole fix — no source patch, and it cannot affect
# any other minor because it is only defined here.
#
# It is defined EMPTY, not as `__attribute__((unused))`, and that is not a style
# choice: this flag travels through make into a `/bin/sh -c` command line, where
# the parentheses ended the word — every compile died with
# `syntax error near unexpected token '('` before clang saw anything. Empty
# expands `int compression ATTRIBUTE_UNUSED)` to `int compression )`, which is
# what the parameter needed to be all along.
OLD_MINOR_CFLAGS="-g -fstack-protector-strong -fpic -fpie -Werror=unknown-warning-option --target=${MAC_ARCH}-apple-darwin -Os -Wno-strict-prototypes -std=gnu17 -Wno-incompatible-function-pointer-types"
# Linux: build-php74.sh's measured line — no `--target` (the musl cross toolchain IS
# the target), gcc's spelling of the pointer-type warning, and `-fPIC -fPIE` because
# the small GOT overflows linking sapi/cli/php on aarch64 (run 35998030865).
[ "$OS_NAME" = macos ] || OLD_MINOR_CFLAGS="-g -fstack-protector-strong -fPIC -fPIE -Os -std=gnu17 -Wno-incompatible-pointer-types"
case "$PHP_VERSION" in
  8.1.*)
    export SPC_CMD_VAR_PHP_MAKE_EXTRA_CFLAGS="$OLD_MINOR_CFLAGS"
    ;;
  8.0.*)
    export SPC_CMD_VAR_PHP_MAKE_EXTRA_CFLAGS="$OLD_MINOR_CFLAGS -DATTRIBUTE_UNUSED="
    # 8.0 also needs a PATCHED SOURCE — see the patch step below. Its `intl`
    # compiles as C++11 while the ICU this links (78) needs C++17 in its own
    # headers, and neither `CXXFLAGS` in the environment nor `CXXFLAGS=…` as a
    # configure argument changes that (both measured, same errors): ext/intl
    # asks for its standard itself, and its flag lands last.
    PATCH_INTL_CXX17=1
    ;;
esac

# ─── Extension set ───────────────────────────────────────────────────────────
# **Parity with the bulk builds, derived from a shipped binary rather than from
# a list somebody typed**: `php -m` on rexenv's pinned 8.3.31 bulk artifact, minus
# the core/always-on modules (core, date, hash, json, libxml, mysqlnd, pcre, pdo,
# random, reflection, session's deps, spl, standard), plus the two PDO drivers.
#
# Parity is the point. This build REPLACES the upstream one for the versions it
# covers, so anything dropped here is a capability a user had yesterday and does
# not have today — the failure mode that is discovered on somebody's site.
#
#   pdo_pgsql   the whole reason this file exists (see the header)
#   pdo_sqlite  bulk's PDO advertises `sqlite` and pdo_sqlite works there, but it
#               is a builtin driver that never appears in `php -m` — named here
#               so parity is a fact rather than an inference from a driver list
#               that has already been caught lying once.
# The BASE set: everything this build knows how to ask spc for. What is actually
# built is this list INTERSECTED with the minor's parity reference, plus the two
# PDO drivers that never appear in a module list.
#
# Derived rather than hand-maintained per version, because the upstream sets are
# not the same across minors and the differences are real version floors: 8.0's
# bulk build has no `opentelemetry`, and asking for it there would fail a build
# to add something the artifact it replaces never had. Reading the floor off the
# artifact is the same discipline as the parity gate itself — the alternative is
# six lists somebody has to remember to edit.
BASE_EXTS="apcu bcmath bz2 calendar ctype curl dba dom event exif fileinfo filter ftp gd gmp iconv imagick imap intl mbstring mysqli opcache opentelemetry openssl pcntl pdo_mysql pgsql phar posix protobuf readline redis session shmop simplexml soap sockets sodium sqlite3 swoole sysvmsg sysvsem sysvshm tokenizer xml xmlreader xmlwriter xsl zip zlib"

# ALWAYS added, never in a module list. Three extensions that `php -m` does not
# print, which is exactly why the parity file cannot carry them and why each had
# to be found the hard way:
#
#   pdo_pgsql   the reason this file exists (ledger #545)
#   pdo_sqlite  a builtin PDO driver, reported only by getAvailableDrivers()
#   mbregex     **mbstring's regex half** — `mb_split`, `mb_ereg`, `mb_str_split`'s
#               regex paths. spc builds it as a SEPARATE extension against
#               oniguruma, and PHP reports it inside `mbstring`, so a build
#               without it lists `mbstring` and is missing a dozen functions.
#               Laravel's `Str::studly` calls `mb_split`, so EVERY artisan
#               command died with
#               `Call to undefined function Illuminate\Support\mb_split()`
#               on php-8x-1 and -2. Found by a user creating a site, 10 Sep 2026.
#               This is the pdo_pgsql shape a second time: a name in `php -m`
#               is not a capability, and a gate that compares names cannot see
#               the difference — see the function-parity gate below.
ALWAYS_EXTS="pdo_pgsql pdo_sqlite mbregex"

# TRIAGE ONLY: extensions to leave out of this build, comma-separated, via the
# environment. It exists because "which extension makes the built binary abort on
# ONE arch" is a question only a build can answer, and bisecting it by editing the
# script means a commit per guess. A build that uses it is NOT publishable — the
# workflow refuses — because it is by definition a build that dropped something
# the parity list says users have.
SKIP_EXTS="${SKIP_EXTS:-}"

[ -f "$PARITY_REF" ] || { echo "::error::no parity reference at $PARITY_REF — it decides the extension set AND the gate; refusing to guess"; exit 1; }
EXTS=""
for e in $BASE_EXTS; do
  case ",$SKIP_EXTS," in
    *",$e,"*) echo "::warning::SKIPPING $e — triage build, not publishable"; continue ;;
  esac
  if grep -qxF "$e" "$PARITY_REF"; then
    EXTS="${EXTS:+$EXTS,}$e"
  else
    echo "skipping $e — the bulk $PHP_MINOR build does not have it either"
  fi
done
for e in $ALWAYS_EXTS; do EXTS="${EXTS:+$EXTS,}$e"; done

# Libraries named explicitly rather than taken via --with-suggested-libs: the
# suggestion graph pulls things nothing here needs (qdbm, libavif) into the same
# link line that PHP's gd check RUNS a conftest against, and a library that traps
# on load then fails the build blaming gd. Same reasoning as build-php74.sh, and
# the same list plus what the wider 8.x set needs.
# `libavif` is in the list because the FUNCTION gate said so on its first run:
# upstream's gd has `imageavif`/`imagecreatefromavif` and ours did not. Both
# builds print `gd` in `php -m` — the same shape as mbregex inside mbstring, and
# the reason a name diff cannot be the only gate. (build-php74.sh excludes avif
# deliberately: PHP 7.4's gd has no avif support at all, so there it would be a
# library nothing can call. Here upstream ships it, so we do.)
# `qdbm`, `liblz4` and `zstd` are here for the same reason `libavif` and `onig`
# are: upstream builds against them and the difference is INVISIBLE to both other
# gates. Measured 10 Sep 2026 on the artifacts, not reasoned about —
#
#   dba_handlers()   upstream: cdb, cdb_make, inifile, flatfile, qdbm
#                    ours:     cdb, cdb_make, inifile, flatfile
#   Redis::COMPRESSION_*  upstream: NONE, ZSTD, LZ4   ours: NONE
#
# — neither of which changes a module name or a function name. This is the third
# form of the same lesson: `php -m` sees names, `get_defined_functions()` sees
# functions, and a handler list or a class constant is neither. The FLAG gate is
# what sees these, which is why it exists and why a divergence has to be a
# decision rather than an oversight.
#
# (build-php74.sh excludes qdbm deliberately — there it was pulled in by
# `--with-suggested-libs` and landed in the gd RUN test's link line. Named
# explicitly here, it is a dba backend and nothing else.)
LIBS="freetype,libjpeg,libwebp,libavif,libpng,zlib,bzip2,gmp,libxslt,libedit,imagemagick,libevent,postgresql,openssl,libzip,icu,onig,qdbm,liblz4,zstd"
# Linux only: what the FLAG gate found on the first Linux run (39910955299, 8.3.32,
# both arches) — upstream's Linux bulk sets `--enable-iouring --enable-uring-socket`
# (swoole's io_uring, from liburing) and `--with-fpm-acl` (php-fpm's listen.acl_users /
# acl_groups, from libacl). spc turns each on when the library is in the build. macOS
# has neither, and upstream's macOS build sets neither.
[ "$OS_NAME" = linux ] && LIBS="$LIBS,liburing,libacl"

# A build without swoole (8.6 on 30 Nov 2026: every swoole release refuses it) has
# to name nghttp2 itself. curl is built against nghttp2 below, on purpose, and until
# now swoole's own dependency on nghttp2 was what put `-lnghttp2` on PHP's link
# line; without it sapi/cli/php failed to link — 46 undefined `_nghttp2_*` symbols
# out of libcurl.a(http2.c.o), measured on the first 8.6 build that got that far.
# And a build without imagick has no caller for ImageMagick.
# brotli is the same story one build later: five undefined `_BrotliDecoder*` out of
# libcurl.a(content_encoding.c.o). Both are what the libcurl step below builds curl
# against (`curl,openssl,zlib,brotli,nghttp2,zstd`); the other three are already here.
case ",$EXTS," in *,swoole,*) ;; *) LIBS="$LIBS,nghttp2,brotli" ;; esac
case ",$EXTS," in *,imagick,*) ;; *) LIBS="${LIBS/,imagemagick/}" ;; esac

# Extensions the app cannot run without, asserted on the BUILT binary: spc will
# happily drop one that failed to configure and still produce a working php.
# `phar` leads the list because rexenv runs WP-CLI and Composer as phars through
# the site's PHP — a build without it passes `php -v` and fails every WordPress
# action (that is not hypothetical; it shipped once, see build-php74.sh).
# `pdo_pgsql` is here for the same class of reason, one step further: it must be
# present AND it must connect.
REQUIRED_EXTS="phar mysqli pdo_mysql pdo_pgsql pgsql curl gd mbstring json xml dom openssl zip sodium intl posix opcache"

say() { printf '\n\033[1m▸ %s\033[0m\n' "$*"; }

# ─── Toolchain ───────────────────────────────────────────────────────────────
say "toolchain ($OS_NAME $ARCH)"
if [ "$OS_NAME" = macos ]; then
  clang --version | head -2
  echo "MACOSX_DEPLOYMENT_TARGET=$MACOSX_DEPLOYMENT_TARGET"
else
  gcc --version | head -1
  head -2 /etc/os-release
fi
echo "pre-built deps: $PREBUILT"
echo "parity reference: $(basename "$PARITY_REF")"
echo "PHP EXTRA_CFLAGS=${SPC_CMD_VAR_PHP_MAKE_EXTRA_CFLAGS:-<spc default>}"

# ─── PHP 8.6 on spc 2.8.5: no micro patches ──────────────────────────────────
# spc 2.8.5 knows minors 8.0–8.5 (`$serial` in SourcePatcher::patchMicro). For 8.6
# `array_search` answers false, the loop starts at index 0, and it applies phpmicro's
# `cli_checks_80.patch` — the PHP 8.0 one — to 8.6's tree, where it fails
# (measured 30 Nov 2026: "Patch apply failed … cli_checks_80.patch"). Those patches
# serve the micro SAPI, which this build never makes (--build-cli --build-fpm).
case "$PHP_VERSION" in
  8.6.*) export SPC_MICRO_PATCHES="" ;;
esac

# ─── PHP 8.6 on spc 2.8.5: `--with-pic` ──────────────────────────────────────
# spc 2.8.5 appends `--with-pic` to PHP's configure line itself (not through
# SPC_CMD_PREFIX_PHP_CONFIGURE), and PHP 8.6's configure refuses it: "The Libtool
# --with-pic/--without-pic configure option is obsolete. Use --enable-pic/
# --disable-pic instead." (measured 30 Nov 2026). The prefix IS ours to set, so it
# names a wrapper that swaps the one flag and runs the real configure.
case "$PHP_VERSION" in
  8.6.*)
    CONFIGURE_WRAP="$(pwd)/configure-86.sh"
    cat > "$CONFIGURE_WRAP" <<'WRAP'
#!/bin/bash
args=()
for a in "$@"; do
  case "$a" in --with-pic) args+=(--enable-pic) ;; *) args+=("$a") ;; esac
done
exec ./configure "${args[@]}"
WRAP
    chmod +x "$CONFIGURE_WRAP"
    export SPC_CMD_PREFIX_PHP_CONFIGURE="$CONFIGURE_WRAP --prefix= --with-valgrind=no --enable-shared=no --enable-static=yes --disable-all --disable-phpdbg"
    ;;
esac

# ─── static-php-cli ──────────────────────────────────────────────────────────
say "static-php-cli $SPC_VERSION"
WORK="$(pwd)/spc-work"
mkdir -p "$WORK" && cd "$WORK"
curl -fSL -o spc.tar.gz \
  "https://github.com/crazywhalecc/static-php-cli/releases/download/${SPC_VERSION}/spc-${OS_NAME}-${ARCH}.tar.gz"
EXPECT="SPC_SHA256_${OS_NAME}_${ARCH}"
echo "${!EXPECT}  spc.tar.gz" | shasum -a 256 -c - \
  || { echo "::error::spc checksum mismatch — refusing to build with an unpinned tool"; exit 1; }
tar xzf spc.tar.gz && chmod +x spc
./spc --version

# ─── Build ───────────────────────────────────────────────────────────────────
# ─── PHP 8.0: a one-line source patch, for the same reason 7.4 has one ───────
#
# `ext/intl/config.m4` in 8.0 says `PHP_CXX_COMPILE_STDCXX(11, mandatory, …)`,
# so intl compiles as C++11 — while the ICU this build links (78) needs C++17 in
# its own headers (`unicode/stringpiece.h:135: no template named 'is_same_v'`).
# PHP 8.1 asks for 17 when ICU requires it; 8.0, EOL since Nov 2023, never got
# that change, so the patch IS what 8.1 does, applied to 8.0.
#
# The source is the 8.0 SECURITY BACKPORT, not php.net's 8.0.30 tarball: the
# 21 Oct 2026 critical release (CVE-2026-109618, CVE-2026-109619 — unauthenticated
# RCE through FPM) reached 8.0 only as a minimal backport on shivammathur's
# PHP-8.0-security-backports branch, exactly as 8.1's did (see the 8.1 block
# below for why it is mirrored and pinned, and what the two assertions are for).
# It still calls itself 8.0.30.
#
# A git archive, so there is no pre-generated `configure` — spc runs buildconf,
# and `config.m4` is what decides. `configure` is patched too when present, so
# a source that ships one cannot turn this into a quiet no-op. The number of
# substitutions is asserted for the same reason: a source that stops containing
# the string must fail the build rather than build the old way and be
# discovered by whoever needs intl.
if [ "${PATCH_INTL_CXX17:-}" = "1" ]; then
  say "patch: intl C++11 → C++17 (PHP $PHP_VERSION)"
  # 5d85325de4b7 (branch head, 24 Nov 2026) adds the 19 Nov 2026 security release —
  # the twelve advisories of php.net's 8.2.36, each a commit on this branch (titles
  # read 30 Nov 2026; GHSA-5j3f-64r7-f564 is asserted below). 190a0202b460 is what
  # php-8x-11 / php-8x-linux-2 were built from and stays mirrored in those releases.
  #
  # 27964b7474b6 (branch head, 18 Dec 2026) adds the 17 Dec 2026 security release —
  # the advisories of php.net's 8.2.37, each a titled commit (read 20 Dec 2026), plus
  # shivammathur's own mysqlnd/FastCGI/Firebird hardening of 17-18 Dec. The branch was
  # REBASED: 5d85325de4b7 is no longer its ancestor, so that pin lives on only in
  # php-8x-12 / php-8x-linux-3, where its tarball is mirrored. Asserted below by the
  # multibyte shell-escaping fix of GHSA-8w5p-3fr7-83xp.
  BACKPORT_COMMIT="27964b7474b63884b8c73239feefb6076919c9b8"
  BACKPORT_SHA256="4a0ab4cd5c71d8717f929781cb96903ded9999ec9d7d719d3dcfd3b70602a2ab"
  say "php-src: 8.0 security backports (${BACKPORT_COMMIT:0:12})"
  curl -fSL -o php-src-backports.tar.gz \
    "https://github.com/shivammathur/php-src-backports/archive/${BACKPORT_COMMIT}.tar.gz"
  echo "$BACKPORT_SHA256  php-src-backports.tar.gz" | shasum -a 256 -c - \
    || { echo "::error::php-src checksum mismatch — refusing to patch an unpinned source"; exit 1; }
  rm -rf patched && mkdir patched && tar -C patched -xzf php-src-backports.tar.gz
  BP_NAME="php-src-backports-${BACKPORT_COMMIT}"
  SRC_DIR="patched/$BP_NAME"
  grep -q "#define PHP_VERSION \"${PHP_VERSION}\"" "$SRC_DIR/main/php_version.h" \
    || { echo "::error::backported source is not PHP ${PHP_VERSION}"; exit 1; }
  grep -q 'zend_mm_safe_error_ex' "$SRC_DIR/Zend/zend_alloc.c" \
    || { echo "::error::backported source lacks the CVE-2026-109618/109619 fix"; exit 1; }
  grep -q 'env_path_info && pilen > slen' "$SRC_DIR/sapi/cgi/cgi_main.c" \
    || { echo "::error::backported source lacks the 19 Nov 2026 fixes (GHSA-5j3f-64r7-f564)"; exit 1; }
  grep -q 'php_escape_shell_mb_has_syntax' "$SRC_DIR/ext/standard/exec.c" \
    || { echo "::error::backported source lacks the 17 Dec 2026 fixes (GHSA-8w5p-3fr7-83xp)"; exit 1; }
  mkdir -p "$OUT"
  cp php-src-backports.tar.gz "$OUT/php-src-backports-${BACKPORT_COMMIT:0:12}.tar.gz"
  HITS=0
  for f in "$SRC_DIR/configure" "$SRC_DIR/ext/intl/config.m4"; do
    [ -f "$f" ] || continue
    n="$(grep -c -e '-std=c++11' -e 'COMPILE_STDCXX(11' "$f" || true)"
    HITS=$((HITS + n))
    sed -i.orig -e 's/-std=c++11/-std=c++17/g' -e 's/COMPILE_STDCXX(11/COMPILE_STDCXX(17/g' "$f" && rm -f "$f.orig"
  done
  [ "$HITS" -gt 0 ] || { echo "::error::found no C++11 request to raise in $PHP_VERSION — the patch would be a no-op"; exit 1; }
  echo "  raised $HITS C++11 requests to C++17"
  tar -C patched -czf php-src-patched.tar.gz "$BP_NAME"
  rm -rf patched
  CUSTOM_URL_ARGS+=(--custom-url="php-src:file://$(pwd)/php-src-patched.tar.gz")
  echo "  patched source: $(shasum -a 256 php-src-patched.tar.gz | cut -d' ' -f1)"
fi

# ─── PHP 8.4+: a stray `ext/imap/` in php.net's tarball ──────────────────────
#
# imap left php-src in 8.4 and comes from PECL; spc extracts it into
# `php-src/ext/imap`. The 21 Oct 2026 security release (8.4.27, 8.5.12) put ONE
# file back there — `ext/imap/tests/oom_imap_mime_header_decode.phpt`, a test of
# the PECL extension carried by the OOM fix — so the directory exists, spc logs
# "Source [ext-imap] already extracted … skip!", and the build dies reading an
# `ext/imap/config.m4` that was never written:
#   ✗ File system error: Reading file …/php-src/ext/imap/config.m4 failed
# Measured on run 39850435442: all four 8.4.27/8.5.12 jobs, both arches.
#
# The fix is to hand spc the release tarball WITHOUT that stub. The tarball is
# pinned (php.net's own sha256, checked against releases/index.php?json), the
# stub is removed only when it holds no config.m4, and a pin row is REQUIRED for
# any 8.4+/8.5+ version whose tarball has the stub — so the next patch either
# ships without it (nothing happens) or stops here and says which line to add.
PHP_SRC_SHA256=""
case "$PHP_VERSION" in
  8.4.27) PHP_SRC_SHA256="dcf93923b0e38e0d5252b25b796520b5a47761a08b3488b6d0b5d1115764d3f0" ;;
  8.5.12) PHP_SRC_SHA256="08bc2eba2a588654ade1357174aa646b761556c862dda0678345ee29ed481209" ;;
  # 19 Nov 2026 security release (CVE-2026-129474/129182/129538/129496/129501): the
  # same one-file stub is still in both tarballs (`tar tJf`, 30 Nov 2026). Digests
  # are php.net's own (releases/index.php?json) and equal to our download.
  8.4.28) PHP_SRC_SHA256="0c8ec360e5dd8154f270b2fd50cd44ecc824e6ee39c85f911312b80d4daecd72" ;;
  8.5.13) PHP_SRC_SHA256="607602acaf0c3061818e9916ec44a058e8b3d43959a83862b9cd3ec7bf5b785f" ;;
  # 8.6.0 (19 Nov 2026): the stub is in the first 8.6 tarball too.
  8.6.0)  PHP_SRC_SHA256="5f84beaa3d763aee1e4feed99bf54ec692c383b322e25626807b589238c3a087" ;;
  # 17 Dec 2026 security release (the advisories of 8.2.37): the stub is still in all
  # three tarballs (`tar tJf`, 20 Dec 2026). Digests are php.net's own
  # (releases/index.php?json) and equal to our download.
  8.4.29) PHP_SRC_SHA256="f9b561a9990affaf48d0bec376a6b8c15c3324db0eac178b2a90a31bd285db47" ;;
  8.5.14) PHP_SRC_SHA256="1aa2b57cb65747377cb76c54c21780b6fb5b1906af431f8e2812e5ab3435e17e" ;;
  8.6.1)  PHP_SRC_SHA256="0f10e14e6ba8727db99623ec63f71db63f7057bb64553b6da5b6332673cb95dd" ;;
esac
case "$PHP_VERSION" in
  8.0.*|8.1.*|8.2.*|8.3.*) ;;
  *)
    say "php-src: check for a stray ext/imap (PHP $PHP_VERSION)"
    curl -fSL -o php-src.tar.xz "https://www.php.net/distributions/php-${PHP_VERSION}.tar.xz"
    IMAP_ENTRIES="$(tar tJf php-src.tar.xz)"
    IMAP_ENTRIES="$(printf '%s\n' "$IMAP_ENTRIES" | grep -E -- "^php-${PHP_VERSION}/ext/imap/" || true)"
    if [ -z "$IMAP_ENTRIES" ]; then
      echo "  no ext/imap in the tarball — spc's own download is used"
      rm -f php-src.tar.xz
    elif grep -q -- '/ext/imap/config.m4$' <<< "$IMAP_ENTRIES"; then
      echo "::error::php-${PHP_VERSION} ships a real ext/imap — imap is bundled again, revisit this block"; exit 1
    else
      [ -n "$PHP_SRC_SHA256" ] || {
        echo "::error::php-${PHP_VERSION} has a stray ext/imap stub; add its php.net sha256 (tar.xz) to PHP_SRC_SHA256 above"; exit 1; }
      echo "$PHP_SRC_SHA256  php-src.tar.xz" | shasum -a 256 -c - \
        || { echo "::error::php-src checksum mismatch — refusing to repack an unpinned source"; exit 1; }
      printf '  removing stub:\n%s\n' "$IMAP_ENTRIES" | sed 's/^/    /'
      rm -rf patched && mkdir patched && tar -C patched -xf php-src.tar.xz
      rm -rf "patched/php-${PHP_VERSION}/ext/imap"
      case "$PHP_VERSION" in
        8.6.*)
          cat "$REPO_ROOT/scripts/php86-removed-macros.h" >> "patched/php-${PHP_VERSION}/main/php.h"
          echo "  appended scripts/php86-removed-macros.h to main/php.h" ;;
      esac
      tar -C patched -czf php-src-patched.tar.gz "php-${PHP_VERSION}"
      rm -rf patched php-src.tar.xz
      CUSTOM_URL_ARGS+=(--custom-url="php-src:file://$(pwd)/php-src-patched.tar.gz")
      echo "  repacked source: $(shasum -a 256 php-src-patched.tar.gz | cut -d' ' -f1)"
    fi
    ;;
esac

# ─── PHP 8.1: the BACKPORTED source, for the same reason 7.4 has one ─────────
#
# 8.1 is EOL upstream and php.net will not publish an 8.1.35. The 21 Oct 2026
# critical release (CVE-2026-109618, CVE-2026-109619 — unauthenticated RCE
# through FPM) reached 8.1 only as a "minimal source backport", which lives on
# shivammathur's PHP-8.1-security-backports branch — the same project build-php74.sh
# builds from. It still calls itself 8.1.34, so the artifact keeps that name and a
# NEW release tag carries the fixed bytes; rexenv reaches them by moving its pin.
#
# A git archive, so there is no pre-generated `configure`: spc runs buildconf on a
# custom php-src, exactly as it does for 7.4. The branch is REBASED, not appended,
# so this commit can stop being reachable — the tarball is mirrored into the
# release below the same way 7.4's is, and pinned by hash.
#
# Two assertions, because the hash only says the bytes are the ones we chose, not
# that they are the ones we NEED: the version string (so the artifact name tells
# the truth) and the fix itself, `zend_mm_safe_error_ex`, which is what the
# backport commit adds to Zend/zend_alloc.c.
case "$PHP_VERSION" in
  8.1.34)
    # 585c0ef8e836 (branch head, 24 Nov 2026) adds the 19 Nov 2026 security release:
    # the twelve advisories of 8.2.36, each a commit on this branch. ae65ef4b9ede is
    # what php-8x-10 / php-8x-linux-1 were built from and stays mirrored there. A
    # third assertion for it: the PATH_INFO guard of GHSA-5j3f-64r7-f564.
    #
    # 437c350d6e0b (branch head, 18 Dec 2026) adds the 17 Dec 2026 security release:
    # the advisories of 8.2.37, each a titled commit (read 20 Dec 2026), plus the
    # publisher's mysqlnd/FastCGI/Firebird/openssl hardening of 17-18 Dec. The branch
    # was REBASED, so 585c0ef8e836 survives only as php-8x-12 / php-8x-linux-3's
    # mirrored tarball. A fourth assertion: GHSA-8w5p-3fr7-83xp's shell-escaping fix.
    BACKPORT_COMMIT="437c350d6e0bb93eb7aadf69af6c5bd9573ccd95"
    BACKPORT_SHA256="858f199a76a17515d76f9ebcc8e9326d1cc602974f3cd5a5b3a5269d931f762e"
    say "php-src: 8.1 security backports (${BACKPORT_COMMIT:0:12})"
    curl -fSL -o php-src-backports.tar.gz \
      "https://github.com/shivammathur/php-src-backports/archive/${BACKPORT_COMMIT}.tar.gz"
    echo "$BACKPORT_SHA256  php-src-backports.tar.gz" | shasum -a 256 -c - \
      || { echo "::error::php-src checksum mismatch — refusing to build an unpinned source"; exit 1; }
    BP_DIR="php-src-backports-${BACKPORT_COMMIT}"
    tar xzf php-src-backports.tar.gz "$BP_DIR/main/php_version.h" "$BP_DIR/Zend/zend_alloc.c" "$BP_DIR/sapi/cgi/cgi_main.c" "$BP_DIR/ext/standard/exec.c"
    grep -q "#define PHP_VERSION \"${PHP_VERSION}\"" "$BP_DIR/main/php_version.h" \
      || { echo "::error::backported source is not PHP ${PHP_VERSION}"; exit 1; }
    grep -q 'zend_mm_safe_error_ex' "$BP_DIR/Zend/zend_alloc.c" \
      || { echo "::error::backported source lacks the CVE-2026-109618/109619 fix"; exit 1; }
    grep -q 'env_path_info && pilen > slen' "$BP_DIR/sapi/cgi/cgi_main.c" \
      || { echo "::error::backported source lacks the 19 Nov 2026 fixes (GHSA-5j3f-64r7-f564)"; exit 1; }
    grep -q 'php_escape_shell_mb_has_syntax' "$BP_DIR/ext/standard/exec.c" \
      || { echo "::error::backported source lacks the 17 Dec 2026 fixes (GHSA-8w5p-3fr7-83xp)"; exit 1; }
    rm -rf "$BP_DIR"
    CUSTOM_URL_ARGS+=(--custom-url="php-src:file://$(pwd)/php-src-backports.tar.gz")
    mkdir -p "$OUT"
    cp php-src-backports.tar.gz "$OUT/php-src-backports-${BACKPORT_COMMIT:0:12}.tar.gz"
    ;;
esac

say "download sources"
./spc download \
  --with-php="${PHP_VERSION}" \
  ${CUSTOM_URL_ARGS[@]+"${CUSTOM_URL_ARGS[@]}"} \
  --for-extensions="$EXTS" \
  --for-libs="$LIBS" \
  $( [ "$PREBUILT" = "true" ] && echo --prefer-pre-built ) \
  --retry=5 \
  --debug

# ─── PHP 8.0: extract php-src ourselves, so spc's libxml2 patch is not forced ─
#
# spc patches every php-src < 8.1 on extraction with spc_fix_libxml2_12_php80.patch
# (SourcePatcher::patchPhpLibxml212). The security-backports source ALREADY
# carries that fix — its libxml.c/soap/dom hunks are there verbatim — except one
# whitespace hunk whose context a later backport rewrote. So spc's "already
# applied?" probe (`patch -R --dry-run`) fails, the forward apply fails, and the
# build dies: `Cannot extract source php-src: Patch file
# [spc_fix_libxml2_12_php80.patch] failed to apply` (run 40004664364, both Linux
# arches, and locally on macOS x86_64).
#
# spc skips extraction — and with it every php-src hook — when source/php-src
# exists with a .spc-hash equal to the lock's hash (SourceManager, 2.8.5). So we
# extract it, write that hash, and do by hand the two hooks that still apply off
# Windows: spc_fix_alpine_build_php80.patch, and patchImapLicense (an Apache
# LICENSE for 8.0's bundled ext/imap). Both files are spc's own at the pinned
# tag, pinned again by hash here. The lock's hash is asserted to be the sha1 of
# the tarball we built, so this can only ever skip OUR source.
if [ "${PATCH_INTL_CXX17:-}" = "1" ]; then
  say "php-src: pre-extract (spc's libxml2 2.12 patch is already in the backport)"
  LOCK_HASH="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["php-src"]["hash"])' downloads/.lock.json)"
  [ "$LOCK_HASH" = "$(shasum -a 1 downloads/php-src-patched.tar.gz | cut -d' ' -f1)" ] \
    || { echo "::error::spc's php-src lock is not our patched tarball — refusing to pre-extract"; exit 1; }
  SPC_RAW="https://raw.githubusercontent.com/crazywhalecc/static-php-cli/${SPC_VERSION}/src/globals"
  curl -fsSL -o alpine80.patch "$SPC_RAW/patch/spc_fix_alpine_build_php80.patch"
  echo "d49fb1ae8558e5fc6d03e21c220240ff79277071b2f9ae385b2e629a488073e4  alpine80.patch" | shasum -a 256 -c - \
    || { echo "::error::spc_fix_alpine_build_php80.patch checksum mismatch"; exit 1; }
  curl -fsSL -o Apache_LICENSE "$SPC_RAW/extra/Apache_LICENSE"
  echo "c71d239df91726fc519c6eb72d318ec65820627232b2f796219e87dcf35d0ab4  Apache_LICENSE" | shasum -a 256 -c - \
    || { echo "::error::Apache_LICENSE checksum mismatch"; exit 1; }
  rm -rf source/php-src && mkdir -p source/php-src
  tar -C source/php-src --strip-components=1 -xzf downloads/php-src-patched.tar.gz
  ( cd source/php-src && patch -p1 --forward < ../../alpine80.patch )
  [ -f source/php-src/ext/imap/LICENSE ] || cp Apache_LICENSE source/php-src/ext/imap/LICENSE
  printf '%s' "$LOCK_HASH" > source/php-src/.spc-hash
  rm -f alpine80.patch Apache_LICENSE
fi

say "doctor"
# Retried, because one fix needs a host that is not always there: on Linux spc
# downloads musl-1.2.5 from musl.libc.org, which timed out from ubuntu-24.04-arm
# runners for hours on 20 Dec 2026 (curl 28 after 136 s, then 503) while other
# runners reached it. doctor stops at the first fix that fails, so the pkg-config
# fix after it never ran and the build died later on "Cannot find pkg-config".
# After the last try this goes on exactly as before (`|| true`): the retry only
# adds tries, it changes nothing for a doctor that succeeds or fails for good.
for DOCTOR_TRY in 1 2 3 4 5 6; do
  DOCTOR_OUT="$(./spc doctor --auto-fix 2>&1 || true)"
  printf '%s\n' "$DOCTOR_OUT"
  grep -qF -- 'Failed to apply fix!' <<< "$DOCTOR_OUT" || break
  [ "$DOCTOR_TRY" = 6 ] && { echo "::warning::spc doctor could not apply a fix after 6 tries — going on; the build will name what is missing"; break; }
  echo "::warning::spc doctor could not apply a fix (try $DOCTOR_TRY of 6) — retrying in 60 s"
  sleep 60
done

# spc runs ./configure itself and swallows its output — a failed configure comes
# back as "Command exited with non-zero code: 1" with the reason in a config.log
# the runner then throws away. Keep the WHOLE file: twice on the 7.4 build a
# last-120-lines view showed configure's later probes and not the failure.
dump_config_log() {
  mkdir -p "$OUT/debug"
  cp -f source/php-src/config.log "$OUT/debug/" 2>/dev/null || true
  cp -rf log "$OUT/debug/spc-log" 2>/dev/null || true
  n="$(grep -n '^configure: error' source/php-src/config.log 2>/dev/null | tail -1 | cut -d: -f1)"
  if [ -n "${n:-}" ]; then
    echo "::group::config.log around the failure (line $n)"
    sed -n "$(( n > 80 ? n - 80 : 1 )),$((n + 5))p" source/php-src/config.log
    echo "::endgroup::"
  fi
  grep -nE "^configure: error" source/php-src/config.log 2>/dev/null || true
}
trap 'rc=$?; [ $rc -ne 0 ] && dump_config_log; exit $rc' EXIT

# libcurl FIRST, on its own, WITHOUT c-ares. spc's curl builder turns c-ares on
# (`optionalLib('libcares', '-DENABLE_ARES=ON')`) whenever libcares is in the build,
# and swoole lib-depends on libcares — so every 8.x this script made linked curl to
# c-ares, which reads /etc/resolv.conf and /etc/hosts and NEVER macOS's
# /etc/resolver/<tld>: raw `curl_init("https://site.rex/")` in a site died with
# "Could not resolve host" (rexenv TODO "curl's THREADED resolver", measured on all
# of 8.1–8.5 again 7 Oct 2026; 7.4, no swoole, never had it). Built here with only
# the optional libs the full build gave it (HTTP2/BROTLI/ZSTD, measured off 8.3.32's
# curl_version()), curl takes its threaded resolver — the system's getaddrinfo, which
# honours /etc/resolver. The full build below finds libcurl installed and skips it
# (LibraryBase::tryBuild → LIB_STATUS_ALREADY); swoole keeps c-ares for its own DNS.
# Gate 9 holds both halves.
say "libcurl (threaded resolver, no c-ares)"
time ./spc build:libs "curl,openssl,zlib,brotli,nghttp2,zstd" --debug

say "build (cli + fpm)"
time ./spc build "$EXTS" --with-libs="$LIBS" --build-cli --build-fpm --debug

# ─── Gates. Every one of these has a specific way of being wrong. ────────────
say "gates"
BIN="$WORK/buildroot/bin"

# 1. It is the version we think it is, and it runs.
"$BIN/php" -v
"$BIN/php" -v | grep -q "PHP ${PHP_VERSION}" || { echo "::error::wrong PHP version"; exit 1; }
"$BIN/php-fpm" -v | grep -q "PHP ${PHP_VERSION}" || { echo "::error::wrong php-fpm version"; exit 1; }

# 2. Every required extension is actually IN it.
# `php -m` prints opcache as "Zend OPcache" — a space and a different word from
# the name it is asked for by, which failed this gate on a build that HAD it.
# Normalised here so the required list, the parity list and the build all spell
# modules one way.
# …and `php -m` prints "[php modules]" / "[zend modules]" section headers, which
# are not modules. One normalised list, used by this gate and the parity one.
MODS="$("$BIN/php" -m | tr 'A-Z' 'a-z' | sed 's/zend opcache/opcache/' \
        | grep -v '^\[' | grep . | sort -u)"
for e in $REQUIRED_EXTS; do
  echo "$MODS" | grep -qx "$e" || { echo "::error::missing required extension: $e"; exit 1; }
done
echo "modules ($(echo "$MODS" | grep -c .)): $(echo "$MODS" | tr '\n' ' ')"

# 2b. The pinned PECL extensions are the versions pinned. A --custom-url that spc
#     stops honouring (a renamed source, a changed flag) would put "latest" back
#     without a word, and "latest" is how a beta got in. Only extensions actually
#     in this build are asked.
for pair in redis:6.3.0 apcu:5.1.28 imagick:3.8.1 opentelemetry:1.4.2; do
  e="${pair%%:*}"; want="${pair#*:}"
  echo "$MODS" | grep -qx "$e" || continue
  got="$("$BIN/php" -n -r "echo phpversion('$e');")"
  [ "$got" = "$want" ] || { echo "::error::$e is $got, pinned $want — a PECL pin was not applied"; exit 1; }
  echo "pinned: $e $got"
done

# 3. PARITY with the upstream build this replaces. A capability a user had
#    yesterday and lost today is the whole risk of self-hosting, and it is
#    invisible in a green build unless something compares the two lists. The
#    reference list is committed beside this script, generated from a shipped
#    bulk binary; anything in it that is missing here fails the build.
REF="$PARITY_REF"
# A missing reference is a BUILD FAILURE, not a warning. The first version
# warned and carried on, which is how it passed twice in CI having compared
# nothing (run 34335791126).
[ -f "$REF" ] || { echo "::error::no parity reference at $REF — this gate cannot run, and it is not optional"; exit 1; }
if true; then
  lost=""
  while read -r m; do
    # The reference file carries its own provenance in comments — skip those and
    # blanks, or the gate compares the build against English prose (it did).
    case "$m" in ''|'#'*) continue ;; esac
    case ",$SKIP_EXTS," in *",$m,"*) continue ;; esac
    echo "$MODS" | grep -qx "$m" || lost="$lost $m"
  done < "$REF"
  if [ -n "$lost" ]; then
    echo "::error::this build DROPS extensions the upstream bulk build carries:$lost"
    echo "::error::parity is the contract — add them back, or record the reason in the release notes"
    echo "::error::and remove them from $REF in the same commit."
    exit 1
  fi
  [ -z "$SKIP_EXTS" ] || echo "::warning::parity EXCLUDES the skipped set ($SKIP_EXTS) — triage only"
  echo "parity: every module in $(basename "$REF") is present ($(grep -cvE '^\s*(#|$)' "$REF") compared)"
fi

# 3b. FUNCTION parity against upstream's own artifact — the gate that would have
#     caught mbregex, and the reason gate 3 alone is not enough.
#
#     `php -m` reports NAMES. Two builds can both say `mbstring` and differ by a
#     dozen functions, because spc builds the regex half as a separate extension
#     that PHP folds into mbstring's name. That is what shipped in php-8x-1 and
#     -2: every Laravel `artisan` command died on
#     `Call to undefined function Illuminate\Support\mb_split()`, on a build whose
#     module list was identical to upstream's. The same shape as `pdo_pgsql`
#     being advertised by a PDO that had no such driver.
#
#     So this compares CAPABILITIES: download the bulk build for the same version
#     and diff `get_defined_functions()['internal']`. Anything upstream has and
#     we do not fails the build; the other direction is printed, since we add
#     extensions on purpose.
#
#     A 404 is a WARNING, not a pass in disguise: it means upstream does not
#     publish this version (7.4 never was), which is a fact about them rather
#     than about us — and the log says which of the two happened.
say "function parity against upstream's build of the same version"
UPSTREAM_URL="https://dl.static-php.dev/static-php-cli/bulk/php-${PHP_VERSION}-cli-${OS_NAME}-${ARCH}.tar.gz"
FUNCS_MINE="$(mktemp)"
"$BIN/php" -r '$f = get_defined_functions()["internal"]; sort($f); echo implode("\n", $f);' > "$FUNCS_MINE"
# A 404 and a flaky network are NOT the same answer, and treating them the same
# is how a gate stops running without anyone noticing: `dl.static-php.dev` served
# HTTP/2 stream errors for a stretch on 10 Sep 2026, and a bare `curl ||` would
# have read that as "upstream does not publish this version" and skipped BOTH
# parity gates on a build that then published. So the status is asked for
# explicitly: 404 is the only failure that means "not published".
UP_STATUS="$(curl -sSL --retry 5 --retry-all-errors -w '%{http_code}' \
  -o /tmp/upstream-php.tar.gz "$UPSTREAM_URL" || echo 000)"
if [ "$UP_STATUS" = "404" ]; then
  echo "::warning::upstream publishes no $UPSTREAM_URL (404) — function and flag parity NOT checked"
elif [ "$UP_STATUS" != "200" ]; then
  echo "::error::could not fetch upstream's build for parity ($UP_STATUS after 5 tries): $UPSTREAM_URL"
  echo "::error::this is a network failure, not a missing version — the gates must not be skipped"
  exit 1
fi
if [ "$UP_STATUS" = "200" ]; then
  mkdir -p /tmp/upstream-php && tar -C /tmp/upstream-php -xzf /tmp/upstream-php.tar.gz
  FUNCS_THEIRS="$(mktemp)"
  /tmp/upstream-php/php -r '$f = get_defined_functions()["internal"]; sort($f); echo implode("\n", $f);' \
    > "$FUNCS_THEIRS"
  MISSING="$(comm -23 "$FUNCS_THEIRS" "$FUNCS_MINE" | tr '\n' ' ')"
  EXTRA="$(comm -13 "$FUNCS_THEIRS" "$FUNCS_MINE" | tr '\n' ' ')"
  echo "  ours: $(grep -c . "$FUNCS_MINE") internal functions · upstream: $(grep -c . "$FUNCS_THEIRS")"
  [ -n "$EXTRA" ] && echo "  we add: $EXTRA"
  if [ -n "$MISSING" ]; then
    echo "::error::this build is MISSING functions upstream's has:$MISSING"
    echo "::error::a module list cannot see this — same names, fewer capabilities."
    exit 1
  fi
  echo "  no function upstream has is missing here"

  # …and the same question asked of the BUILD rather than the result: what did
  # upstream turn on that we did not? A binary carries its own
  # `Configure Command`, so this is their extension set from the bytes rather
  # than from a list anybody typed — which is the whole mistake this repo made.
  # Our set was derived from `php -m` on their artifact, a list of NAMES, so
  # everything whose name PHP does not print (mbregex, the PDO drivers) fell out
  # silently.
  #
  # Divergences we CHOSE are listed here with their reason, and only those.
  # Anything else upstream enables and we do not fails the build:
  #
  #   micro           a third SAPI (single-file executables). rexenv runs cli and
  #                   fpm; nothing in a site can reach it.
  #   readline        GNU readline is GPL. We link libedit instead — the same
  #                   functions under a permissive licence, and the same choice
  #                   build-php74.sh asserts.
  #   swoole-*        swoole 5 and 6 spell their hooks differently; the extension
  #                   itself is compared by the function gate above.
  # Split on FLAG boundaries, not on spaces: spc emits `--enable-zstd` and
  # `--disable-iouring` with no space between them (its own line 61/62), and a
  # space-splitter reads that as one unknown token — which reported `--enable-zstd`
  # as missing from a build that has it. The character class matters too: a
  # trailing `[a-z0-9_-]+` swallows the second `--` and glues them back together,
  # so each word is matched as `-word` and a doubled dash ENDS the match.
  flags() {
    "$1" -i 2>/dev/null | grep -i "^Configure Command" \
      | grep -oE -- '--(with|enable)(-[a-z0-9_]+)+' | sort -u
  }
  # EXACT flags, never a prefix. `--enable-swoole` as a prefix excluded every
  # swoole sub-flag at once — an allowlist that matches more than it names is not
  # an allowlist, and this one hid a real question for four releases.
  #
  # `--enable-swoole-pgsql` / `--enable-swoole-sqlite` are here with the sharpest
  # reason in this file, and it is spc's own sentence:
  #
  #   swoole-hook-pgsql provides pdo_pgsql, if you enable pgsql hook for swoole,
  #   you must remove pdo_pgsql extension.
  #
  # They are MUTUALLY EXCLUSIVE with the driver this repo exists to ship. And
  # that is the whole original mystery, explained: upstream builds the swoole
  # HOOK, which registers a `pgsql` PDO driver that only works inside a swoole
  # coroutine. So their `PDO::getAvailableDrivers()` lists `pgsql`,
  # `extension_loaded('pdo_pgsql')` is false, and a real connection from ordinary
  # PHP — Laravel, a plain script — accepts the socket and then hangs. It was
  # never a broken driver; it was a driver for a runtime nobody here is using.
  #
  # So this divergence is not a gap: it is the trade rexenv is built to make.
  # We take the real extension and lose the coroutine hooks (two constants,
  # `SWOOLE_HOOK_PDO_PGSQL` / `SWOOLE_HOOK_PDO_SQLITE`); upstream takes the hooks
  # and loses PostgreSQL for everyone not writing Swoole coroutine code.
  #
  # `--enable-openssl` is swoole's own SSL switch, and its name differs between
  # builder versions while the CAPABILITY does not: `SWOOLE_SSL` is defined in
  # both artifacts, and a full `get_defined_constants()` diff shows no other
  # difference. Measured, both directions, before it was allowed in here.
  #
  # `--enable-shared` is libtool's "build shared libraries", and only upstream's
  # Linux 8.0.30 (Nov 2024, an older spc) carries it. Their binary is `statically
  # linked, no section header` with no dynamic symbol table at all — measured
  # 24 Oct 2026 — so the flag produced nothing a site can reach; ours passes the
  # module and function gates against it unchanged (run 40006436021).
  DELIBERATE='^--enable-micro$|^--with-readline$|^--enable-swoole-ssh$|^--with-libedit$|^--enable-swoole-pgsql$|^--enable-swoole-sqlite$|^--enable-openssl$|^--enable-shared$'
  THEIRS_FLAGS="$(mktemp)"; OURS_FLAGS="$(mktemp)"
  flags /tmp/upstream-php/php > "$THEIRS_FLAGS"
  flags "$BIN/php" > "$OURS_FLAGS"
  # Two grep traps in one line, both of which killed this gate on a run that had
  # otherwise PASSED — the mirror image of a gate that cannot fail:
  #
  #   `-- $PAT`   the pattern starts with `--enable-micro`, and BSD grep reads
  #               that as an option ("unrecognized option").
  #   `|| true`   `grep -v` that filters EVERYTHING out exits 1, and under
  #               `set -o pipefail` that is a failed command substitution, which
  #               `set -e` turns into a silent exit — so the gate died precisely
  #               when it had nothing to report. "Found nothing" is this filter's
  #               SUCCESS case; grep does not agree, so it is said here.
  UNEXPECTED="$(comm -23 "$THEIRS_FLAGS" "$OURS_FLAGS" | { grep -vE -- "$DELIBERATE" || true; } | tr '\n' ' ')"
  echo "  we add: $(comm -13 "$THEIRS_FLAGS" "$OURS_FLAGS" | tr '\n' ' ')"
  if [ -n "$UNEXPECTED" ]; then
    echo "::error::upstream builds these and this build does not:$UNEXPECTED"
    echo "::error::the target is THEIR set plus pdo_pgsql — a divergence has to be a"
    echo "::error::decision with a reason, listed in DELIBERATE above, not a gap."
    exit 1
  fi
  echo "  every flag upstream sets is set here, except the ones we chose not to"

  rm -rf /tmp/upstream-php /tmp/upstream-php.tar.gz
fi

if [ "$OS_NAME" = macos ]; then
# 4. The dylib closure is what rexenv's relink_to_system_libs accepts. Anything
#    outside /usr/lib + /System makes rexenv hard-error at resolve() on the
#    user's machine, long after this build.
for f in "$BIN/php" "$BIN/php-fpm"; do
  if otool -L "$f" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/)' | grep .; then
    echo "::error::$f links a non-system dylib"; exit 1
  fi
done
otool -L "$BIN/php" | grep -q libreadline && { echo "::error::links GPL readline"; exit 1; } || true

# 5. Mach-O arch matches the job, and the deployment target survived.
for f in "$BIN/php" "$BIN/php-fpm"; do
  file "$f" | grep -q "$MAC_ARCH" || { echo "::error::$f is not $MAC_ARCH: $(file "$f")"; exit 1; }
  MINOS="$(otool -l "$f" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}')"
  [ "$MINOS" = "$MACOSX_DEPLOYMENT_TARGET" ] \
    || { echo "::error::$f minos=$MINOS want $MACOSX_DEPLOYMENT_TARGET"; exit 1; }
done
else
# 4+5 (Linux). FULLY static, as build-php74.sh asserts: rexenv's Linux port does no
#    relinking (docs/PLAN-linux-port.md §4), so a binary needing ANY shared library —
#    glibc included — fails the first time it is spawned on a distro without that
#    soname. ELF arch spellings: file(1) says "x86-64" and "ARM aarch64".
for f in "$BIN/php" "$BIN/php-fpm"; do
  LDD="$(ldd "$f" 2>&1 || true)"
  if grep -qvE 'not a dynamic executable|statically linked' <<<"$LDD"; then
    echo "::error::$f is dynamically linked: $(head -3 <<<"$LDD")"; exit 1
  fi
  FILE="$(file "$f")"
  grep -q 'statically linked' <<<"$FILE" || { echo "::error::$f is not statically linked: $FILE"; exit 1; }
  case "$ARCH" in
    x86_64)  grep -q 'x86-64'  <<<"$FILE" || { echo "::error::$f is not x86_64: $FILE"; exit 1; } ;;
    aarch64) grep -q 'aarch64' <<<"$FILE" || { echo "::error::$f is not aarch64: $FILE"; exit 1; } ;;
  esac
done
fi

# 6. THE GATE THIS BUILD EXISTS FOR: a real PostgreSQL connection through PDO.
#
#    Not `php -m | grep pdo_pgsql`, and not `PDO::getAvailableDrivers()`. Both of
#    those said PostgreSQL was available in the artifact this build replaces, and
#    both were wrong — the driver list said `pgsql` with no driver behind it. The
#    only check that could have caught it is the one that opens a socket, so that
#    is the check.
#
#    The cluster is this job's own: initdb into a temp dir, trust auth, a port
#    nothing else uses, torn down after. It never touches a runner service.
say "PostgreSQL: a REAL connection through PDO"
if [ "${SKIP_PG_GATE:-}" = "1" ]; then
  echo "::error::SKIP_PG_GATE is set — this is the gate the build exists for; refusing"
  exit 1
fi
# CI installs its own server; a laptop can point at one it already has
# (PG_BIN_DIR). What is NOT negotiable is that the gate runs — the connection is
# the claim, so there is no path here that skips it, only paths that find the
# server differently.
if [ -n "${PG_BIN_DIR:-}" ]; then
  PG_BIN="$PG_BIN_DIR"
  echo "using the PostgreSQL at $PG_BIN (PG_BIN_DIR)"
elif [ "$OS_NAME" = linux ]; then
  # Ubuntu runners carry PostgreSQL's binaries (service off); install them if not.
  ls -d /usr/lib/postgresql/*/bin >/dev/null 2>&1 \
    || { sudo apt-get update -qq && sudo apt-get install -y -qq postgresql >/dev/null; }
  PG_BIN="$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)"
else
  brew install "$PG_BREW_FORMULA" >/dev/null
  PG_BIN="$(brew --prefix "$PG_BREW_FORMULA")/bin"
fi
[ -x "$PG_BIN/initdb" ] || { echo "::error::no initdb at $PG_BIN — the PostgreSQL gate cannot run"; exit 1; }
PG_DATA="$(mktemp -d)/pgdata"
"$PG_BIN/initdb" -D "$PG_DATA" -U postgres -A trust --no-instructions >/dev/null
"$PG_BIN/pg_ctl" -D "$PG_DATA" -o "-p $PG_GATE_PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories=" -w start
pg_stop() { "$PG_BIN/pg_ctl" -D "$PG_DATA" -m immediate stop >/dev/null 2>&1 || true; }
trap 'rc=$?; pg_stop; [ $rc -ne 0 ] && dump_config_log; exit $rc' EXIT

cat > /tmp/pg-probe.php <<'PHP'
<?php
// Everything Laravel's first minute does: connect, DDL, write, read back.
$dsn = sprintf('pgsql:host=127.0.0.1;port=%d;dbname=postgres', (int)$argv[1]);
$pdo = new PDO($dsn, 'postgres', '', [PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION]);
$pdo->exec('CREATE TABLE probe (id serial PRIMARY KEY, note text NOT NULL)');
$st = $pdo->prepare('INSERT INTO probe (note) VALUES (?)');
$st->execute(['built here']);
echo 'PDO_PGSQL_OK:', $pdo->query('SELECT note FROM probe')->fetchColumn(), "\n";
PHP
if ! "$BIN/php" /tmp/pg-probe.php "$PG_GATE_PORT" | grep -q "PDO_PGSQL_OK:built here"; then
  echo "::error::pdo_pgsql cannot talk to a real PostgreSQL — this build is the upstream bug again"
  exit 1
fi
echo "pdo_pgsql: connected, created, wrote and read back on PostgreSQL $("$PG_BIN/postgres" -V | awk '{print $3}')"
# ext/pgsql too: rexenv does not use it, but a build where the two disagree is a
# build worth looking at before it ships.
"$BIN/php" -r '$c = pg_connect("host=127.0.0.1 port='"$PG_GATE_PORT"' dbname=postgres user=postgres") or exit(1);' \
  || { echo "::error::ext/pgsql cannot connect"; exit 1; }
pg_stop
trap 'rc=$?; [ $rc -ne 0 ] && dump_config_log; exit $rc' EXIT

# 7. A real request through php-fpm's own binary, and the tools rexenv runs ON
#    this PHP. Both WP-CLI and Composer are phars executed through the site's
#    PHP: a list of extensions is a proxy, running the tools is the claim.
say "the tools rexenv runs on this PHP"
WP_CLI_VERSION="2.12.0"
COMPOSER_VERSION="2.10.2"
curl -fSL -o /tmp/wp-cli.phar \
  "https://github.com/wp-cli/wp-cli/releases/download/v${WP_CLI_VERSION}/wp-cli-${WP_CLI_VERSION}.phar"
curl -fSL -o /tmp/composer.phar "https://getcomposer.org/download/${COMPOSER_VERSION}/composer.phar"
"$BIN/php" /tmp/wp-cli.phar --version \
  || { echo "::error::WP-CLI cannot run on this build"; exit 1; }
"$BIN/php" /tmp/composer.phar --version \
  || { echo "::error::Composer cannot run on this build"; exit 1; }
rm -f /tmp/wp-cli.phar /tmp/composer.phar

# 8. Zend symbols: what decides whether Xdebug can ever dlopen into this binary.
#    Recorded rather than enforced — rexenv's xdebug_supported() answers per
#    minor, and a build that exports fewer simply gets no toggle.
# Read the symbols ONCE into a variable, and match against that.
#
# `nm … | grep -q` under `set -o pipefail` is a trap this build fell into: grep
# exits at the first match, nm is killed by SIGPIPE, the PIPELINE reports 141,
# and the `if` takes the else branch — so the check reports the OPPOSITE of what
# it found. It said "NO _OnUpdateBool" about a binary that exports it. Anywhere a
# `grep -q` reads a long stream here, it reads a variable instead.
# On Linux the DYNAMIC table is what dlopen resolves against (spc links
# `--export-dynamic`), and ELF symbols carry no leading underscore.
if [ "$OS_NAME" = macos ]; then
  SYMTAB="$(nm -gU "$BIN/php-fpm")"
else
  SYMTAB="$(nm -D --defined-only "$BIN/php-fpm" 2>/dev/null || true)"
fi
SYMS="$(printf '%s\n' "$SYMTAB" | wc -l | tr -d ' ')"
if grep -qE '(^| )_?OnUpdateBool$' <<<"$SYMTAB"; then
  echo "zend-symbols: $SYMS exported, _OnUpdateBool present → Xdebug can dlopen"
else
  echo "::warning::zend-symbols: $SYMS exported, NO _OnUpdateBool → no Xdebug on this build"
fi

# 9. libcurl resolves through the SYSTEM, not c-ares — and lost nothing for it.
#    c-ares never reads macOS's /etc/resolver/<tld>, so a site's own curl could not
#    reach any .rex name; the pre-built libcurl above is the fix, and this is what
#    keeps a later spc (or a reordered build) from quietly linking c-ares again.
#    The features required are the ones every published 8.1–8.5 carries (mask 0x55a9028d).
#    The features are read as curl/curl.h's BITS, not through PHP's constants: PHP 8.1
#    defines no CURL_VERSION_ZSTD / CURL_VERSION_HSTS (8.2 added them) although its
#    libcurl has both — the first publish run (37583046066) failed 8.1.34 on "lost
#    ZSTD" with a feature mask identical to 8.3.32's, 0x55a9028d.
CURL_PROBE="$WORK/curl-gate.php"
cat > "$CURL_PROBE" <<'PHP'
<?php
$v = curl_version();
$want = ["SSL" => 1 << 2, "LIBZ" => 1 << 3, "ASYNCHDNS" => 1 << 7, "HTTP2" => 1 << 16,
         "BROTLI" => 1 << 23, "ZSTD" => 1 << 26, "HSTS" => 1 << 28];
$lost = [];
foreach ($want as $name => $bit) { if (!($v["features"] & $bit)) { $lost[] = $name; } }
printf("%s|%s|0x%x", $v["ares"] ?? "", implode(",", $lost), $v["features"]);
PHP
CURL_INFO="$("$BIN/php" -n "$CURL_PROBE")"
CURL_ARES="${CURL_INFO%%|*}"; CURL_REST="${CURL_INFO#*|}"; CURL_LOST="${CURL_REST%%|*}"; CURL_MASK="${CURL_REST#*|}"
[ -z "$CURL_ARES" ] || { echo "::error::libcurl is linked to c-ares $CURL_ARES — .rex names will not resolve in raw curl"; exit 1; }
[ -z "$CURL_LOST" ] || { echo "::error::libcurl lost $CURL_LOST (feature mask $CURL_MASK)"; exit 1; }
echo "curl: threaded resolver (no c-ares) — feature mask $CURL_MASK, SSL/LIBZ/ASYNCHDNS/HTTP2/BROTLI/ZSTD/HSTS all present"

# ─── Licences ────────────────────────────────────────────────────────────────
# Static linking puts these libraries INSIDE the binary, so their licences travel
# with it, and we are the distributor. Collected from the sources spc actually
# downloaded — a hand-kept list would describe the extension set as it was the
# day somebody wrote it.
say "licences"
LIC="$OUT/licenses"
mkdir -p "$LIC"
cp "$PHP_LICENSE" "$LIC/" 2>/dev/null || true
found=0
for d in source/*/; do
  name="$(basename "$d")"
  # `doc/COPYING*` last: acl and attr (libacl, Linux) keep their texts only there.
  # `LICENSE.TXT` is freetype's spelling in the Linux pre-built source (as in build-php74.sh).
  for f in LICENSE LICENSE.txt LICENSE.TXT LICENSE.md LICENCE LICENCE.txt COPYING COPYING.txt \
           COPYRIGHT Copyright copyright LICENSE-MIT NOTICE doc/COPYING.LGPL doc/COPYING; do
    if [ -f "$d$f" ]; then cp "$d$f" "$LIC/${name}.$(basename "$f")"; found=$((found + 1)); break; fi
  done
done
echo "collected $found dependency licence files from $(ls -d source/*/ 2>/dev/null | wc -l | tr -d ' ') sources"
# SQLite ships NO licence file because it has none — the amalgamation is public domain
# (https://sqlite.org/copyright.html). The Linux lanes fetch that bare amalgamation (the
# macOS ones never did), so the note build-php74.sh writes is written here too, and the
# reader of the licences tarball sees the answer rather than a gap.
if [ -d source/sqlite ] && ! ls "$LIC/sqlite."* >/dev/null 2>&1; then
  printf '%s\n' "SQLite is in the public domain: https://sqlite.org/copyright.html" \
    "The amalgamation ships no licence file; this note stands in for one." > "$LIC/sqlite.PUBLIC-DOMAIN.txt"
fi
missing=""
for d in source/*/; do
  name="$(basename "$d")"
  ls "$LIC/${name}."* >/dev/null 2>&1 || missing="$missing $name"
done
if [ -n "$missing" ]; then
  echo "::error::no licence file found for:$missing"
  echo "::error::we distribute these bytes — find the licence, or add an explicit"
  echo "::error::exception here saying WHY that source ships without one."
  exit 1
fi

# ─── Package ─────────────────────────────────────────────────────────────────
# Same names and shapes as the artifacts these replace, so rexenv's binary
# catalog changes a URL and a digest and nothing else.
say "package"
mkdir -p "$OUT"
tar -C "$BIN" -czf "$OUT/php-${PHP_VERSION}-cli-${OS_NAME}-${ARCH}.tar.gz" php
tar -C "$BIN" -czf "$OUT/php-${PHP_VERSION}-fpm-${OS_NAME}-${ARCH}.tar.gz" php-fpm
# The licence set is per OS AND arch (musl and the Linux pre-built deps are a
# different closure). macOS keeps the name every published release already uses.
if [ "$OS_NAME" = macos ]; then LIC_TAG="$ARCH"; else LIC_TAG="linux-$ARCH"; fi
tar -C "$OUT" -czf "$OUT/licenses-php-${PHP_VERSION}-${LIC_TAG}.tar.gz" licenses && rm -rf "$LIC"
( cd "$OUT" && shasum -a 256 ./php-${PHP_VERSION}-*-${OS_NAME}-${ARCH}.tar.gz | tee "SHA256SUMS-php-${PHP_VERSION}-${LIC_TAG}" )
ls -lh "$OUT"

say "record"
echo "artifact sizes:"; ls -l "$OUT"/*.tar.gz | awk '{printf "  %-56s %s\n", $9, $5}'
echo "extension count: $(echo "$MODS" | grep -c .)"
