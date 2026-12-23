#!/usr/bin/env bash
# publish-server-release.sh — ships the checked VorPilot Server image layouts
# and Helm charts. Runs in the release job after the images and charts were
# built and checked (prepare-release.sh), with the job token logged in to the
# registry for regctl and helm and an OIDC token available for keyless signing.
#
# Nothing is rebuilt, so the registry digest is the digest that was checked.
# Per image:
#   1. refuse unless publishable (release_checks.py check-publishable): a
#      release tag, layouts unchanged since they were recorded;
#   2. tags are immutable: same digest already there → skip the copy (a re-run
#      after a failed signature), another digest → refuse. Only a registry
#      answer of "no such tag" counts as absent; any other error stops the run
#      instead of risking an overwrite;
#   3. copy with regctl and re-read the remote digest;
#   4. sign the digest keyless (--recursive: the index and every platform
#      manifest), then verify it against this workflow's identity;
#   5. move `latest` to this version unless a newer version already holds it —
#      latest never moves back.
# Then per chart (<dir>/charts/<chart>-<tag>.tgz, verify-server-charts.sh):
#   1. the same immutability: a chart tag already there must hold this very
#      package (its layer is the package's sha256), otherwise refuse;
#   2. helm push to oci://<registry>/charts, re-read the remote digest;
#   3. sign keyless and verify, as for the images.
# Charts have no `latest`: Helm resolves the newest version itself.
# Every write to the registry (copy, push, signature) is tried up to three times:
# GHCR refuses one now and then, and each is safe to repeat.
# Writes images.txt (these images, the charts and the third-party images, by
# digest) and digests.env (SCOUT_DIGEST=…, FRONTEND_DIGEST=…,
# SERVER_CHART_DIGEST=…, AGENT_CHART_DIGEST=…, RBAC_BOOTSTRAP_CHART_DIGEST=…,
# CRDS_CHART_DIGEST=…) for attestation.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CHECKS="$SCRIPT_DIR/release_checks.py"
OIDC_ISSUER="https://token.actions.githubusercontent.com"
CHARTS=(vorpilot-server vorpilot-agent vorpilot-rbac-bootstrap vorpilot-crds)

usage() {
  echo "Usage: publish-server-release.sh --dir DIR --tag TAG --registry HOST/NAMESPACE --identity URL"
}

die() { echo "error: $*" >&2; exit 2; }

DIR="" TAG="" REGISTRY="" IDENTITY=""
while [ "$#" -gt 0 ]; do
  case "$1" in -h|--help) usage; exit 0 ;; esac
  [ "$#" -ge 2 ] || { usage >&2; die "missing value for $1"; }
  case "$1" in
    --dir) DIR="$2" ;;
    --tag) TAG="$2" ;;
    --registry) REGISTRY="$2" ;;
    --identity) IDENTITY="$2" ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
  shift 2
done
for required in DIR TAG REGISTRY IDENTITY; do
  [ -n "${!required}" ] || { usage >&2; die "missing --$(echo "$required" | tr 'A-Z' 'a-z')"; }
done
for tool in regctl cosign helm python3; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool not found"
done

ROWS="$(python3 "$CHECKS" check-publishable --dir "$DIR" --tag "$TAG")" || exit 1
[ -f "$DIR/third-party-images.txt" ] || die "$DIR/third-party-images.txt missing"
# Every chart is checked for presence before the first image is pushed.
for chart in "${CHARTS[@]}"; do
  [ -f "$DIR/charts/$chart-$TAG.tgz" ] || die "$DIR/charts/$chart-$TAG.tgz missing — run verify-server-charts.sh first"
done
CHANNEL="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["channel"])' "$DIR/release.json")"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vorpilot-publish.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT INT TERM

rc() { regctl --verbosity error "$@"; }

# GHCR now and then refuses a write it should take: "unknown blob" for a layer
# it was just sent, or a tag on a manifest it "does not find" right after the
# push. Every write here is safe to repeat (the same bytes give the same digest;
# a signature that did land is only joined by a second one), so it is tried
# again, at most three times; the read-back after it still decides.
# RETRY_PAUSE (seconds, default 20) grows with each attempt.
retry() {
  local attempt
  for attempt in 1 2 3; do
    "$@" && return 0
    [ "$attempt" -lt 3 ] || { echo "   ✗ $1 ${2:-} failed three times" >&2; return 1; }
    echo "   ! $1 ${2:-} failed (attempt $attempt of 3), trying again" >&2
    sleep $((attempt * ${RETRY_PAUSE:-20}))
  done
}

# Prints the digest, or nothing when the registry says the tag does not exist.
# Runs in a command substitution, where die only ends the subshell — every
# caller must `|| exit` on it, or an unclear answer would read as "absent".
# stdout and stderr stay apart: only stdout is a digest.
remote_digest() {
  local output error
  if output="$(rc image digest "$1" 2>"$TMP_ROOT/digest.err")"; then
    printf '%s\n' "$output"
    return 0
  fi
  error="$(cat "$TMP_ROOT/digest.err")"
  case "$error" in
    *"not found"*|*"manifest unknown"*|*MANIFEST_UNKNOWN*|*"name unknown"*|*NAME_UNKNOWN*) return 0 ;;
  esac
  die "cannot tell whether $1 exists, refusing to push: $error"
}

cosign_verify() {
  cosign verify --certificate-identity "$IDENTITY" --certificate-oidc-issuer "$OIDC_ISSUER" \
    "$1" >"$TMP_ROOT/verify.out" 2>&1
}

# Version recorded on whatever `latest` holds now (index annotation), or nothing
# when there is no `latest` yet. Same contract as remote_digest: an unclear
# answer stops the run — guessing "unset" could move latest backwards.
latest_version() {
  local held version
  held="$(remote_digest "$1")" || return 2
  [ -n "$held" ] || return 0
  version="$(rc manifest get "$1" --format '{{index .Annotations "org.opencontainers.image.version"}}')" || return 2
  case "$version" in
    [0-9]*.[0-9]*.[0-9]*) printf '%s\n' "$version" ;;
    *) echo "error: $1 carries no readable version annotation (${version:-empty}); move latest by hand" >&2; return 2 ;;
  esac
}

: >"$TMP_ROOT/images.txt"
: >"$TMP_ROOT/digests.env"
while read -r component name digest; do
  reference="$REGISTRY/$name:$TAG"
  pinned="$REGISTRY/$name@$digest"
  existing="$(remote_digest "$reference")" || exit 2
  if [ "$existing" = "$digest" ]; then
    echo "   = $reference already holds $digest"
  elif [ -n "$existing" ]; then
    die "$reference already holds $existing, this build is $digest — a published version is never overwritten"
  else
    retry rc image copy "ocidir://$DIR/$component:$TAG" "$reference" </dev/null >/dev/null
    copied="$(remote_digest "$reference")" || exit 2
    [ "$copied" = "$digest" ] || die "$reference reads back as ${copied:-nothing}, expected $digest"
    echo "   ↑ $reference  $digest"
  fi

  if cosign_verify "$pinned" </dev/null; then
    echo "   = $pinned already signed by this workflow"
  else
    retry cosign sign --yes --recursive "$pinned" </dev/null
    cosign_verify "$pinned" </dev/null || { cat "$TMP_ROOT/verify.out" >&2; die "signature on $pinned does not verify"; }
    echo "   ✓ $pinned signed and verified"
  fi

  # check-publishable admits only release tags, so this always holds; kept so a channel
  # added later cannot move latest by accident.
  if [ "$CHANNEL" = release ]; then
    current="$(latest_version "$REGISTRY/$name:latest")" || exit 2
    newest="$(printf '%s\n%s\n' "$current" "$TAG" | sed '/^$/d' | sort -V | tail -1)"
    if [ "$newest" = "$TAG" ] && [ "$current" != "$TAG" ]; then
      retry rc image copy "$pinned" "$REGISTRY/$name:latest" </dev/null >/dev/null
      echo "   → $REGISTRY/$name:latest now $TAG (was ${current:-unset})"
    else
      echo "   = $REGISTRY/$name:latest stays ${current} (not older than $TAG)"
    fi
  fi

  echo "$reference@$digest" >>"$TMP_ROOT/images.txt"
  echo "$(echo "$component" | tr 'a-z-' 'A-Z_')_DIGEST=$digest" >>"$TMP_ROOT/digests.env"
done <<<"$ROWS"

# The layer digests of a chart manifest, one per line (Helm pushes the
# package as its only layer). Same contract as remote_digest for errors.
remote_layers() {
  rc manifest get "$1" --format '{{range .Layers}}{{println .Digest}}{{end}}' | sed '/^$/d'
}

for chart in "${CHARTS[@]}"; do
  package="$DIR/charts/$chart-$TAG.tgz"
  reference="$REGISTRY/charts/$chart:$TAG"
  layer="$(python3 "$CHECKS" file-digest --file "$package")"
  existing="$(remote_digest "$reference")" || exit 2
  if [ -n "$existing" ]; then
    held="$(remote_layers "$reference")" || die "cannot read the layers of $reference, refusing to go on"
    [ "$held" = "$layer" ] \
      || die "$reference already holds another package (${held:-no layer}), this one is $layer — a published version is never overwritten"
    digest="$existing"
    echo "   = $reference already holds this package"
  else
    retry helm push "$package" "oci://$REGISTRY/charts" </dev/null >/dev/null
    digest="$(remote_digest "$reference")" || exit 2
    [ -n "$digest" ] || die "$reference not found after the push"
    held="$(remote_layers "$reference")" || die "cannot read the layers of $reference"
    [ "$held" = "$layer" ] || die "$reference reads back with layer ${held:-none}, expected $layer"
    echo "   ↑ $reference  $digest"
  fi

  pinned="$REGISTRY/charts/$chart@$digest"
  if cosign_verify "$pinned" </dev/null; then
    echo "   = $pinned already signed by this workflow"
  else
    retry cosign sign --yes "$pinned" </dev/null
    cosign_verify "$pinned" </dev/null || { cat "$TMP_ROOT/verify.out" >&2; die "signature on $pinned does not verify"; }
    echo "   ✓ $pinned signed and verified"
  fi

  echo "$reference@$digest" >>"$TMP_ROOT/images.txt"
  echo "$(echo "${chart#vorpilot-}" | tr 'a-z-' 'A-Z_')_CHART_DIGEST=$digest" >>"$TMP_ROOT/digests.env"
done

cat "$DIR/third-party-images.txt" >>"$TMP_ROOT/images.txt"
cp "$TMP_ROOT/images.txt" "$DIR/images.txt"
cp "$TMP_ROOT/digests.env" "$DIR/digests.env"
echo ""
echo "Published $TAG. Pinned references:"
sed 's/^/   /' "$DIR/images.txt"
