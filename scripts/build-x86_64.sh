#!/bin/sh
#
# Resolve the latest Cura/Alpine/dependency versions, build the x86_64 image,
# and export a .tar.gz with the built artifacts.
#
# This is the local manual-test equivalent of the CI resolve+build steps for
# linux/amd64 only. It is POSIX shell and uses only busybox tools plus the
# docker client command (no gh, curl, git, python, jq, or bash).
#
# Usage:
#   ./scripts/build-x86_64.sh
#
# Optional environment:
#   DIST_DIR       Output directory (default: dist)
#   KEEP_IMAGE     Keep the local docker image when set to 1 (default: 0)
#   SKIP_SMOKE     Skip the offscreen smoke test when set to 1 (default: 0)

set -eu

DIST_DIR=${DIST_DIR:-dist}
KEEP_IMAGE=${KEEP_IMAGE:-0}
SKIP_SMOKE=${SKIP_SMOKE:-0}
PLATFORM=linux/amd64
ARCH=x86_64

log() {
  printf '%s\n' "$*" >&2
}

die() {
  log "error: $*"
  exit 1
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    die "missing command: $1"
  fi
}

require_cmd wget
require_cmd sha256sum
require_cmd tar
require_cmd sed
require_cmd awk
require_cmd sort
require_cmd docker

fetch() {
  wget -qO- "$1"
}

# Return the latest GitHub release tag name, or empty when there is none.
latest_release_tag() {
  # Scrape the releases/latest page to avoid the GitHub API.
  wget -qO- "https://github.com/$1/releases/latest" 2>/dev/null |
    grep -o 'releases/tag/[^"]*' |
    sed 's#releases/tag/##' |
    grep -v '[*]' |
    head -n 1 || :
}

# List refs/tags from the public git smart HTTP endpoint.
repo_refs() {
  wget -qO- "https://github.com/$1.git/info/refs?service=git-upload-pack" 2>/dev/null |
    tr '\000' '\n'
}

repo_head_sha() {
  repo_refs "$1" | sed -n 's/.*\([0-9a-f]\{40\}\) HEAD.*/\1/p' | head -n 1
}

repo_tag_exists() {
  repo_refs "$1" | grep -F -- "refs/tags/$2" >/dev/null 2>&1
}

repo_latest_tag() {
  repo_refs "$1" |
    grep 'refs/tags/' |
    sed 's/.*refs\/tags\///; s/\^{}//' |
    sed 's/[[:space:]].*//' |
    grep -v '^$' |
    sort -Vu |
    tail -n 1
}

# Print the version declared by conandata.yml at a ref.
conandata_version() {
  wget -qO- "https://raw.githubusercontent.com/Ultimaker/$1/$2/conandata.yml" 2>/dev/null |
    sed -n 's/^version:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}.*/\1/p' |
    head -n 1 || :
}

# Print the first "<name>/<version>" requirement from conandata.yml content.
requirement() {
  # $1 = name, $2 = conandata content
  printf '%s\n' "$2" |
    sed -n "$(
      cat <<EOF
s/.*"$1\/\([^"]*\)".*/\1/p
EOF
    )" |
    head -n 1 |
    sed 's/@.*//'
}

# Use the exact tag when it exists; otherwise the head commit SHA.
resolve_ref() {
  repo=$1
  version=$2
  if [ -n "$version" ] && repo_tag_exists "$repo" "$version"; then
    printf '%s' "$version"
    return
  fi
  ref=$(repo_head_sha "$repo")
  if [ -z "$ref" ]; then
    die "could not resolve $repo $version"
  fi
  printf '%s' "$ref"
}

check_conandata() {
  repo=$1
  ref=$2
  expected=$3
  if [ -z "$expected" ]; then
    return 0
  fi
  got=$(conandata_version "$repo" "$ref")
  if [ "$got" != "$expected" ]; then
    die "$repo at $ref declares '${got:-nothing}', expected '$expected'"
  fi
}

# Latest released tag, or newest git tag when it is newer than the release.
latest_source_ref() {
  repo=$1
  release=$(latest_release_tag "$repo")
  highest=$(repo_latest_tag "$repo")
  if [ -n "$release" -a "$release" != "null" ]; then
    if [ -n "$highest" -a "$highest" != "$release" ]; then
      newest=$(printf '%s\n%s\n' "$release" "$highest" | sort -V | tail -n 1)
      if [ "$newest" = "$highest" ]; then
        log "note: $repo latest release is $release; newest tag is $highest"
        printf '%s' "$highest"
        return
      fi
    fi
    printf '%s' "$release"
    return
  fi
  if [ -z "$highest" ]; then
    die "could not resolve latest release/tag for $repo"
  fi
  printf '%s' "$highest"
}

cleanup_tmp() {
  ec=$?
  rm -f "$main_index" "$community_index"
  exit "$ec"
}

resolve_versions() {
  log "==> Resolving latest Alpine stable release"
  alpine_yaml=$(fetch "https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/x86_64/latest-releases.yaml")
  ALPINE_VERSION=$(printf '%s\n' "$alpine_yaml" | sed -n 's/^[[:space:]]*version:[[:space:]]*//p' | head -n 1)
  ALPINE_BRANCH=$(printf '%s\n' "$alpine_yaml" | sed -n 's/^[[:space:]]*branch:[[:space:]]*//p' | head -n 1)
  if [ -z "$ALPINE_VERSION" ]; then
    die "could not resolve Alpine version"
  fi
  if [ -z "$ALPINE_BRANCH" ]; then
    die "could not resolve Alpine branch"
  fi
  ALPINE_IMAGE="alpine:${ALPINE_VERSION}"

  log "==> Hashing Alpine x86_64 package indexes"
  main_index=$(mktemp)
  community_index=$(mktemp)
  trap cleanup_tmp EXIT INT TERM
  fetch "https://dl-cdn.alpinelinux.org/alpine/${ALPINE_BRANCH}/main/x86_64/APKINDEX.tar.gz" > "$main_index"
  fetch "https://dl-cdn.alpinelinux.org/alpine/${ALPINE_BRANCH}/community/x86_64/APKINDEX.tar.gz" > "$community_index"
  APKINDEX_HASH=$(
    sha256sum "$main_index" "$community_index" |
      sed 's/ .*//' |
      tr -d '\n' |
      sha256sum |
      sed 's/ .*//' |
      cut -c1-7
  )

  log "==> Resolving latest Cura release"
  CURA_TAG=$(latest_release_tag "Ultimaker/Cura")
  if [ -z "$CURA_TAG" ]; then
    die "could not resolve Cura release tag"
  fi
  CURA_VERSION=${CURA_TAG#v}
  URANIUM_REF=$CURA_TAG
  CURAENGINE_REF=$CURA_TAG
  CURAENGINE_VERSION=$CURA_VERSION
  FDM_MATERIALS_REF=$CURA_TAG

  log "==> Reading Cura dependency graph"
  CURA_CONANDATA=$(fetch "https://raw.githubusercontent.com/Ultimaker/Cura/${CURA_TAG}/conandata.yml")
  URANIUM_CONANDATA=$(fetch "https://raw.githubusercontent.com/Ultimaker/Uranium/${CURA_TAG}/conandata.yml")
  CURAENGINE_CONANDATA=$(fetch "https://raw.githubusercontent.com/Ultimaker/CuraEngine/${CURA_TAG}/conandata.yml")

  CURAENGINE_DEP=$(requirement "curaengine" "$CURA_CONANDATA")
  URANIUM_DEP=$(requirement "uranium" "$CURA_CONANDATA")
  FDM_DEP=$(requirement "fdm_materials" "$CURA_CONANDATA")
  DULCIFICUM_DEP=$(requirement "dulcificum" "$CURA_CONANDATA")
  PYSAVITAR_DEP=$(requirement "pysavitar" "$CURA_CONANDATA")
  LIBARCUS_DEP=$(requirement "arcus" "$CURAENGINE_CONANDATA")
  CURAFORMULAE_DEP=$(requirement "cura-formulae-engine" "$CURAENGINE_CONANDATA")
  PYARCUS_DEP=$(requirement "pyarcus" "$URANIUM_CONANDATA")
  LIBUVULA_DEP=$(requirement "uvula" "$URANIUM_CONANDATA")
  PYNEST2D_DEP=$(requirement "pynest2d" "$URANIUM_CONANDATA")

  SCRIPTA_REF=$(
    printf '%s\n' "$CURAENGINE_CONANDATA" |
      sed -n 's/.*ultimaker-scripta"\].*revision:[[:space:]]*"\{0,1\}\([0-9a-f]*\)"\{0,1\}.*/\1/p' |
      head -n 1
  )

  CURAENGINE_DEP=${CURAENGINE_DEP:-$CURA_VERSION}
  URANIUM_DEP=${URANIUM_DEP:-$CURA_VERSION}
  FDM_DEP=${FDM_DEP:-$CURA_VERSION}
  DULCIFICUM_DEP=${DULCIFICUM_DEP:-$CURA_VERSION}
  LIBARCUS_DEP=${LIBARCUS_DEP:-$CURA_VERSION}
  PYSAVITAR_DEP=${PYSAVITAR_DEP:-$CURA_VERSION}
  CURAFORMULAE_DEP=${CURAFORMULAE_DEP:-$CURA_VERSION}
  PYARCUS_DEP=${PYARCUS_DEP:-$CURA_VERSION}
  LIBUVULA_DEP=${LIBUVULA_DEP:-$CURA_VERSION}
  PYNEST2D_DEP=${PYNEST2D_DEP:-$CURA_VERSION}
  if [ -z "$SCRIPTA_REF" ]; then
    SCRIPTA_REF=$(resolve_ref "Ultimaker/Scripta_public" "")
  fi

  check_conandata "CuraEngine" "$CURA_TAG" "$CURAENGINE_DEP"
  check_conandata "Uranium" "$CURA_TAG" "$URANIUM_DEP"
  check_conandata "fdm_materials" "$CURA_TAG" "$FDM_DEP"

  log "==> Resolving component source refs"
  LIBARCUS_REF=$(resolve_ref "Ultimaker/libArcus" "$LIBARCUS_DEP")
  LIBARCUS_VERSION=$LIBARCUS_DEP
  PYARCUS_REF=$(resolve_ref "Ultimaker/pyArcus" "$PYARCUS_DEP")
  PYSAVITAR_REF=$(resolve_ref "Ultimaker/pySavitar" "$PYSAVITAR_DEP")
  PYSAVITAR_VERSION=$PYSAVITAR_DEP
  LIBSAVITAR_REF=$(resolve_ref "Ultimaker/libSavitar" "$PYSAVITAR_DEP")
  LIBSAVITAR_VERSION=$PYSAVITAR_DEP
  DULCIFICUM_REF=$(resolve_ref "Ultimaker/synsepalum-dulcificum" "$DULCIFICUM_DEP")
  DULCIFICUM_VERSION=$DULCIFICUM_DEP
  PYNEST2D_REF=$(resolve_ref "Ultimaker/pynest2d" "$PYNEST2D_DEP")
  LIBNEST2D_REF=$(resolve_ref "Ultimaker/libnest2d" "$PYNEST2D_DEP")
  LIBUVULA_REF=$(resolve_ref "Ultimaker/libUvula" "$LIBUVULA_DEP")
  LIBUVULA_VERSION=$LIBUVULA_DEP
  CURAFORMULAE_REF=$(resolve_ref "Ultimaker/CuraFormulaeEngine" "$CURAFORMULAE_DEP")
  CURAFORMULAE_VERSION=$CURAFORMULAE_DEP

  log "==> Resolving non-UltiMaker source refs"
  ZEUS_REF=$(latest_source_ref "zeus-cpp/expected")
  LEXY_REF=$(latest_source_ref "foonathan/lexy")
  GEOMETRY_REF=$(latest_source_ref "mapbox/geometry.hpp")
  WAGYU_REF=$(latest_source_ref "mapbox/wagyu")
  CTRE_REF=$(latest_source_ref "hanickadot/compile-time-regular-expressions")
}

write_versions() {
  DEPS_HASH=$(
    printf '%s\n' \
      "$CURA_TAG" "$URANIUM_REF" "$CURAENGINE_REF" "$FDM_MATERIALS_REF" \
      "$LIBARCUS_REF" "$PYARCUS_REF" "$PYSAVITAR_REF" "$LIBSAVITAR_REF" \
      "$DULCIFICUM_REF" "$CTRE_REF" "$PYNEST2D_REF" "$LIBNEST2D_REF" \
      "$LIBUVULA_REF" "$CURAFORMULAE_REF" "$SCRIPTA_REF" "$ZEUS_REF" \
      "$LEXY_REF" "$GEOMETRY_REF" "$WAGYU_REF" |
      sha256sum |
      sed 's/ .*//' |
      cut -c1-7
  )

  BUILD_ID="${CURA_TAG}-${DEPS_HASH}-alpine-${ALPINE_VERSION}-${APKINDEX_HASH}"
  RELEASE_TAG="$BUILD_ID"
  TARBALL="cura-${BUILD_ID}-linux-${ARCH}.tar.gz"

  VERSIONS_ENV="CURA_TAG=$CURA_TAG
CURA_VERSION=$CURA_VERSION
URANIUM_REF=$URANIUM_REF
CURAENGINE_REF=$CURAENGINE_REF
CURAENGINE_VERSION=$CURAENGINE_VERSION
FDM_MATERIALS_REF=$FDM_MATERIALS_REF
LIBARCUS_REF=$LIBARCUS_REF
LIBARCUS_VERSION=$LIBARCUS_VERSION
PYARCUS_REF=$PYARCUS_REF
PYSAVITAR_REF=$PYSAVITAR_REF
PYSAVITAR_VERSION=$PYSAVITAR_VERSION
LIBSAVITAR_REF=$LIBSAVITAR_REF
LIBSAVITAR_VERSION=$LIBSAVITAR_VERSION
DULCIFICUM_REF=$DULCIFICUM_REF
DULCIFICUM_VERSION=$DULCIFICUM_VERSION
CTRE_REF=$CTRE_REF
PYNEST2D_REF=$PYNEST2D_REF
LIBNEST2D_REF=$LIBNEST2D_REF
LIBUVULA_REF=$LIBUVULA_REF
LIBUVULA_VERSION=$LIBUVULA_VERSION
CURAFORMULAE_REF=$CURAFORMULAE_REF
CURAFORMULAE_VERSION=$CURAFORMULAE_VERSION
SCRIPTA_REF=$SCRIPTA_REF
ZEUS_REF=$ZEUS_REF
LEXY_REF=$LEXY_REF
GEOMETRY_REF=$GEOMETRY_REF
WAGYU_REF=$WAGYU_REF
ALPINE_VERSION=$ALPINE_VERSION
ALPINE_BRANCH=$ALPINE_BRANCH
ALPINE_IMAGE=$ALPINE_IMAGE
APKINDEX_HASH=$APKINDEX_HASH
DEPS_HASH=$DEPS_HASH
BUILD_ID=$BUILD_ID
RELEASE_TAG=$RELEASE_TAG"

  log "==> Resolved versions"
  log "$VERSIONS_ENV"
  log "    BUILD_ID=$BUILD_ID"
  log "    TARBALL=$TARBALL"
}

build_image() {
  image="cura-alpine:${BUILD_ID}-${ARCH}"
  log "==> Building $image for $PLATFORM"

  # The classic builder works with a plain docker client (no buildx plugin).
  # --pull refreshes the base Alpine image when a newer one is available.
  DOCKER_BUILDKIT=${DOCKER_BUILDKIT:-0} docker build \
    --pull \
    --platform "$PLATFORM" \
    --build-arg "ALPINE_IMAGE=$ALPINE_IMAGE" \
    --build-arg "CURA_REF=$CURA_TAG" \
    --build-arg "CURA_VERSION=$CURA_VERSION" \
    --build-arg "URANIUM_REF=$URANIUM_REF" \
    --build-arg "CURAENGINE_REF=$CURAENGINE_REF" \
    --build-arg "CURAENGINE_VERSION=$CURAENGINE_VERSION" \
    --build-arg "FDM_MATERIALS_REF=$FDM_MATERIALS_REF" \
    --build-arg "LIBARCUS_REF=$LIBARCUS_REF" \
    --build-arg "LIBARCUS_VERSION=$LIBARCUS_VERSION" \
    --build-arg "PYARCUS_REF=$PYARCUS_REF" \
    --build-arg "PYSAVITAR_REF=$PYSAVITAR_REF" \
    --build-arg "PYSAVITAR_VERSION=$PYSAVITAR_VERSION" \
    --build-arg "LIBSAVITAR_REF=$LIBSAVITAR_REF" \
    --build-arg "LIBSAVITAR_VERSION=$LIBSAVITAR_VERSION" \
    --build-arg "DULCIFICUM_REF=$DULCIFICUM_REF" \
    --build-arg "DULCIFICUM_VERSION=$DULCIFICUM_VERSION" \
    --build-arg "CTRE_REF=$CTRE_REF" \
    --build-arg "PYNEST2D_REF=$PYNEST2D_REF" \
    --build-arg "LIBNEST2D_REF=$LIBNEST2D_REF" \
    --build-arg "LIBUVULA_REF=$LIBUVULA_REF" \
    --build-arg "LIBUVULA_VERSION=$LIBUVULA_VERSION" \
    --build-arg "CURAFORMULAE_REF=$CURAFORMULAE_REF" \
    --build-arg "CURAFORMULAE_VERSION=$CURAFORMULAE_VERSION" \
    --build-arg "SCRIPTA_REF=$SCRIPTA_REF" \
    --build-arg "ZEUS_REF=$ZEUS_REF" \
    --build-arg "LEXY_REF=$LEXY_REF" \
    --build-arg "GEOMETRY_REF=$GEOMETRY_REF" \
    --build-arg "WAGYU_REF=$WAGYU_REF" \
    -t "$image" \
    .
}

export_tarball() {
  image="cura-alpine:${BUILD_ID}-${ARCH}"
  container="cura-export-${BUILD_ID}-${ARCH}-$$"
  mkdir -p "$DIST_DIR"
  tarball="$DIST_DIR/$TARBALL"

  log "==> Exporting $tarball"

  docker rm -f "$container" >/dev/null 2>&1 || :

  # Allowlisted export: only build outputs and license texts, matching the
  # release pipeline (scripts/build-release.sh).
  export_script="$(
    cat <<'EOS'
set -eu
cd /

sitelib=$(python3 -c 'import sysconfig; print(sysconfig.get_path("platlib"))')
sitelib=${sitelib#/}

required="
usr/bin/cura
usr/bin/CuraEngine
usr/lib/cura
usr/lib/uranium
usr/share/cura
usr/share/uranium
usr/share/locale
usr/share/licenses/cura-alpine
${sitelib}/UM
${sitelib}/cura
${sitelib}/pyArcus.so
${sitelib}/pyArcus.pyi
${sitelib}/stl
${sitelib}/trimesh
${sitelib}/python_utils
${sitelib}/typing_extensions.py
"

list=/tmp/export-list
: > "$list"

while IFS= read -r f; do
  if [ -z "$f" ]; then
    continue
  fi
  if [ ! -e "$f" ]; then
    printf 'missing required export path: %s\n' "$f" >&2
    exit 1
  fi
  printf '%s\n' "$f" >> "$list"
done <<EOF
$required
EOF

# Optional paths: expand each glob with literal patterns (no word splitting).
set -- usr/lib/libArcus.so*
for f in "$@"; do
  if [ -e "$f" ]; then
    printf '%s\n' "$f" >> "$list"
  fi
done

set -- usr/lib/libcura-formulae-engine.so*
for f in "$@"; do
  if [ -e "$f" ]; then
    printf '%s\n' "$f" >> "$list"
  fi
done

set -- usr/lib/libSavitar.so*
for f in "$@"; do
  if [ -e "$f" ]; then
    printf '%s\n' "$f" >> "$list"
  fi
done

set -- "${sitelib}/pynest2d"*
for f in "$@"; do
  if [ -e "$f" ]; then
    printf '%s\n' "$f" >> "$list"
  fi
done

set -- "${sitelib}/pyUvula"*
for f in "$@"; do
  if [ -e "$f" ]; then
    printf '%s\n' "$f" >> "$list"
  fi
done

set -- "${sitelib}/pySavitar"*
for f in "$@"; do
  if [ -e "$f" ]; then
    printf '%s\n' "$f" >> "$list"
  fi
done

set -- "${sitelib}/pyDulcificum"*
for f in "$@"; do
  if [ -e "$f" ]; then
    printf '%s\n' "$f" >> "$list"
  fi
done

set -- "${sitelib}/numpy_stl"*
for f in "$@"; do
  if [ -e "$f" ]; then
    printf '%s\n' "$f" >> "$list"
  fi
done

tar czf /tmp/artifacts.tar.gz -T "$list"
EOS
  )"

  docker create \
    --name "$container" \
    --user 0 \
    --platform "$PLATFORM" \
    --entrypoint /bin/sh \
    "$image" \
    -c "$export_script" >/dev/null
  docker start "$container" >/dev/null
  status=$(docker wait "$container")
  if [ "$status" != "0" ]; then
    docker logs "$container" >&2 || :
    docker rm -f "$container" >/dev/null 2>&1 || :
    die "export container failed with status $status"
  fi
  docker cp "$container:/tmp/artifacts.tar.gz" "$tarball"
  docker rm -f "$container" >/dev/null

  sha256sum "$tarball" > "${tarball}.sha256"
  log "==> Wrote $tarball"
  log "==> Wrote ${tarball}.sha256"
}

smoke_test() {
  image="cura-alpine:${BUILD_ID}-${ARCH}"
  container="cura-smoke-${BUILD_ID}-${ARCH}-$$"

  log "==> Smoke test ($image)"
  docker rm -f "$container" >/dev/null 2>&1 || :
  docker run \
    -d \
    --platform "$PLATFORM" \
    --name "$container" \
    -e QT_QPA_PLATFORM=offscreen \
    "$image" >/dev/null

  sleep 45

  running=$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null || :)
  logs=$(docker logs "$container" 2>&1 || :)

  docker rm -f "$container" >/dev/null 2>&1 || :

  if [ "$running" != "true" ]; then
    printf '%s\n' "$logs" >&2
    die "smoke test failed: container is not running"
  fi
  if printf '%s\n' "$logs" | grep -q 'Traceback'; then
    printf '%s\n' "$logs" >&2
    die "smoke test failed: traceback found in logs"
  fi

  log "==> Smoke test passed"
}

cleanup() {
  image="cura-alpine:${BUILD_ID}-${ARCH}"
  if [ "$KEEP_IMAGE" = "1" ]; then
    log "==> Keeping image $image"
  else
    docker image rm -f "$image" >/dev/null 2>&1 || :
    log "==> Removed image $image"
  fi
}

main() {
  script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
  repo_dir=$(CDPATH='' cd -- "$script_dir/.." && pwd)
  cd "$repo_dir"

  resolve_versions
  write_versions
  build_image
  export_tarball

  if [ "$SKIP_SMOKE" = "1" ]; then
    log "==> Skipping smoke test"
  else
    smoke_test
  fi

  cleanup

  log ""
  log "Done."
  log "Artifact: $DIST_DIR/$TARBALL"
}

main "$@"
