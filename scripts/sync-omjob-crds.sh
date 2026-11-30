#!/usr/bin/env bash
# Copies the OMJob and CronOMJob CRDs from OpenMetadata into the chart, or with --check verifies
# the chart's copy matches. OpenMetadata edits them next to the operator, in
# openmetadata-k8s-operator/src/main/resources/crds.
#
#   scripts/sync-omjob-crds.sh [--check] [<OpenMetadata ref>]
#
# Without a ref it uses the release tag the chart's appVersion names (<appVersion>-release) when
# that tag exists, and OpenMetadata main otherwise. OpenMetadata releases from before the CRDs
# moved there carry an older copy, so for those the chart keeps its own and the script stops here.
set -euo pipefail

repo="open-metadata/OpenMetadata"
chart_dir="$(cd "$(dirname "$0")/.." && pwd)/charts/openmetadata"
crd_dir="$chart_dir/files/omjob-operator"
crd_path="openmetadata-k8s-operator/src/main/resources/crds"
# Present from the OpenMetadata commit that made its CRDs the source. Decision records are never
# renamed or deleted, so this file marks every ref that carries the source.
marker="docs/decisions/2026-11-30-the-omjob-crds-live-in-the-operator-module.md"

check=false
if [[ "${1:-}" == "--check" ]]; then
  check=true
  shift
fi

default_ref() {
  local app_version tag
  app_version="$(sed -nE 's/^appVersion: "?([^"]+)"?$/\1/p' "$chart_dir/Chart.yaml")"
  tag="${app_version}-release"
  if git ls-remote --exit-code --tags "https://github.com/${repo}.git" "refs/tags/${tag}" >/dev/null; then
    echo "$tag"
  else
    echo "main"
  fi
}

# Prints the HTTP status of a file at the ref; fails on anything but 200 or 404.
http_status() {
  local status
  status="$(curl -sSL -o "$2" -w '%{http_code}' "https://raw.githubusercontent.com/${repo}/${ref}/$1")"
  if [[ "$status" != "200" && "$status" != "404" ]]; then
    echo "::error::fetching $1 at ${ref} returned HTTP ${status}" >&2
    exit 1
  fi
  echo "$status"
}

ref="${1:-$(default_ref)}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if [[ "$(http_status "$marker" /dev/null)" == "404" ]]; then
  echo "OpenMetadata ${ref} predates its CRDs being the source; the chart keeps its own copy."
  exit 0
fi

drift=false
for crd in omjob-crd.yaml cronomjob-crd.yaml; do
  if [[ "$(http_status "${crd_path}/${crd}" "$tmp/$crd")" == "404" ]]; then
    echo "::error::${crd_path}/${crd} is missing at OpenMetadata ${ref}" >&2
    exit 1
  fi
  if [[ "$check" == "true" ]]; then
    diff -u "$crd_dir/$crd" "$tmp/$crd" || drift=true
  else
    cp "$tmp/$crd" "$crd_dir/$crd"
  fi
done

if [[ "$drift" == "true" ]]; then
  echo "::error::The chart's OMJob CRDs differ from OpenMetadata ${ref}. Run scripts/sync-omjob-crds.sh ${ref}" >&2
  exit 1
fi
echo "OMJob CRDs $([[ "$check" == "true" ]] && echo "match" || echo "copied from") OpenMetadata ${ref}."
