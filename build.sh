#!/bin/sh
# hermes-docker-testbed — build script
# Usage: ./build.sh [resolve-hermes-release|base|testbed|all]   (default: all)
#   base    — rebuild the fork image (loki/hermes-testbed:base) from Dockerfile.base
#   testbed — rebuild the testbed layer (loki/hermes-testbed:testbed)
# Idempotent: assets are fetched once into assets/ and checksum-verified.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
# Hermes is cloned from the fork URL into .cache/ (gitignored) and built only
# at a patched, annotated `v*-atm` release tag. Never build a floating branch.
FORK_URL=https://github.com/randlee/hermes-agent.git
HERMES_REF="${HERMES_REF:-}"
FORK_WT="$HERE/.cache/hermes-agent"
HERMES_RELEASE_FILE="$HERE/.cache/hermes-release.txt"
# (wheelhouse retired 2026-09-04 — wheels via WHEELS_DIR only)

# ── Platform switch (AR: #1097 ships a native aarch64 tarball from 1.4.6 on) ──
# TESTBED_PLATFORM defaults to the host arch (arm64 on Apple Silicon, amd64 on Intel);
# TESTBED_PLATFORM=arm64 (native arm64; requires the aarch64 atm tarball —
#   provided by the prerelease dispatch via ATM_TARBALL)
# Default = host architecture (Apple Silicon -> arm64, Intel -> amd64); override only for a cross-arch run.
TESTBED_PLATFORM="${TESTBED_PLATFORM:-$(if [ "$(uname -m)" = arm64 ] || [ "$(uname -m)" = aarch64 ]; then echo arm64; else echo amd64; fi)}"
case "$TESTBED_PLATFORM" in
  amd64) ATM_ARCH=x86_64; GRAFT_WHL_ARCH=manylinux_2_17_x86_64; DOCKER_PLAT=linux/amd64 ;;
  arm64) ATM_ARCH=aarch64; GRAFT_WHL_ARCH=manylinux_2_17_aarch64; DOCKER_PLAT=linux/arm64 ;;
  *) echo "FATAL: TESTBED_PLATFORM must be amd64 or arm64"; exit 1 ;;
esac

ATM_VERSION=${ATM_VERSION_OVERRIDE:-1.4.3}
ATM_ARCHIVE="atm_${ATM_VERSION}_${ATM_ARCH}-unknown-linux-gnu.tar.gz"
ATM_REPO=randlee/atm-core
HERDR_VERSION=v0.8.2
HERDR_ARCHIVE="herdr-linux-${ATM_ARCH}"
HERDR_REPO=herdrdev/herdr
# v0.8.2 release sha256 prefixes (verified): x86_64=976150a1, aarch64=f5561065
case "$ATM_ARCH" in
  x86_64)  HERDR_SHA256_PREFIX=976150a1 ;;
  aarch64) HERDR_SHA256_PREFIX=f5561065 ;;
esac
# Wheelhouse retired 2026-09-04 (host is on hermes-atm >=1.4.11, never revert):
# no default wheel anymore — WHEELS_DIR (prerelease CI artifact) is mandatory.
HERMES_ATM_WHEEL=""
ATM_GRAFT_WHEEL=""
# (TestPyPI graft fallback retired with the wheelhouse — WHEELS_DIR supplies both)

# ── Pre-release override contract (fenix@atm-dev AR integration, 2026-08-28) ──
# ATM_TARBALL=<path>   — use a pre-release atm linux-x86_64 tarball (e.g. the
#                        1.4.5 prerelease-archive CI artifact) instead of the
#                        pinned GitHub release. Checksum recorded in results.
# WHEELS_DIR=<path>    — take hermes_atm/atm_graft wheels from this directory
#                        (the hermes-atm-wheels-linux-x86_64 CI artifact)
#                        instead of the pinned defaults.
# The Dockerfile receives the effective filenames as build args.

TARGET="${1:-all}"

release_error() {
  echo "FATAL: $*" >&2
  exit 1
}

release_tags() {
  git ls-remote --tags "$FORK_URL" 'v*-atm^{}' 2>/dev/null |
    awk '{ tag = $2; sub("^refs/tags/", "", tag); sub("\\^\\{\\}$", "", tag); print tag "\t" $1 }'
}

resolve_hermes_release() {
  release_tags="$(release_tags)"
  [ -n "$release_tags" ] || release_error "no patched Hermes release: publish release/vX-atm + annotated tag vX-atm on randlee/hermes-agent (loki@hermes)"

  if [ -n "$HERMES_REF" ]; then
    case "$HERMES_REF" in
      v*-atm) HERMES_TAG="$HERMES_REF" ;;
      *) release_error "HERMES_REF must name an existing v*-atm release tag" ;;
    esac
  else
    # Era-ranked pick: upstream switched tag schemes on 2026-10-08 (date-style
    # v2026.9.24 aliased to semver v0.21.5; releases since are v0.x). Plain
    # `sort -V` ranks v2026.9.24-atm above v0.22.2-atm forever — same bug class
    # as hermes-ops grecon-4uz. Era 0 = date-style (major >= 1000), era 1 =
    # semver; within an era, numeric per component.
    HERMES_TAG="$(printf '%s\n' "$release_tags" | awk -F'\t' '{
        ver = $1; sub(/^v/, "", ver); sub(/-atm$/, "", ver);
        n = split(ver, p, ".");
        era = (p[1] + 0 >= 1000) ? 0 : 1;
        printf "%d %06d %06d %06d %06d\t%s\n", era, p[1] + 0, p[2] + 0, p[3] + 0, (n >= 4 ? p[4] + 0 : 0), $1
      }' | sort | tail -1 | cut -f2)"
  fi

  # Upstream-freshness guard (Rand 2026-12-04): the colima test validates a fresh
  # install of the latest upstream release, so the fork must not lag it. Compare
  # the selected fork base to upstream's latest release tag; fail loud if behind.
  # Era-aware rank (date-style v2026.x < semver v0.x; plain sort -V mis-ranks them).
  # Upstream unreachable -> labelled stderr warning, carry on. Never fail silently.
  vrank() { printf '%s' "$1" | awk '{v=$0;sub(/^v/,"",v);sub(/-atm$/,"",v);n=split(v,p,".");printf "%d%04d%04d%04d%04d",(p[1]+0>=1000)?0:1,p[1]+0,p[2]+0,p[3]+0,(n>=4?p[4]+0:0)}'; }
  upstream_latest="$(gh api repos/NousResearch/hermes-agent/releases/latest -q .tag_name 2>/dev/null || true)"
  if [ -z "$upstream_latest" ]; then
    echo "WARN: upstream NousResearch/hermes-agent latest release unreachable — fork-freshness check SKIPPED (labelled, not silent)" >&2
  elif [ "$(vrank "${HERMES_TAG%-atm}")" -lt "$(vrank "$upstream_latest")" ]; then
    release_error "fork behind upstream: colima would test $HERMES_TAG but upstream latest is $upstream_latest. Fix: cut ${upstream_latest}-atm on randlee/hermes-agent (loki@hermes)."
  fi

  HERMES_SHA="$(printf '%s\n' "$release_tags" | awk -F '\t' -v tag="$HERMES_TAG" '$1 == tag { print $2; exit }')"
  [ -n "$HERMES_SHA" ] || release_error "HERMES_REF must name an existing v*-atm release tag"
  prepare_hermes_checkout
}

write_hermes_release() {
  mkdir -p "$HERE/.cache"
  {
    printf 'tag=%s\n' "$HERMES_TAG"
    printf 'sha=%s\n' "$HERMES_SHA"
    printf 'version=%s\n' "$HERMES_VERSION"
  } > "$HERMES_RELEASE_FILE"
}

prepare_hermes_checkout() {
  mkdir -p "$HERE/.cache"
  if [ ! -d "$FORK_WT/.git" ]; then
    git clone --quiet --filter=blob:none "$FORK_URL" "$FORK_WT"
  fi
  git -C "$FORK_WT" fetch --quiet origin "refs/tags/$HERMES_TAG:refs/tags/$HERMES_TAG"
  PEELED_SHA="$(git -C "$FORK_WT" rev-parse "refs/tags/$HERMES_TAG^{}")"
  [ "$PEELED_SHA" = "$HERMES_SHA" ] || release_error "resolved Hermes tag did not peel to the remote commit"
  git -C "$FORK_WT" checkout --quiet --detach "$HERMES_SHA"
  HERMES_VERSION="$(git -C "$FORK_WT" show "$HERMES_SHA:pyproject.toml" | sed -n 's/^version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
  [ -n "$HERMES_VERSION" ] || release_error "hermes-agent version missing from pyproject.toml at $HERMES_TAG"
  write_hermes_release
}

fetch_assets() {
  mkdir -p "$HERE/assets"
  cd "$HERE/assets"

  if [ -n "${ATM_TARBALL:-}" ]; then
    [ -f "$ATM_TARBALL" ] || { echo "FATAL: ATM_TARBALL not found: $ATM_TARBALL"; exit 1; }
    # Keep the SOURCE basename (it carries the real version) — the testbed
    # glob only requires atm_*_${ATM_ARCH}-unknown-linux-gnu.tar.gz.
    ATM_ARCHIVE="$(basename "$ATM_TARBALL")"
    echo "$ATM_ARCHIVE" | grep -q "_${ATM_ARCH}-unknown-linux-gnu.tar.gz" || \
      { echo "FATAL: ATM_TARBALL name does not match atm_*_${ATM_ARCH}-unknown-linux-gnu.tar.gz"; exit 1; }
    cp -f "$ATM_TARBALL" "$ATM_ARCHIVE"
    # Purge stale tarballs so no glob can ever pick the wrong version
    # (2026-09-07: 1.4.3 leftovers shadowed the 1.5.3 override).
    find . -maxdepth 1 -name "atm_*_${ATM_ARCH}-unknown-linux-gnu.tar.gz" ! -name "$ATM_ARCHIVE" -delete
    ATM_VERSION=$(echo "$ATM_ARCHIVE" | sed "s/atm_\\(.*\\)_${ATM_ARCH}.*/\\1/")
    echo "atm tarball override: $ATM_TARBALL (sha256 $(shasum -a 256 "$ATM_ARCHIVE" | cut -d' ' -f1))"
  else
    # --clobber: assets/checksums.txt may already exist (committed or from a
    # prior run) while the tarball is absent; without --clobber gh refuses to
    # overwrite checksums.txt and the base/integration build dies before it
    # starts (hit live 2026-12-03, v0.23.6-atm colima run). Re-fetch both fresh
    # so the checksums always match the downloaded tarball.
    [ -f "$ATM_ARCHIVE" ] || gh release download "v$ATM_VERSION" --repo "$ATM_REPO" \
      --pattern "$ATM_ARCHIVE" --pattern checksums.txt --dir . --clobber
    grep "linux-gnu" checksums.txt | shasum -a 256 -c - || exit 1
  fi

  if [ -n "${WHEELS_DIR:-}" ]; then
    [ -d "$WHEELS_DIR" ] || { echo "FATAL: WHEELS_DIR not found: $WHEELS_DIR"; exit 1; }
    rm -f hermes_atm-*.whl atm_graft-*.whl
    cp -f "$WHEELS_DIR"/hermes_atm-*.whl "$WHEELS_DIR"/atm_graft-*.whl .
    HERMES_ATM_WHEEL="$(basename "$(ls hermes_atm-*.whl | head -1)")"
    ATM_GRAFT_WHEEL="$(basename "$(ls atm_graft-*.whl | head -1)")"
    echo "wheels override: $HERMES_ATM_WHEEL, $ATM_GRAFT_WHEEL"
  else
    echo "FATAL: no wheels source. The wheelhouse default was retired 2026-09-04"
    echo "  (host hermes-atm is >=1.4.11; never revert). Provide WHEELS_DIR=<dir>"
    echo "  containing the prerelease CI hermes_atm/atm_graft wheels."
    exit 1
  fi

  if [ ! -f "$HERDR_ARCHIVE" ]; then
    gh release download "$HERDR_VERSION" --repo "$HERDR_REPO" --pattern "$HERDR_ARCHIVE" --dir .
  fi
  shasum -a 256 "$HERDR_ARCHIVE" | grep -q "$HERDR_SHA256_PREFIX" || { echo "herdr checksum mismatch"; exit 1; }

  # Provenance record for AR evidence (uniform `name=<file> sha256=...` lines;
  # parsed by testbed/result.py into the result JSON's provenance block)
  {
    echo "atm_tarball=$ATM_ARCHIVE sha256=$(shasum -a 256 "$ATM_ARCHIVE" | cut -d' ' -f1)"
    for w in hermes_atm-*.whl atm_graft-*.whl; do
      echo "name=$w sha256=$(shasum -a 256 "$w" | cut -d' ' -f1)"
    done
  } > asset-provenance.txt

  echo "assets OK: $(ls | tr '\n' ' ')"
}

build_base() {
  echo "== building loki/hermes-testbed:base (fork image, --extra matrix dropped) =="
  [ -n "${HERMES_TAG:-}" ] || resolve_hermes_release
  # The resolver checked out this tag's peeled commit; never build a mutable
  # branch or another local checkout.
  echo "$HERMES_SHA" > "$HERE/.cache/hermes-sha"
  write_hermes_release
  echo "base context: $HERMES_TAG @ $HERMES_SHA (hermes-agent $HERMES_VERSION)"
  grep -c "inject_internal_message" "$FORK_WT/gateway/run.py" >/dev/null || \
    { echo "FATAL: ATM patch (inject_internal_message) missing at $HERMES_TAG"; exit 1; }
  # Frontend build era (GH issue #20): upstream v0.22.1+ replaced
  # `npm run build` (tsc+vite) with the scripts/build/*.mjs monorepo
  # assembler. Detect by the assembler's own entry script existing in the
  # checked-out tag — file presence, never version-string parsing.
  if [ -f "$FORK_WT/scripts/build/node-deps.mjs" ]; then
    FRONTEND_ERA=assembler
  else
    FRONTEND_ERA=legacy
  fi
  echo "frontend era: $FRONTEND_ERA"
  # Package-manager era: upstream switched the JS workspaces npm→pnpm at
  # v0.23.1 (7062229090). Detect by the lockfile the checked-out tag actually
  # ships — file presence, never version-string parsing (same rule as the
  # frontend era). pnpm tags have pnpm-lock.yaml and NO package-lock.json;
  # Dockerfile.base's early manifest copy + install branches on this.
  if [ -f "$FORK_WT/pnpm-lock.yaml" ]; then
    PKG_MANAGER=pnpm
  else
    PKG_MANAGER=npm
  fi
  echo "package manager: $PKG_MANAGER"
  DOCKER_BUILDKIT=1 docker buildx build --platform "$DOCKER_PLAT" --load \
    --build-arg HERMES_GIT_SHA="$HERMES_SHA" \
    --build-arg HERMES_GIT_TAG="$HERMES_TAG" \
    --build-arg HERMES_AGENT_VERSION="$HERMES_VERSION" \
    --build-arg FRONTEND_ERA="$FRONTEND_ERA" \
    --build-arg PKG_MANAGER="$PKG_MANAGER" \
    -t loki/hermes-testbed:base -f "$HERE/Dockerfile.base" "$FORK_WT"
  echo "== base build done: $HERMES_TAG @ $HERMES_SHA (hermes-agent $HERMES_VERSION) stamped in image =="
}

build_testbed() {
  echo "== building loki/hermes-testbed:testbed =="
  cd "$HERE"
  cd assets
  # EXACT artifact pinning (2026-09-07, v1.5.3 run): the old
  # `ls atm_* | head -1` glob picks alphabetically — stale 1.4.3 assets
  # shadowed the 1.5.3 override and the image silently shipped the wrong
  # binary. When overrides are set, use exactly those files; verify presence.
  if [ -n "${ATM_TARBALL:-}" ]; then
    ATM_TARBALL_NAME="$(basename "$ATM_TARBALL")"
    [ -f "$ATM_TARBALL_NAME" ] || { echo "FATAL: override tarball $ATM_TARBALL_NAME missing from assets/"; exit 1; }
  else
    ATM_TARBALL_NAME="$(ls atm_*_${ATM_ARCH}-unknown-linux-gnu.tar.gz | head -1)"
  fi
  if [ -n "${WHEELS_DIR:-}" ]; then
    HERMES_ATM_NAME="$(basename "$(ls "$WHEELS_DIR"/hermes_atm-*.whl | head -1)")"
    ATM_GRAFT_NAME="$(basename "$(ls "$WHEELS_DIR"/atm_graft-*.whl | head -1)")"
    [ -f "$HERMES_ATM_NAME" ] && [ -f "$ATM_GRAFT_NAME" ] || \
      { echo "FATAL: WHEELS_DIR wheels ($HERMES_ATM_NAME / $ATM_GRAFT_NAME) missing from assets/"; exit 1; }
  else
    HERMES_ATM_NAME="$(ls hermes_atm-*.whl | head -1)"
    ATM_GRAFT_NAME="$(ls atm_graft-*.whl | head -1)"
  fi
  cd "$HERE"
  echo "testbed artifacts: $ATM_TARBALL_NAME / $HERMES_ATM_NAME / $ATM_GRAFT_NAME"
  DOCKER_BUILDKIT=1 docker buildx build --platform "$DOCKER_PLAT" --load \
    --build-arg ATM_TARBALL="$ATM_TARBALL_NAME" \
    --build-arg HERDR_BIN="$HERDR_ARCHIVE" \
    --build-arg HERMES_ATM_WHEEL="$HERMES_ATM_NAME" \
    --build-arg ATM_GRAFT_WHEEL="$ATM_GRAFT_NAME" \
    -t loki/hermes-testbed:testbed .
}

case "$TARGET" in
  resolve-hermes-release)
    resolve_hermes_release
    printf 'tag=%s\nsha=%s\nversion=%s\n' "$HERMES_TAG" "$HERMES_SHA" "$HERMES_VERSION"
    ;;
  base|testbed|all)
    resolve_hermes_release
    echo "platform: $TESTBED_PLATFORM ($DOCKER_PLAT)"
    docker context show >/dev/null 2>&1 || { echo "docker not reachable (colima start?)"; exit 1; }
    fetch_assets
    case "$TARGET" in
      base) build_base ;;
      testbed) build_testbed ;;
      all) build_base; build_testbed ;;
    esac
    ;;
  *) echo "usage: $0 [resolve-hermes-release|base|testbed|all]"; exit 1 ;;
esac
case "$TARGET" in
  base|testbed|all)
    echo "== build done: $(docker images --format '{{.Repository}}:{{.Tag}} {{.Size}}' | grep hermes-testbed) =="
    ;;
esac
