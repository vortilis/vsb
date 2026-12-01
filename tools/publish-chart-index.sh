#!/usr/bin/env bash
# publish-chart-index.sh — lists a released chart in the HTTPS chart repository:
# the index.yaml of the repository CHART_INDEX_REPO (served as a web page), its
# entry pointing at the package attached to the release. helm only reads that
# index; the packages stay files of the releases. The entry of a version that
# is listed already is kept, so a rerun changes nothing; a push that lost a race
# with another release's is redone on the new index.
#   publish-chart-index.sh <chart-package> <download-base-url>
# Environment: CHART_INDEX_REPO (owner/name), CHART_INDEX_TOKEN (write access to
# its contents), GITHUB_SERVER_URL.
set -euo pipefail

package="${1:?usage: publish-chart-index.sh <chart-package> <download-base-url>}"
base_url="${2:?}"
repo="${CHART_INDEX_REPO:?}"
[ -s "$package" ] || { echo "error: no chart package $package" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# The token goes in a header, never in a URL a log or a remote would keep; its
# encoded form is masked in the job's log like the token itself.
encoded="$(printf 'x-access-token:%s' "${CHART_INDEX_TOKEN:?}" | base64 | tr -d '\n')"
if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::add-mask::$encoded"; fi
auth="AUTHORIZATION: basic $encoded"
git_() { git -c "http.extraheader=$auth" "$@"; }

git_ clone --quiet --depth 1 "${GITHUB_SERVER_URL:?}/$repo.git" "$work/index"
git -C "$work/index" config user.name "github-actions[bot]"
git -C "$work/index" config user.email "41898282+github-actions[bot]@users.noreply.github.com"

# An entry lists its package by URL: the one this release attached.
url="$base_url/$(basename "$package")"

for attempt in 1 2 3; do
  if [ -f "$work/index/index.yaml" ] && grep -qF -- "- $url" "$work/index/index.yaml"; then
    echo "$(basename "$package") is listed already"
    exit 0
  fi
  rm -rf "$work/add"
  mkdir "$work/add"
  cp "$package" "$work/add/"
  merge=()
  [ -f "$work/index/index.yaml" ] && merge=(--merge "$work/index/index.yaml")
  helm repo index "$work/add" --url "$base_url" "${merge[@]}"
  cp "$work/add/index.yaml" "$work/index/index.yaml"
  git -C "$work/index" add index.yaml
  git -C "$work/index" commit --quiet -m "index: $(basename "$package" .tgz)"
  if git_ -C "$work/index" push --quiet origin HEAD; then
    echo "✓ $(basename "$package") listed in $repo"
    exit 0
  fi
  echo "the index moved meanwhile (attempt $attempt) — redoing on the new one"
  git_ -C "$work/index" fetch --quiet --depth 1 origin
  git -C "$work/index" reset --quiet --hard FETCH_HEAD
done
echo "error: could not update the index of $repo" >&2
exit 1
