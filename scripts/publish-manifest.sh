#!/bin/bash
# Discover new PHP patches, sign them, and publish the update manifest.
#
#   ./scripts/publish-manifest.sh                 discover everything and publish
#   ./scripts/publish-manifest.sh --dry-run       discover and sign, publish nothing
#   ./scripts/publish-manifest.sh 8.3.32 8.4.24   only these, no discovery
#   ./scripts/publish-manifest.sh --document linux          the LINUX document (manifest-linux.json)
#   ./scripts/publish-manifest.sh --document windows        the WINDOWS document (manifest-windows.json)
#   ./scripts/publish-manifest.sh --discover      print what is new, touch nothing
#
# `--discover` is the read-only half, for the daily cron: it probes upstream,
# subtracts what the published manifest already carries, and prints the leftover
# versions one per line on stdout — nothing else goes to stdout in that mode. It
# needs NO signing key, so the workflow that runs it every day never touches the
# secret. An empty stdout means there is nothing to tell a human about.
#
# This is the SECOND half of the "support the new PHP versions" job. The first is
# building it: rexenv serves its OWN 8.1-8.5 builds (static-php.dev's have no
# working `pdo_pgsql`), so a new patch is built here first — see "Never step 2
# without step 1" below — and this script publishes the DIGEST of that build.
# (This paragraph said "there is nothing to build" until 11 Sep 2026, a claim
# that stopped being true when rexenv started building 8.x.)
#
# ── What rexenv does with it ───────────────────────────────────────────────────
#
# rexenv compiles a pin for every version it ships and, separately, an ed25519
# PUBLIC key. It fetches this manifest, verifies the signature against that key,
# and will then resolve a patch it was never built with — subject to four limits
# it enforces itself and this script must respect:
#
#   1. `name` may only be `php` or `php-fpm`. Nothing else. rexenv's resolver is
#      name-generic and `caddy` runs as a ROOT LaunchDaemon on a user's machine.
#   2. URLs must be https and from a host rexenv allows
#      (`dl.static-php.dev/`, `github.com/rexenv/`).
#   3. `version` must be a patch of a minor rexenv ALREADY ships. A new MINOR
#      cannot arrive this way — per-minor facts (EOL date, Xdebug availability,
#      the pool port) are compiled into the app.
#   4. Digests are lowercase 64-hex.
#
# It also refuses a `serial` that is not higher than the highest it has accepted,
# so a replayed old manifest cannot hold anyone on a stale patch. This script reads
# the published serial and increments; never hand-edit it downwards.
#
# ── The key ────────────────────────────────────────────────────────────────────
#
# Two ways in, and the script does not care which:
#
#   • `~/.rexenv/manifest-key.pem` (0600) — a maintainer publishing from a laptop.
#   • `$REXENV_MANIFEST_KEY` holding the PEM — what the GitHub Actions workflow
#     passes from the `REXENV_MANIFEST_KEY` secret.
#
# Be clear-eyed about the second one: this key can make every rexenv install
# download and run arbitrary bytes as the user, so on CI it is only as safe as
# push access to this repo. The workflow is `workflow_dispatch`-only and gated on
# a protected Environment, so reading the secret needs a human approval that is
# logged — which is the property that makes it acceptable, not the secret store.
#
# Mint or rotate it with rexenv's own `scripts/gen-release-key.sh`. Rotation means
# pinning the new public half in the app and shipping a release — which is exactly
# what makes a stolen key survivable.
#
# See docs/MANIFEST.md for the full walkthrough, including what to do when
# static-php.dev has not built a version yet.
set -euo pipefail
cd "$(dirname "$0")/.."

KEY="${REXENV_MANIFEST_KEY_FILE:-$HOME/.rexenv/manifest-key.pem}"
# The public half rexenv compiles in (RELEASE_PUBKEY in core/updates.rs). Public
# by definition — pinned here as a tripwire, not a secret. Signing with any other
# key publishes a manifest every install refuses in SILENCE, which is exactly what
# a forged one looks like from the outside, so nothing anywhere would report it.
# docs/MANIFEST.md §4 promised this check before it existed; now it exists.
EXPECTED_PUBKEY="faa52f961af3e0542d836ab539823f598ef88b976055809f73247f88af13cb12"
REPO="${REXENV_MANIFEST_REPO:-rexenv/runtimes}"
MIN_APP="${REXENV_MANIFEST_MIN_APP:-0.3.0}"
BASE="https://dl.static-php.dev/static-php-cli/bulk"
# Where OUR builds live. From 10 Sep 2026 the PHP entries in this document point
# HERE, not at `$BASE` — see "Whose bytes this document points at" below.
OURS_BASE="https://github.com/rexenv/runtimes/releases/download"

# ── Whose bytes this document points at ──────────────────────────────────────
#
# It used to be upstream's, for every version. That is now WRONG for 8.x and the
# reason is the whole point of this repo: **static-php.dev's builds have no
# working `pdo_pgsql`**. A user with a PostgreSQL-backed Laravel site who took an
# update from this manifest would land on a PHP that cannot reach its database —
# it advertises the driver, accepts the socket and then hangs (rexenv ledger
# #545/#550). An update must never take a capability away.
#
# So the flow, when static-php.dev publishes a new patch, is:
#
#   1. BUILD it here with `pdo_pgsql` — Actions → "Build PHP 8.x (with
#      pdo_pgsql)", `versions: <the new patch>`, publish on. The build's own
#      gates prove it against upstream's artifact of the SAME version (flags,
#      functions, a real PostgreSQL connection).
#   2. THEN run this script. It takes our release for any version we publish and
#      refuses to fall back to upstream for it.
#
# Never step 2 without step 1. A version this repo has not built is not offered
# at all — no entry — rather than offered from upstream, because "the update is
# available a day earlier" is not worth "your site stopped reaching its
# database". `--discover` will keep naming the patch until it is built.
#
# Serving our bytes makes rexenv the DISTRIBUTOR of them, so each version carries
# a third artifact: `php-licenses`. rexenv refuses to resolve a self-distributed
# PHP whose licence texts it cannot name (`binaries::licenses_spec`), so an entry
# without it is an update that installs its interpreter and then fails.
RELEASE_TAG_FOR() {
  # The immutable release each version was published in. Mirrors
  # `php_self_hosted_tag` in rexenv's core/binaries.rs — duplicated for the same
  # reason PINS is, and wrong in the same harmless direction: a version with no
  # row here is simply not offered.
  #
  # php-8x-1 and -2 still exist and still resolve, and are WRONG to offer: they
  # lack `mbregex` (no `mb_split`, which Laravel's Str::studly calls), `libavif`,
  # `qdbm`/`lz4`/`zstd`, and 8.1's swoole. This table pointed at them until
  # 11 Sep 2026, two days after rexenv itself had moved to -3..-7 — so publishing
  # would have handed every install the builds the pin bump existed to replace.
  case "$1" in
    # php-8x-8 (7 Oct 2026): the same five patches rebuilt with a libcurl that has
    # no c-ares (gate 9), so a site's own curl resolves .rex names. -3…-7 linked
    # c-ares and are as wrong to offer now as -1/-2 were — and rexenv's
    # `php_self_hosted_tag` moved to -8 in the same change.
    8.2.32) echo "php-8x-8" ;;
    8.3.32) echo "php-8x-8" ;;
    8.4.23) echo "php-8x-8" ;;
    8.5.8)  echo "php-8x-8" ;;
    # php-8x-9 (23 Oct 2026): the 21 Oct security release — CVE-2026-109618 and
    # CVE-2026-109619, unauthenticated RCE through FPM. static-php.dev publishes
    # none of these four, so the build's flags/functions gates had no upstream to
    # compare against (a 404 WARNING); 8.3.36 was diffed by hand against our own
    # php-8x-8 8.3.32 instead — functions, classes, modules and configure flags
    # identical but for build paths — and 8.2.35, 8.4.27 and 8.5.12 the same way,
    # every artifact of both arches.
    8.2.35) echo "php-8x-9" ;;
    8.3.36) echo "php-8x-9" ;;
    8.4.27) echo "php-8x-9" ;;
    8.5.12) echo "php-8x-9" ;;
    # php-8x-10 (23 Oct 2026): 8.1 has no php.net patch for that release — EOL.
    # Built from shivammathur's PHP-8.1-security-backports, which still calls
    # itself 8.1.34, so the VERSION is unchanged and only the bytes move. The
    # manifest cannot move a version the app pins (a pin beats the catalog), so
    # this row only matters together with rexenv's own pin bump to -10.
    8.1.34) echo "php-8x-12" ;;   # was -10 until rexenv 0.9.9 pinned the 24 Nov backport rebuild
    # php-8x-11 (24 Oct 2026): 8.0.30, ours for the first time, from
    # shivammathur/php-src-backports @ 190a0202b460 for the same CVEs. Version
    # unchanged, so like 8.1.34 this row only matters with rexenv's pin bump to -11.
    8.0.30) echo "php-8x-12" ;;   # was -11, the same way
    # php-8x-12 (1 Dec 2026): php.net's 19 Nov 2026 security release — twelve
    # advisories (GHSA-q23r … GHSA-jm4m), GHSA-5j3f's PATH_INFO guard among them.
    # Each artifact was diffed against the Oct build of its minor. The same release
    # holds rebuilt 8.0.30 and 8.1.34 (the backport heads of 24 Nov); their rows
    # above moved to it with rexenv 0.9.9 (1 Dec 2026), whose pins are these
    # builds: the version is unchanged and a pin beats the catalog, so the rows
    # only keep this table equal to the app's `php_self_hosted_tag`.
    8.2.36) echo "php-8x-12" ;;
    8.3.37) echo "php-8x-12" ;;
    8.4.28) echo "php-8x-12" ;;
    8.5.13) echo "php-8x-12" ;;
    # php-8x-13 (1 Dec 2026): the first 8.6 — built WITHOUT swoole, apcu and redis
    # (none has a release that compiles on 8.6; docs/bulk-modules-8.6.txt). It is
    # the app's own pin, so no document carries it until php.net ships 8.6.1.
    8.6.0)  echo "php-8x-13" ;;
    # php-8x-14 (20 Dec 2026): php.net's 17 Dec 2026 security release — the
    # advisories of 8.2.37 (GHSA-8w5p shell escaping, GHSA-588p mysqlnd over-reads,
    # GHSA-6mvj/q3c8 apache2handler, …). static-php.dev publishes none of these, so
    # 8.3.38 and 8.6.1 were diffed against our own 8.3.37 / 8.6.0: modules, internal
    # functions, classes, constants and configure flags identical. The same release
    # holds 8.0.30 and 8.1.34 rebuilt from the backport heads of 18 Dec; their rows
    # above stay on -12 until rexenv pins -14 (version unchanged, a pin beats the
    # catalog).
    8.2.37) echo "php-8x-14" ;;
    8.3.38) echo "php-8x-14" ;;
    8.4.29) echo "php-8x-14" ;;
    8.5.14) echo "php-8x-14" ;;
    8.6.1)  echo "php-8x-14" ;;
    *)      echo "" ;;
  esac
}

# The LINUX release holding each version (mirrors `php_linux_tag` in rexenv's
# core/binaries.rs): `php-8x-linux-1` (23 Oct 2026) carries 8.1.34, 8.2.35, 8.3.36,
# 8.4.27 and 8.5.12; `php-8x-linux-2` (24 Oct 2026) 8.0.30. A version with no row is
# "BUILD IT FIRST" for the Linux document, exactly as the macOS table above.
LINUX_RELEASE_TAG_FOR() {
  case "$1" in
    8.0.30|8.1.34) echo "php-8x-linux-3" ;;   # the 24 Nov backport rebuilds, pinned by rexenv 0.9.9
    8.2.35|8.3.36|8.4.27|8.5.12) echo "php-8x-linux-1" ;;
    # php-8x-linux-3 (30 Nov 2026): the 19 Nov 2026 security release.
    8.2.36|8.3.37|8.4.28|8.5.13) echo "php-8x-linux-3" ;;
    # php-8x-linux-4 (1 Dec 2026): the first 8.6, without swoole, apcu and redis.
    8.6.0) echo "php-8x-linux-4" ;;
    # php-8x-linux-5 (20 Dec 2026): the 17 Dec 2026 security release, 8.6.1 with it.
    8.2.37|8.3.38|8.4.29|8.5.14|8.6.1) echo "php-8x-linux-5" ;;
    *) echo "" ;;
  esac
}
# php.net's Windows zips (the WINDOWS document): NTS x64, the toolset per minor as
# rexenv's `php_windows_toolset` has it, from the ARCHIVE directory, which keeps every
# release (the current directory drops a patch once it is superseded — a pin there rots).
# Not ours, so no licences row; php-cgi lives in the same zip, so ONE `php` row per arch.
PHPNET_WIN_BASE="https://downloads.php.net/~windows/releases/archives"
WINDOWS_TOOLSET_FOR() {
  case "$1" in
    7.*) echo "vc15" ;;
    8.0.*|8.1.*|8.2.*|8.3.*) echo "vs16" ;;
    8.4.*|8.5.*) echo "vs17" ;;
    # 8.6 on: Visual Studio 2026. Measured on php.net's 8.6.0 zip (30 Nov 2026).
    *) echo "vs18" ;;
  esac
}

# ── The minors rexenv ships, and the patch each one PINS ──────────────────────
#
# This list must match `PHP_VERSIONS` in rexenv's `core/binaries.rs`. It is
# duplicated because this repo cannot read that one, and a duplicated fact is a
# fact that drifts — so `--check-pins` below prints them for comparison, and the
# discovery probe starts AT the pin, which makes a stale entry harmless rather
# than silent: the worst a wrong floor does is offer a patch the app already has,
# which the app then filters out because it is not newer than its own pin.
# ── Adminer: a SECOND family in the same document ─────────────────────────────
#
# Not a `PINS` row — Adminer has no "minor track" the way PHP does. rexenv's
# `updates::Family::Adminer` accepts any version up to a MAJOR ceiling, because
# rexenv's controls for the database console (the loopback login gate, the
# frame-ancestors bound) live inside Adminer's own plugin API and a major bump is
# what may move those hooks.
#
# `ADMINER_MAX_MAJOR` must equal `updates::ADMINER_MAX_MAJOR` in the app, and
# BOTH are evidence: the app's number is the newest major whose plugin API has
# been run against rexenv's wrapper. Raising it here without raising it there
# publishes entries every installed app silently drops.
# `../rexenv/scripts/check-php-pins.sh` compares the two.
ADMINER_PIN="6.1.1"
ADMINER_MAX_MAJOR="6"
ADMINER_REPO="vrana/adminer"
ADMINER_BASE="https://github.com/$ADMINER_REPO/releases/download"

# ── phpMyAdmin: the THIRD family, the Adminer shape (15 Oct 2026) ─────────────
#
# A whole PHP tree (the project's own `phpMyAdmin-<v>-english.zip`), arch-free like
# Adminer. `PHPMYADMIN_MAX_MAJOR` must equal `updates::PHPMYADMIN_MAX_MAJOR` in the
# app and is evidence the same way: the newest major whose tree layout and config
# loader have been run through rexenv's probe (`phpmyadmin::verify_tree`) on the
# pinned PHP. phpMyAdmin 6 moves the tree (`libraries/classes/` → `src/`), so a 6.x
# row would be dropped by every installed app — and refused at apply time by the
# probe if it were not. `../rexenv/scripts/check-php-pins.sh` compares the pair.
#
# The bytes are the project's, from its OWN file server — never GitHub's source
# archive (no vendor/), never a mirror. The host prefix the app admits is exactly
# `https://files.phpmyadmin.net/phpMyAdmin/` (its `/themes/` is where the dark
# theme is PINNED from, and a manifest row may not name one).
PHPMYADMIN_PIN="5.2.3"
PHPMYADMIN_MAX_MAJOR="5"
PHPMYADMIN_REPO="phpmyadmin/phpmyadmin"
PHPMYADMIN_BASE="https://files.phpmyadmin.net/phpMyAdmin"

PINS=(
  "7.4:7.4.33"   # ours, built here — never on static-php.dev
  "8.0:8.0.30"
  "8.1:8.1.34"
  "8.2:8.2.36"
  "8.3:8.3.37"
  "8.4:8.4.28"
  "8.5:8.5.13"
  "8.6:8.6.0"
)

DRY=0
DISCOVER=0
# ── Which OS's document (rexenv docs/PLAN-per-os-php-manifests.md) ───────────
#
# One signed document PER OS, same schema, same key, its OWN serial: `manifest.json`
# is macOS's and FROZEN (every shipped Mac keeps rows it does not understand, so a
# Linux tarball row in it would be resolved by Macs that cannot run it — the 13 Sep
# 2026 ruling, manifest-guard.py). `manifest-linux.json` carries our Linux builds
# (`php-8x-linux-N`), `manifest-windows.json` php.net's NTS zips from the archive
# directory; both carry the Adminer/phpMyAdmin rows too, because each rexenv reads
# ONE document. Every PHP row in a per-OS document is marked `"os"`; the file rows
# are not (rexenv admits an unmarked file row everywhere).
DOC="macos"
EXPLICIT=()
ADMINER_EXPLICIT=()
PHPMYADMIN_EXPLICIT=()
for a in "$@"; do
  case "$a" in
    --dry-run) DRY=1 ;;
    --discover) DISCOVER=1 ;;
    --document=*) DOC="${a#--document=}" ;;
    --document) DOC="__next__" ;;
    --check-pins)
      printf '%s\n' "${PINS[@]}"
      echo "adminer:$ADMINER_PIN (ceiling: major <= $ADMINER_MAX_MAJOR)"
      echo "phpmyadmin:$PHPMYADMIN_PIN (ceiling: major <= $PHPMYADMIN_MAX_MAJOR)"
      echo
      echo "Compare with PHP_VERSIONS in rexenv's src-tauri/src/core/binaries.rs."
      exit 0 ;;
    -*) echo "unknown flag: $a" >&2; exit 2 ;;
    # `adminer:6.0.1` names the OTHER family. Prefixed rather than guessed from
    # the number: 5.4.2 is a plausible Adminer version and a plausible typo for a
    # PHP one, and guessing wrong publishes an entry every app drops.
    adminer:*) ADMINER_EXPLICIT+=("${a#adminer:}") ;;
    phpmyadmin:*) PHPMYADMIN_EXPLICIT+=("${a#phpmyadmin:}") ;;
    *) if [ "$DOC" = "__next__" ]; then DOC="$a"; else EXPLICIT+=("$a"); fi ;;
  esac
done
case "$DOC" in macos|linux|windows) ;; *) echo "--document takes macos, linux or windows (got '$DOC')" >&2; exit 2 ;; esac
case "$DOC" in macos) DOC_FILE="manifest.json" ;; *) DOC_FILE="manifest-$DOC.json" ;; esac
echo "document: $DOC ($DOC_FILE)" >&2

command -v openssl >/dev/null || { echo "openssl required" >&2; exit 1; }
command -v gh >/dev/null || { echo "gh required" >&2; exit 1; }
# For `macho_floor` below. Checked here, not at the first binary, so a missing
# interpreter fails before ~400 MB of downloads rather than after the first one.
command -v python3 >/dev/null || { echo "python3 required" >&2; exit 1; }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT; chmod 700 "$WORK"

# The key, from the environment if CI supplied it. Written 0600 inside the 0700
# work dir and removed with it — never to the repo, never to a shared /tmp path,
# and never echoed. `set -x` is deliberately not used anywhere in this script.
# `--discover` reads and reports; it never signs. Skipping the key here is the
# whole point — the daily workflow can run with `contents: read` and no access to
# the `manifest-signing` environment at all.
if [ "$DISCOVER" -eq 0 ]; then
if [ -n "${REXENV_MANIFEST_KEY:-}" ]; then
  KEY="$WORK/manifest-key.pem"
  (umask 077; printf '%s\n' "$REXENV_MANIFEST_KEY" > "$KEY")
fi
[ -f "$KEY" ] || {
  echo "no signing key: set \$REXENV_MANIFEST_KEY or put one at $KEY" >&2
  echo "see docs/MANIFEST.md" >&2
  exit 1
}
openssl pkey -in "$KEY" -noout 2>/dev/null || {
  # A truncated or CRLF-mangled secret fails here rather than three minutes and
  # ~400 MB of downloads later, at the signing step.
  echo "the signing key is not a readable PEM private key" >&2
  exit 1
}
# And it must be the key shipped builds trust — same reason, one step further:
# a WRONG key signs perfectly well and publishes a manifest every install refuses
# in silence. Nothing upstream reports that; users simply stop being offered PHP.
PUB="$(openssl pkey -in "$KEY" -pubout -outform DER | tail -c 32 | xxd -p -c 64)"
if [ "$PUB" != "$EXPECTED_PUBKEY" ]; then
  echo "this key is not the one shipped rexenv builds trust." >&2
  echo "  signing key: $PUB" >&2
  echo "  app pins:    $EXPECTED_PUBKEY" >&2
  echo "  Rotation order is: ship an app release carrying the new public half FIRST," >&2
  echo "  then update EXPECTED_PUBKEY in this script and in publish-app-manifest.sh." >&2
  exit 1
fi
fi

# ── Serial: read what is published, increment ─────────────────────────────────
#
# The two states are told APART on purpose. "No release yet" is a genuine first
# publish and starts at 1. "There is a release and I could not read it" is a
# refusal, because the fallback is catastrophic and silent: `CUR=0` makes
# `SERIAL=1`, the tag is deleted and republished, and every installed app then
# rejects the new document forever (`accept_with`: serial 1 is not > the 4 it
# already accepted). A correctly signed manifest that nobody can install, from
# one flaky `gh` call — a TOTAL update outage with no error anywhere.
#
# The old form was a single `view && download` conditional, so a transient
# failure of either landed in the same branch as "first run ever".
CUR=0
FIRST_RUN=0
PUBLISHED=""
PUBLISHED_PHP=""
PUBLISHED_ADMINER=""
PUBLISHED_PHPMYADMIN=""
# Read through the API, never `raw.githubusercontent.com`: raw is CDN-cached for
# minutes, so right after a publish it serves the OLD document — and the serial
# read from it would then REPEAT a serial, which every installed app refuses.
if ! gh api "repos/$REPO/contents/$DOC_FILE" --jq '.sha' >/dev/null 2>&1; then
  FIRST_RUN=1
  echo "no $DOC_FILE on the branch yet — this is the first publish of the $DOC document" >&2
else
  gh api "repos/$REPO/contents/$DOC_FILE" --jq '.content' 2>/dev/null | base64 -d \
    > "$WORK/manifest.json" || {
    echo "$DOC_FILE EXISTS on the branch but could not be read." >&2
    echo "Refusing: publishing now would reset the serial, and every installed" >&2
    echo "rexenv would reject the result as a replay — permanently. Retry." >&2
    exit 1
  }
  CUR="$(sed -n 's/.*"serial"[[:space:]]*:[[:space:]]*\([0-9]\{1,\}\).*/\1/p' "$WORK/manifest.json" | head -1)"
  [ -n "$CUR" ] || {
    echo "the published $DOC_FILE has no readable \"serial\" — refusing for the" >&2
    echo "same reason as above (see docs/MANIFEST.md §3)." >&2
    exit 1
  }
  # The versions the published document already carries. Used by --discover, to
  # decide whether a human needs telling, and by the carry-forward below, which
  # puts them back into the next document. It must never filter the publish path:
  # the manifest is a REPLACEMENT set, not an accumulating one, so dropping an
  # already-published version from a later run would delete it from the document
  # and drop those users back to the pin compiled into their app.
  PUBLISHED="$(tr ',' '\n' < "$WORK/manifest.json" \
    | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([0-9][0-9.]*\)".*/\1/p' | sort -u)"
  # Split by FAMILY. The flat list above cannot answer "is this php or adminer?",
  # and both families number x.y.z — 5.4.2 is a real Adminer version and a
  # plausible PHP one. `"name":"php"` is matched exactly so `php-fpm` and
  # `php-licenses` do not land in the PHP list; each version appears once there,
  # and the hashing loop fetches all six artifacts from it anyway.
  PUBLISHED_PHP="$(tr '{' '\n' < "$WORK/manifest.json" \
    | sed -n 's/.*"name":"php","version":"\([^"]*\)".*/\1/p' | sort -Vu)"
  PUBLISHED_ADMINER="$(tr '{' '\n' < "$WORK/manifest.json" \
    | sed -n 's/.*"name":"adminer","version":"\([^"]*\)".*/\1/p' | sort -Vu)"
  PUBLISHED_PHPMYADMIN="$(tr '{' '\n' < "$WORK/manifest.json" \
    | sed -n 's/.*"name":"phpmyadmin","version":"\([^"]*\)".*/\1/p' | sort -Vu)"
fi
SERIAL=$((CUR + 1))
# A per-OS document's FIRST serial must clear the macOS document's current one: every
# Windows and Linux rexenv shipped before 24 Oct 2026 read `manifest.json` and remembers
# ITS serial as the highest accepted (one number per install, not per document), so a
# fresh `manifest-windows.json` at serial 1 is refused as a replay — measured on the Dell
# the day the Windows document was first published ("serial (1) is OLDER than the highest
# already accepted (11)"). Starting above the macOS serial costs nothing and makes the
# first per-OS document the one those installs accept.
# Not only on the first run: the serial-1 documents of 24 Oct 2026 were published before
# this rule existed, so a per-OS document BELOW the macOS serial is lifted above it whenever
# it is republished (monotonic for every reader either way).
if [ "$DOC" != macos ]; then
  MAC_SERIAL="$(gh api "repos/$REPO/contents/manifest.json" --jq '.content' 2>/dev/null | base64 -d \
    | sed -n 's/.*"serial"[[:space:]]*:[[:space:]]*\([0-9]\{1,\}\).*/\1/p' | head -1)"
  if [ -n "$MAC_SERIAL" ] && [ "$SERIAL" -le "$MAC_SERIAL" ]; then
    echo "$DOC document: serial $SERIAL → $((MAC_SERIAL + 1)) (above the macOS document's $MAC_SERIAL, which every pre-24-Oct-2026 install remembers)" >&2
    SERIAL=$((MAC_SERIAL + 1))
  fi
fi
# A FLOOR, for the one case the read cannot see: the manifest used to be a
# release asset, and that release is gone (GitHub burns a tag once an immutable
# release on it is deleted). Installs that accepted serial 1 from the OLD home
# still remember it, so the file-hosted document has to start above them — and
# a repeated serial is accepted as a no-op and never STORED, which would lose
# every entry added since. Set it once during a move; leave it unset after.
FLOOR="${REXENV_MANIFEST_SERIAL_FLOOR:-0}"
if [ "$SERIAL" -le "$FLOOR" ]; then
  echo "serial floor: $SERIAL → $((FLOOR + 1))" >&2
  SERIAL=$((FLOOR + 1))
fi
# Belt and braces on the read failing: only a genuine first run may publish 1.
if [ "$SERIAL" -le 1 ] && [ "$FIRST_RUN" -eq 0 ]; then
  echo "serial would be $SERIAL on a repo that already has a manifest — refusing" >&2
  exit 1
fi


# ── Discovery ─────────────────────────────────────────────────────────────────
#
# **Asked of php.net, not of static-php.dev.** Discovery used to probe upward from
# each pin on `dl.static-php.dev` — the right question while the manifest carried
# THEIR bytes, and the wrong one since it carries ours: static-php.dev stopped at
# 8.5.8 / 8.4.23 / 8.3.32 / 8.2.32, so 8.5.9…8.5.11 and then the 21 Oct 2026 critical
# release (CVE-2026-109618/109619) were invisible here, and the daily `--discover`
# said "nothing new" through a security release. php.net's release index is the
# authority on what exists. Its NEWEST patch per minor is what is asked for; one we have not built is NOT offered:
# the hashing loop skips it and says "BUILD IT FIRST", which is the point of
# discovering it.
#
# A failed or unreadable index is fatal, never "no new versions": an empty answer
# from a broken fetch is exactly how a discovery goes quiet without anyone noticing.
PHPNET_RELEASES="https://www.php.net/releases/index.php?json&max=100&version="
# Naming versions on the command line ADDS to discovery; it does not replace it.
# It used to replace it, and that is a truncation bug rather than a preference:
# the manifest is a REPLACEMENT document, so `publish-manifest.sh 8.3.32` wrote a
# manifest containing ONLY 8.3.32 and silently DELETED every other version from
# it — after which a user on 8.2.32 can no longer resolve it (a fresh install or
# a cache repair fails, and `php_update_apply` refuses it as unvouched).
#
# The one legitimate use of an explicit version — "upstream published it but my
# probe cannot see it" — is served by adding, not by replacing.
VERSIONS=()
if [ ${#EXPLICIT[@]} -gt 0 ]; then
  VERSIONS=("${EXPLICIT[@]}")
  echo "explicit versions: ${VERSIONS[*]} (discovery still runs; these are added)" >&2
fi
{
  echo "discovering patches newer than each pin…" >&2
  for entry in "${PINS[@]}"; do
    minor="${entry%%:*}"; pin="${entry##*:}"
    [ "$minor" = "7.4" ] && continue   # EOL; its fixes are same-version rebuilds, moved by a pin
    INDEX="$(curl -fsSL --retry 3 --max-time 30 "${PHPNET_RELEASES}${minor}")" || {
      echo "could not read php.net's release index for $minor — refusing to report \"nothing new\"" >&2
      exit 1
    }
    LISTED="$(grep -oE "\"${minor//./\\.}\\.[0-9]+\":" <<<"$INDEX" | tr -d '":' | sort -Vu || true)"
    [ -n "$LISTED" ] || { echo "php.net's release index lists no $minor release — unreadable, refusing" >&2; exit 1; }
    # The NEWEST patch only. Every patch between the pin and it is superseded — the
    # newest carries its fixes — so naming 8.2.33 and 8.2.34 as "build it first"
    # would send someone to build releases nobody should install. What is already
    # published is carried forward below regardless.
    v="$(tail -1 <<<"$LISTED")"
    if [ "${v##*.}" -gt "${pin##*.}" ]; then
      echo "  found $v (php.net's newest $minor)" >&2
      VERSIONS+=("$v")
    fi
  done
}
# Dedupe, keep version order. `sort -V` so 8.3.9 precedes 8.3.10.
if [ ${#VERSIONS[@]} -gt 0 ]; then
  # shellcheck disable=SC2207
  VERSIONS=($(printf '%s\n' "${VERSIONS[@]}" | sort -Vu))
fi

# ── Adminer discovery: a LISTING, not a probe ────────────────────────────────
#
# PHP is probed upward because static-php.dev publishes no index. Adminer does:
# the GitHub releases API is authoritative, so guessing 5.4.3, 5.4.4, … would be
# slower AND wrong at every track boundary — the pin is 5.4.2 and the newest is
# 6.0.1, which no upward-from-the-pin walk with a miss budget would ever reach.
#
# `.draft==false` is load-bearing and non-obvious: this script runs with GH_TOKEN
# in CI, so drafts ARE visible to it — and a draft's asset URL 404s for everyone
# else. Publishing one would put an entry in the manifest that no user can
# resolve. Prereleases are excluded for the ordinary reason.
ADMINER_VERSIONS=()
if [ ${#ADMINER_EXPLICIT[@]} -gt 0 ]; then
  ADMINER_VERSIONS=("${ADMINER_EXPLICIT[@]}")
  echo "explicit adminer versions: ${ADMINER_VERSIONS[*]} (discovery still runs)" >&2
fi
echo "listing adminer releases newer than ${ADMINER_PIN}…" >&2
while read -r tag; do
  v="${tag#v}"
  case "$v" in [0-9]*.[0-9]*.[0-9]*) ;; *) continue ;; esac
  # Strictly newer than the pin. `sort -V` decides, so 5.4.10 beats 5.4.9.
  [ "$(printf '%s\n%s\n' "$ADMINER_PIN" "$v" | sort -V | tail -1)" = "$v" ] || continue
  [ "$v" = "$ADMINER_PIN" ] && continue
  # …and at or below the ceiling the app will accept.
  [ "${v%%.*}" -le "$ADMINER_MAX_MAJOR" ] || {
    echo "  skipping $v — major above the probed ceiling ($ADMINER_MAX_MAJOR)" >&2
    continue
  }
  echo "  found adminer $v" >&2
  ADMINER_VERSIONS+=("$v")
done < <(gh api "repos/$ADMINER_REPO/releases" --paginate \
  --jq '.[] | select(.draft==false and .prerelease==false) | .tag_name' 2>/dev/null || true)
if [ ${#ADMINER_VERSIONS[@]} -gt 0 ]; then
  # shellcheck disable=SC2207
  ADMINER_VERSIONS=($(printf '%s\n' "${ADMINER_VERSIONS[@]}" | sort -Vu))
fi

# ── phpMyAdmin discovery: the same listing ───────────────────────────────────
#
# The project tags releases `RELEASE_5_2_3` on GitHub (no assets there — the zip
# lives on files.phpmyadmin.net, which publishes no index), so the tag list is the
# authoritative "what exists" and the file server is where the bytes come from.
# Drafts and prereleases excluded for the reasons Adminer's block gives.
PHPMYADMIN_VERSIONS=()
if [ ${#PHPMYADMIN_EXPLICIT[@]} -gt 0 ]; then
  PHPMYADMIN_VERSIONS=("${PHPMYADMIN_EXPLICIT[@]}")
  echo "explicit phpmyadmin versions: ${PHPMYADMIN_VERSIONS[*]} (discovery still runs)" >&2
fi
echo "listing phpmyadmin releases newer than ${PHPMYADMIN_PIN}…" >&2
while read -r tag; do
  v="${tag#RELEASE_}"; v="${v//_/.}"
  case "$v" in [0-9]*.[0-9]*.[0-9]*) ;; *) continue ;; esac
  case "$v" in *.*.*.*) continue ;; esac   # a four-part tag is not an x.y.z the app accepts
  [ "$(printf '%s\n%s\n' "$PHPMYADMIN_PIN" "$v" | sort -V | tail -1)" = "$v" ] || continue
  [ "$v" = "$PHPMYADMIN_PIN" ] && continue
  [ "${v%%.*}" -le "$PHPMYADMIN_MAX_MAJOR" ] || {
    echo "  skipping phpmyadmin $v — major above the probed ceiling ($PHPMYADMIN_MAX_MAJOR)" >&2
    continue
  }
  echo "  found phpmyadmin $v" >&2
  PHPMYADMIN_VERSIONS+=("$v")
done < <(gh api "repos/$PHPMYADMIN_REPO/releases" --paginate \
  --jq '.[] | select(.draft==false and .prerelease==false) | .tag_name' 2>/dev/null || true)
if [ ${#PHPMYADMIN_VERSIONS[@]} -gt 0 ]; then
  # shellcheck disable=SC2207
  PHPMYADMIN_VERSIONS=($(printf '%s\n' "${PHPMYADMIN_VERSIONS[@]}" | sort -Vu))
fi

if [ "$DISCOVER" -eq 1 ]; then
  # QUALIFIED: unqualified, an issue body reads "8.4.24 5.5.1" and a human
  # cannot tell which project 5.5.1 belongs to.
  # Each family is compared against its OWN published list. Against the flat one,
  # an Adminer version that happens to equal a PHP version would report the PHP
  # patch as "already published" and the issue would never name it.
  # `${arr[@]:+...}` on every expansion: macOS ships bash 3.2, where `"${arr[@]}"`
  # on an EMPTY array is an unbound variable under `set -u` and kills the script.
  # An empty list here is the normal quiet day — no new PHP upstream — so the
  # daily discovery job would have died exactly when it had nothing to report,
  # which is the `set -e`/`pipefail` failure this repo has already paid for three
  # times. `${arr[*]:-none}` below is safe — the default makes it a bound
  # expansion — so only the `[@]` loops need the guard.
  NEW=()
  for V in ${VERSIONS[@]:+"${VERSIONS[@]}"}; do
    printf '%s\n' "$PUBLISHED_PHP" | grep -qx "$V" || NEW+=("php:$V")
  done
  for V in ${ADMINER_VERSIONS[@]:+"${ADMINER_VERSIONS[@]}"}; do
    printf '%s\n' "$PUBLISHED_ADMINER" | grep -qx "$V" || NEW+=("adminer:$V")
  done
  for V in ${PHPMYADMIN_VERSIONS[@]:+"${PHPMYADMIN_VERSIONS[@]}"}; do
    printf '%s\n' "$PUBLISHED_PHPMYADMIN" | grep -qx "$V" || NEW+=("phpmyadmin:$V")
  done
  echo "upstream above the pins — php: ${VERSIONS[*]:-none}" >&2
  echo "upstream above the pins — adminer: ${ADMINER_VERSIONS[*]:-none}" >&2
  echo "upstream above the pins — phpmyadmin: ${PHPMYADMIN_VERSIONS[*]:-none}" >&2
  echo "already in the published manifest: $(printf '%s ' $PUBLISHED)" >&2
  [ ${#NEW[@]} -gt 0 ] && printf '%s\n' ${NEW[@]:+"${NEW[@]}"}
  exit 0
fi

if [ ${#VERSIONS[@]} -eq 0 ] && [ ${#ADMINER_VERSIONS[@]} -eq 0 ] && [ ${#PHPMYADMIN_VERSIONS[@]} -eq 0 ]; then
  echo
  echo "Nothing newer than the pins is published upstream. Nothing to do."
  echo "That is the NORMAL state: static-php.dev rebuilds after each upstream"
  echo "release and trails php.net by days or weeks. Re-run later."
  exit 0
fi

# ── Carry forward everything the published document already offers ────────────
#
# Discovery probes STRICTLY ABOVE each pin, so the moment a version becomes the
# pin it stops being discovered — and since the manifest is a REPLACEMENT
# document, the next publish would simply not contain it any more. That is not
# hypothetical: on 19 Sep 2026 a routine "publish Adminer 6.1.0" run computed a
# document missing 8.1.34, 8.4.23 and 8.5.8 — eighteen entries — purely because
# rexenv's pins had moved up to meet them. The drop guard below refused it, and
# the fix was to name all three on the command line by hand, which is a step
# nobody will remember and the discovery issue explicitly tells you to skip.
#
# So the published set is re-stated rather than re-derived. Carrying a version
# forward re-fetches and re-hashes it from OUR immutable release, so this cannot
# launder a stale digest: the bytes are read again every time.
#
# Placed AFTER the "nothing newer upstream" exit on purpose. This must not make
# a quiet day look like work — with nothing new to add, the correct outcome is
# still to publish nothing and leave the serial where it is.
if [ -n "$PUBLISHED_PHP" ]; then
  while IFS= read -r v; do
    [ -n "$v" ] && VERSIONS+=("$v")
  done <<< "$PUBLISHED_PHP"
  # shellcheck disable=SC2207
  VERSIONS=($(printf '%s\n' "${VERSIONS[@]}" | sort -Vu))
fi
if [ -n "$PUBLISHED_ADMINER" ]; then
  while IFS= read -r v; do
    [ -n "$v" ] && ADMINER_VERSIONS+=("$v")
  done <<< "$PUBLISHED_ADMINER"
  # shellcheck disable=SC2207
  ADMINER_VERSIONS=($(printf '%s\n' "${ADMINER_VERSIONS[@]}" | sort -Vu))
fi
if [ -n "$PUBLISHED_PHPMYADMIN" ]; then
  while IFS= read -r v; do
    [ -n "$v" ] && PHPMYADMIN_VERSIONS+=("$v")
  done <<< "$PUBLISHED_PHPMYADMIN"
  # shellcheck disable=SC2207
  PHPMYADMIN_VERSIONS=($(printf '%s\n' "${PHPMYADMIN_VERSIONS[@]}" | sort -Vu))
fi

# ── The macOS floor a Mach-O declares, read from its own load commands ────────
#
# Not `vtool`/`otool`: those are Xcode tools and this runs on ubuntu-latest,
# where `vtool` is "command not found" — and inside `FLOOR="$(vtool … | awk …)"`
# under `set -euo pipefail` that 127 is a SILENT exit. Run 36321683217 (27 Sep
# 2026) died that way one line after its first hash, so no publish had succeeded
# since minMacos landed on 23 Sep. The same parse as rexenv's `core/macho.rs`
# (`min_macos`), which the app uses to judge the same bytes: LC_BUILD_VERSION
# with platform macOS, else LC_VERSION_MIN_MACOSX; a fat file uses its first
# slice. Printed the way otool prints it (`12.0`, `12.0.1`). Prints NOTHING for
# anything it cannot read, and always exits 0 — the caller refuses an empty floor
# out loud rather than dying without a word.
macho_floor() {
  python3 - "$1" <<'PY' 2>/dev/null || true
import struct, sys
with open(sys.argv[1], "rb") as f:
    b = f.read(1 << 20)
start = 0
if struct.unpack_from(">I", b, 0)[0] == 0xCAFEBABE:        # FAT_MAGIC
    start = struct.unpack_from(">I", b, 8 + 8)[0]         # first fat_arch.offset
    with open(sys.argv[1], "rb") as f:
        f.seek(start); b = f.read(1 << 20); start = 0
magic, _, _, _, ncmds, sizeofcmds = struct.unpack_from("<6I", b, start)
if magic != 0xFEEDFACF:                                    # MH_MAGIC_64
    sys.exit(0)
at, end = start + 32, start + 32 + sizeofcmds
v = None
for _ in range(ncmds):
    cmd, size = struct.unpack_from("<II", b, at)
    if size < 8 or at + size > end:
        sys.exit(0)
    if cmd == 0x32 and struct.unpack_from("<I", b, at + 8)[0] == 1:   # LC_BUILD_VERSION, macOS
        v = struct.unpack_from("<I", b, at + 12)[0]; break
    if cmd == 0x24:                                                   # LC_VERSION_MIN_MACOSX
        v = struct.unpack_from("<I", b, at + 8)[0]; break
    at += size
if v is not None:
    x, y, z = v >> 16, (v >> 8) & 0xFF, v & 0xFF
    print(f"{x}.{y}.{z}" if z else f"{x}.{y}")
PY
}

# ── Hash every artifact, from the URL rexenv itself will use ──────────────────
# Not from a build directory: the digest has to describe the bytes a USER receives.
ENTRIES=""; KEPT=()
for V in ${VERSIONS[@]:+"${VERSIONS[@]}"}; do
  case "$V" in [0-9]*.[0-9]*.[0-9]*) ;; *) echo "not an x.y.z patch: $V" >&2; exit 1 ;; esac
  MINOR="${V%.*}"
  printf '%s\n' "${PINS[@]}" | grep -q "^${MINOR}:" || {
    echo "$V is not a patch of a minor rexenv ships — the app would drop it. Skipping." >&2
    continue
  }
  # Ours or nothing (see "Whose bytes this document points at"). A patch upstream
  # has published and we have not built yet is skipped — loudly, so the operator
  # knows the answer is "build it first" rather than "nothing to do".
  GROUP=""; ok=1
  case "$DOC" in
  linux)
    TAG="$(LINUX_RELEASE_TAG_FOR "$V")"
    if [ -z "$TAG" ]; then
      echo "  → $V has no rexenv LINUX build yet — BUILD IT FIRST (Actions → Build PHP 8.x, Linux)," >&2
      echo "     then re-run with --document linux." >&2
      continue
    fi
    for KIND in cli fpm licenses; do
      for ARCH in arm64 x86_64; do
        case "$ARCH" in arm64) U=aarch64 ;; *) U=x86_64 ;; esac
        case "$KIND" in
          licenses) URL="$OURS_BASE/$TAG/licenses-php-${V}-linux-${U}.tar.gz" ;;
          *)        URL="$OURS_BASE/$TAG/php-${V}-${KIND}-linux-${U}.tar.gz" ;;
        esac
        OUT="$WORK/${V}-${KIND}-${ARCH}"
        printf '  %s %s %s (linux) … ' "$V" "$KIND" "$ARCH"
        if ! curl -fsSL --retry 3 -o "$OUT" "$URL"; then echo "MISSING"; ok=0; break 2; fi
        SHA="$(shasum -a 256 "$OUT" | awk '{print $1}')"; echo "$SHA"
        case "$KIND" in fpm) NAME=php-fpm ;; licenses) NAME=php-licenses ;; *) NAME=php ;; esac
        if [ "$KIND" != licenses ]; then
          MEMBER=php; [ "$KIND" = fpm ] && MEMBER=php-fpm
          tar -tzf "$OUT" | grep -qx "$MEMBER" || { echo "  → $V $KIND $ARCH: no $MEMBER member" >&2; ok=0; break 2; }
          GROUP="${GROUP:+$GROUP,}$(printf '{"name":"%s","version":"%s","arch":"%s","os":"linux","url":"%s","sha256":"%s"}' "$NAME" "$V" "$ARCH" "$URL" "$SHA")"
        else
          # Licences are a file row: unmarked, admitted on every OS, told apart by the URL.
          GROUP="${GROUP:+$GROUP,}$(printf '{"name":"%s","version":"%s","arch":"%s","url":"%s","sha256":"%s"}' "$NAME" "$V" "$ARCH" "$URL" "$SHA")"
        fi
      done
    done
    ;;
  windows)
    URL="$PHPNET_WIN_BASE/php-${V}-nts-Win32-$(WINDOWS_TOOLSET_FOR "$V")-x64.zip"
    OUT="$WORK/${V}-win.zip"
    printf '  %s php x64 (windows, php.net) … ' "$V"
    if ! curl -fsSL --retry 3 -o "$OUT" "$URL"; then
      echo "MISSING"
      echo "  → php.net has no $(basename "$URL") in its archive (yet) — dropped." >&2
      ok=0
    else
      SHA="$(shasum -a 256 "$OUT" | awk '{print $1}')"; echo "$SHA"
      python3 - "$OUT" <<'PY' || { echo "  → $V: php.exe / php-cgi.exe missing from the zip" >&2; ok=0; }
import sys, zipfile
names = set(zipfile.ZipFile(sys.argv[1]).namelist())
sys.exit(0 if {"php.exe", "php-cgi.exe"} <= names else 1)
PY
      if [ "$ok" -eq 1 ]; then
        # x64 for EVERY arch: Windows on ARM runs x64 under emulation and php.net publishes
        # no arm64 build — rexenv's own Windows pins say the same (one zip, both `Arch`es).
        for ARCH in arm64 x86_64; do
          GROUP="${GROUP:+$GROUP,}$(printf '{"name":"php","version":"%s","arch":"%s","os":"windows","url":"%s","sha256":"%s"}' "$V" "$ARCH" "$URL" "$SHA")"
        done
      fi
    fi
    ;;
  *)
    TAG="$(RELEASE_TAG_FOR "$V")"
    if [ -z "$TAG" ]; then
      echo "  → $V has no rexenv build yet — BUILD IT FIRST (Actions → Build PHP 8.x)," >&2
      echo "     then re-run. Upstream's build has no pdo_pgsql, so offering it would" >&2
      echo "     take PostgreSQL away from every site on this minor." >&2
      continue
    fi
    for KIND in cli fpm licenses; do
      for ARCH in arm64 x86_64; do
        case "$ARCH" in arm64) U=aarch64 ;; *) U=x86_64 ;; esac
        case "$KIND" in
          licenses) URL="$OURS_BASE/$TAG/licenses-php-${V}-${U}.tar.gz" ;;
          *)        URL="$OURS_BASE/$TAG/php-${V}-${KIND}-macos-${U}.tar.gz" ;;
        esac
        OUT="$WORK/${V}-${KIND}-${ARCH}"
        printf '  %s %s %s … ' "$V" "$KIND" "$ARCH"
        if ! curl -fsSL --retry 3 -o "$OUT" "$URL"; then
          echo "MISSING"; ok=0; break 2
        fi
        SHA="$(shasum -a 256 "$OUT" | awk '{print $1}')"
        echo "$SHA"
        case "$KIND" in
          fpm)      NAME=php-fpm ;;
          licenses) NAME=php-licenses ;;
          *)        NAME=php ;;
        esac
        # The macOS floor the Mach-O DECLARES, read from the bytes just hashed —
        # `minMacos` in the entry. rexenv resolves a pin set per host tier since
        # 23 Sep 2026 (its docs/PLAN-macos-13-floor.md §6.5): a macOS 13 or 14 host
        # is offered only an entry whose floor it meets, and an entry with NONE is
        # a build nobody measured, so it is never offered to a legacy host at all.
        # Licences are text and carry no floor. Read with `macho_floor` (above);
        # refuse to publish a Mach-O whose floor cannot be read rather than guess one.
        FLOOR=""
        if [ "$KIND" != licenses ]; then
          X="$WORK/x-${V}-${KIND}-${ARCH}"; mkdir -p "$X"
          MEMBER=php; [ "$KIND" = fpm ] && MEMBER=php-fpm
          tar -xzf "$OUT" -C "$X" "$MEMBER" 2>/dev/null || { echo "  → $V $KIND $ARCH: no $MEMBER member" >&2; ok=0; break 2; }
          FLOOR="$(macho_floor "$X/$MEMBER")"
          if [ -z "$FLOOR" ]; then
            echo "  → $V $KIND $ARCH: cannot read a macOS floor off the binary — not publishing a guess" >&2
            ok=0; break 2
          fi
          echo "     minos $FLOOR"
        fi
        if [ -n "$FLOOR" ]; then
          GROUP="${GROUP:+$GROUP,}$(printf '{"name":"%s","version":"%s","arch":"%s","url":"%s","sha256":"%s","minMacos":"%s"}' \
            "$NAME" "$V" "$ARCH" "$URL" "$SHA" "$FLOOR")"
        else
          GROUP="${GROUP:+$GROUP,}$(printf '{"name":"%s","version":"%s","arch":"%s","url":"%s","sha256":"%s"}' \
            "$NAME" "$V" "$ARCH" "$URL" "$SHA")"
        fi
      done
    done
    ;;
  esac
  if [ "$ok" -eq 1 ]; then
    ENTRIES="${ENTRIES:+$ENTRIES,}$GROUP"; KEPT+=("$V")
  else
    # All SIX or none — cli, fpm and licences, on both arches. rexenv resolves
    # every one of them; a half-published version would offer an update that
    # fails on one Mac and works on another, or one that installs an interpreter
    # and then refuses on its licences.
    echo "  → $V is incomplete upstream; dropped entirely."
  fi
done

# ── Adminer: one artifact per version, arch-free ─────────────────────────────
#
# `arch: "any"` because it is ONE .php file — the same bytes on every machine.
# Publishing it twice under two arch labels would be a fiction stated twice, and
# rexenv refuses it: `Family::Adminer::arch_ok` accepts only "any", so a per-arch
# row is dropped and the version becomes unofferable.
for V in ${ADMINER_VERSIONS[@]:+"${ADMINER_VERSIONS[@]}"}; do
  case "$V" in [0-9]*.[0-9]*.[0-9]*) ;; *) echo "not an x.y.z adminer version: $V" >&2; exit 1 ;; esac
  [ "${V%%.*}" -le "$ADMINER_MAX_MAJOR" ] || {
    echo "adminer $V is above the probed ceiling ($ADMINER_MAX_MAJOR) — the app would drop it. Skipping." >&2
    continue
  }
  # The `-en.php` asset: the English-only build, which is what rexenv pins.
  URL="$ADMINER_BASE/v${V}/adminer-${V}-en.php"
  OUT="$WORK/adminer-$V"
  printf '  adminer %s … ' "$V"
  if ! curl -fsSL --retry 3 -o "$OUT" "$URL"; then
    echo "MISSING"
    echo "  → adminer $V has no $(basename "$URL") asset; dropped." >&2
    continue
  fi
  SHA="$(shasum -a 256 "$OUT" | awk '{print $1}')"
  echo "$SHA"
  ENTRIES="${ENTRIES:+$ENTRIES,}$(printf '{"name":"adminer","version":"%s","arch":"any","url":"%s","sha256":"%s"}' \
    "$V" "$URL" "$SHA")"
  KEPT+=("adminer $V")
done

# ── phpMyAdmin: one zip per version, arch-free, cross-checked with the project ──
#
# The project publishes a `.sha256` beside every release file. Our digest is what
# the app will enforce, so it is computed from the bytes we downloaded — and then
# REQUIRED to equal the project's. A disagreement means the file server handed us
# something the project did not sign off (a truncated transfer, a swapped asset),
# and that is a version to DROP loudly, never to publish with the digest we saw.
for V in ${PHPMYADMIN_VERSIONS[@]:+"${PHPMYADMIN_VERSIONS[@]}"}; do
  case "$V" in [0-9]*.[0-9]*.[0-9]*) ;; *) echo "not an x.y.z phpmyadmin version: $V" >&2; exit 1 ;; esac
  [ "${V%%.*}" -le "$PHPMYADMIN_MAX_MAJOR" ] || {
    echo "phpmyadmin $V is above the probed ceiling ($PHPMYADMIN_MAX_MAJOR) — the app would drop it. Skipping." >&2
    continue
  }
  # The english-only zip, which is what rexenv pins (10.8 MB; all-languages is 15 MB
  # of translations the console never shows).
  URL="$PHPMYADMIN_BASE/$V/phpMyAdmin-$V-english.zip"
  OUT="$WORK/phpmyadmin-$V"
  printf '  phpmyadmin %s … ' "$V"
  if ! curl -fsSL --retry 3 -o "$OUT" "$URL"; then
    echo "MISSING"
    echo "  → phpmyadmin $V has no $(basename "$URL") on files.phpmyadmin.net; dropped." >&2
    continue
  fi
  SHA="$(shasum -a 256 "$OUT" | awk '{print $1}')"
  THEIRS="$(curl -fsSL --retry 3 "$URL.sha256" 2>/dev/null | awk '{print $1}' | head -1 || true)"
  if [ -z "$THEIRS" ]; then
    echo "$SHA (no .sha256 published beside it)"
    echo "  → phpmyadmin $V: the project publishes no .sha256 for this file; dropped rather than vouched for alone." >&2
    continue
  fi
  if [ "$THEIRS" != "$SHA" ]; then
    echo "DIGEST MISMATCH"
    echo "  → phpmyadmin $V: our download hashes $SHA, the project's .sha256 says $THEIRS; dropped." >&2
    continue
  fi
  echo "$SHA (matches the project's .sha256)"
  ENTRIES="${ENTRIES:+$ENTRIES,}$(printf '{"name":"phpmyadmin","version":"%s","arch":"any","url":"%s","sha256":"%s"}' \
    "$V" "$URL" "$SHA")"
  KEPT+=("phpmyadmin $V")
done

[ ${#KEPT[@]} -gt 0 ] || { echo "no complete version to publish"; exit 0; }

# A dry run writes into the scratch dir, not the working tree: manifest.json and
# manifest.json.sig are TRACKED files now (they are the published artifact), and
# a "look, publish nothing" flag that leaves the repo dirty is a flag that lies.
#
# MANIFEST_DRY_OUT names that scratch dir when a caller needs to READ the result:
# the workflow uploads it as the run's `manifest` artifact. Before it did, the dry
# run's artifact was the TRACKED manifest.json — the already-published document —
# so a dry run that would have moved five versions to php-8x-8 showed the old -3…-7
# URLs and digests (run 37631757183, 7 Oct 2026), and only the log said otherwise.
OUT_DIR="."
[ "$DRY" -eq 1 ] && OUT_DIR="${MANIFEST_DRY_OUT:-$WORK/out}" && mkdir -p "$OUT_DIR"
printf '{"serial":%d,"generatedAt":"%s","minAppVersion":"%s","artifacts":[%s]}' \
  "$SERIAL" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$MIN_APP" "$ENTRIES" > "$OUT_DIR/$DOC_FILE"

# ── The document carries only what its FILE says it carries ──────────────────
#
# `manifest.json` is the macOS document and it is FROZEN: every shipped macOS build keeps
# a row it does not understand, so a row carrying `os` (a Windows or Linux PHP build) or an
# arch spelling rexenv's `Family::arch_ok` does not resolve would be published to Macs that
# cannot run it (rexenv docs/TODO.md "Update catalogs across OSes", ruled 13 Sep 2026; the
# reader's own lock is rexenv ledger #755). Checked HERE, on the bytes about to be signed —
# this script writes no `os` today, and that is exactly the kind of fact a guard exists to
# keep true when the per-OS documents arrive. `scripts/manifest-guard.py --self-test` proves
# the guard against the shapes it refuses.
python3 scripts/manifest-guard.py --document "$DOC" "$OUT_DIR/$DOC_FILE" \
  || { echo "refusing to sign: the document is not a $DOC document (see above)" >&2; exit 1; }

# ── Nothing the published document carries may DISAPPEAR ──────────────────────
#
# The manifest is a REPLACEMENT document, so every publish can silently delete.
# A dropped entry is not cosmetic: a user already on that version can no longer
# resolve it (a fresh install or a cache repair fails, and an apply refuses it as
# unvouched), and the app has no way to notice — the document it fetched is
# perfectly signed.
#
# Discovery is a live probe of somebody else's server, so "it answered yesterday
# and 404s today" is a normal Tuesday, not a decision. This is the check that
# turns that into a refusal instead of a deletion. Checked HERE, after the
# document is written and before it is signed, because the thing to compare is
# what will actually be published.
if [ "$FIRST_RUN" -eq 0 ]; then
  missing=""
  # name|version|arch triples, one per line, from the PUBLISHED document.
  while IFS= read -r triple; do
    [ -n "$triple" ] || continue
    n="${triple%%|*}"; rest="${triple#*|}"; v="${rest%%|*}"; a="${rest##*|}"
    grep -q "\"name\":\"$n\",\"version\":\"$v\",\"arch\":\"$a\"" "$OUT_DIR/$DOC_FILE" \
      || missing="${missing}  $n $v ($a)"$'\n'
  done < <(tr '{' '\n' < "$WORK/manifest.json" \
    | sed -n 's/.*"name":"\([^"]*\)","version":"\([^"]*\)","arch":"\([^"]*\)".*/\1|\2|\3/p')
  if [ -n "$missing" ]; then
    echo >&2
    echo "REFUSING: the new manifest DROPS entries the published one carries:" >&2
    printf '%s' "$missing" >&2
    echo "Publishing it would delete them from the document, and users already on" >&2
    echo "those versions could no longer resolve them. If a version really is gone" >&2
    echo "upstream, say so deliberately: name every version you DO want on the" >&2
    echo "command line (they are added to discovery, not substituted for it) and" >&2
    echo "re-run with REXENV_MANIFEST_ALLOW_DROP=1." >&2
    [ "${REXENV_MANIFEST_ALLOW_DROP:-0}" = "1" ] || exit 1
    echo "REXENV_MANIFEST_ALLOW_DROP=1 — proceeding anyway." >&2
  fi
fi

# ── Sign, then verify OUR OWN signature ───────────────────────────────────────
# A signature nobody checked is a release nobody can install, and the failure
# lands on a user as "the manifest signature does not verify".
openssl pkeyutl -sign -inkey "$KEY" -rawin -in "$OUT_DIR/$DOC_FILE" -out "$WORK/sig.bin"
xxd -p -c 256 < "$WORK/sig.bin" | tr -d '\n' > "$OUT_DIR/$DOC_FILE.sig"
openssl pkeyutl -verify -pubin -inkey <(openssl pkey -in "$KEY" -pubout) \
  -rawin -in "$OUT_DIR/$DOC_FILE" -sigfile "$WORK/sig.bin" >/dev/null \
  || { echo "our own signature does not verify — refusing to publish" >&2; exit 1; }

echo
echo "$DOC_FILE: serial $CUR → $SERIAL   versions: ${KEPT[*]}   entries: $(( $(grep -o '"name"' "$OUT_DIR/$DOC_FILE" | wc -l) ))"
echo "signed with public key $PUB (matches the key shipped builds pin)"

if [ "$DRY" -eq 1 ]; then
  echo
  echo "--dry-run: written to $OUT_DIR (outside the working tree), nothing published."
  exit 0
fi

# ── Publish: a COMMIT on the default branch ──────────────────────────────────
#
# It was a release whose tag was deleted and recreated on every publish. Two
# things killed that on 18 Aug 2026, in one run: GitHub's immutable releases
# permanently BURN a tag name once a release on it is deleted, so `release
# create` failed after the delete had already succeeded and the URL stayed 404;
# and, independently, delete-then-create is an availability hole by construction
# — between the two calls the manifest does not exist, and every app checking in
# that window sees "couldn't check".
#
# A commit is atomic and has neither problem. It also gains what the moved tag
# deliberately destroyed: git keeps every manifest ever published, so "what was
# signed, and when" is answerable afterwards. Safe for the same reason the moved
# tag was: these bytes are trusted for their SIGNATURE, never for their location.
#
# ONE commit carrying BOTH files, through the Git Data API. It used to be two
# Contents-API PUTs — the document, then its .sig — which is two commits, not
# one. On 6 Nov 2026 the three documents were published at once: Linux's commits
# landed between Windows' two, Windows' second PUT got HTTP 409 ("is at … but
# expected …"), and main was left serving manifest-windows.json at serial 13 next
# to the serial-12 signature — a document every Windows install refuses. Even
# without a race, two commits left a window in which document and signature did
# not match. A commit that holds both cannot.
#
# The ref update is a fast-forward (force=false). If another document's publish
# moved the branch meanwhile, it is refused, and we rebuild the tree on the NEW
# head — that keeps the other document's commit — and try again.
BRANCH="$(gh api "repos/$REPO" --jq '.default_branch')"
blob() {
  gh api -X POST "repos/$REPO/git/blobs" -f encoding=base64 \
    -f "content=$(base64 < "$1" | tr -d '\n')" --jq '.sha'
}
DOC_BLOB="$(blob "$OUT_DIR/$DOC_FILE")"
SIG_BLOB="$(blob "$OUT_DIR/$DOC_FILE.sig")"
published=0
for attempt in 1 2 3 4 5; do
  head="$(gh api "repos/$REPO/git/ref/heads/$BRANCH" --jq '.object.sha')"
  base_tree="$(gh api "repos/$REPO/git/commits/$head" --jq '.tree.sha')"
  tree="$(jq -n --arg base "$base_tree" --arg doc "$DOC_FILE" --arg db "$DOC_BLOB" \
      --arg sb "$SIG_BLOB" \
      '{base_tree: $base, tree: [
         {path: $doc, mode: "100644", type: "blob", sha: $db},
         {path: ($doc + ".sig"), mode: "100644", type: "blob", sha: $sb}]}' \
    | gh api -X POST "repos/$REPO/git/trees" --input - --jq '.sha')"
  commit="$(jq -n --arg msg "publish $DOC_FILE serial $SERIAL" --arg tree "$tree" \
      --arg parent "$head" '{message: $msg, tree: $tree, parents: [$parent]}' \
    | gh api -X POST "repos/$REPO/git/commits" --input - --jq '.sha')"
  if gh api -X PATCH "repos/$REPO/git/refs/heads/$BRANCH" -f "sha=$commit" -F force=false \
      --jq '.object.sha' >/dev/null 2>&1; then
    published=1
    break
  fi
  echo "  $BRANCH moved under us (attempt $attempt); rebuilding on the new head…" >&2
  sleep $((attempt * 2))
done
if [ "$published" -ne 1 ]; then
  echo "::error::could not fast-forward $BRANCH after 5 attempts; NOTHING was published" >&2
  exit 1
fi
echo
echo "Published. Verify what a user's app will see (raw is CDN-cached ~5 min):"
echo "  curl -sL https://raw.githubusercontent.com/$REPO/main/$DOC_FILE | head -c 200"
