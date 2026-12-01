#!/usr/bin/env bash
# Copies the OMJob and CronOMJob CRDs from OpenMetadata into the chart, or with --check verifies
# the chart's copy matches. OpenMetadata edits them next to the operator, in
# openmetadata-k8s-operator/src/main/resources/crds.
#
#   scripts/sync-omjob-crds.sh [--check | --release] [<OpenMetadata ref>]
#
# Without a ref it follows the OpenMetadata release line the chart's appVersion names: the release
# tag (<appVersion>-release) when it exists, otherwise that line's branch (2.1 for appVersion 2.1.2),
# so a chart that still ships 2.1.x never takes CRDs from work for a later release. With --release
# (the release workflow) only the tag counts: before OpenMetadata tags the release, the chart keeps
# its copy and the run says so. OpenMetadata releases from before the CRDs moved there carry an
# older copy, so for those the chart keeps its own.
set -euo pipefail

repo="open-metadata/OpenMetadata"
chart_dir="$(cd "$(dirname "$0")/.." && pwd)/charts/openmetadata"
crd_dir="$chart_dir/files/omjob-operator"
crd_path="openmetadata-k8s-operator/src/main/resources/crds"
# Present from the OpenMetadata commit that made its CRDs the source. Decision records are never
# renamed or deleted, so this file marks every ref that carries the source.
marker="docs/decisions/2026-11-30-the-omjob-crds-live-in-the-operator-module.md"

check=false
release=false
case "${1:-}" in
  --check) check=true; shift ;;
  --release) release=true; shift ;;
esac

# Says why the chart keeps its own copy, in the log and in the run summary, and stops.
keep_copy() {
  echo "::notice::$1 The chart keeps its own OMJob CRDs."
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    echo "OMJob CRDs: $1 The chart keeps its own copy." >> "$GITHUB_STEP_SUMMARY"
  fi
  exit 0
}

# Succeeds when OpenMetadata has the ref and fails when it does not. git ls-remote exits 2 for a
# missing ref; any other failure means GitHub could not be asked, so the run stops rather than
# taking it for a missing ref and keeping the chart's copy.
ref_exists() {
  local status=0
  git ls-remote --exit-code "https://github.com/${repo}.git" "$1" >/dev/null || status=$?
  if [[ "$status" != "0" && "$status" != "2" ]]; then
    echo "::error::could not list $1 in ${repo} (git ls-remote exited ${status})" >&2
    exit 1
  fi
  [[ "$status" == "0" ]]
}

# Sets ref to the OpenMetadata release line the chart's appVersion names.
resolve_ref() {
  local app_version line
  app_version="$(sed -nE 's/^appVersion: "?([^"]+)"?$/\1/p' "$chart_dir/Chart.yaml")"
  line="$(cut -d. -f1-2 <<<"$app_version")"
  if ref_exists "refs/tags/${app_version}-release"; then
    ref="${app_version}-release"
  elif [[ "$release" == "true" ]]; then
    keep_copy "OpenMetadata ${app_version}-release is not tagged yet; run this again once it is."
  elif ref_exists "refs/heads/${line}"; then
    ref="$line"
  else
    keep_copy "OpenMetadata has no ${app_version}-release tag or ${line} branch to compare with."
  fi
}

# Downloads a file at the ref into $2 and sets status to its HTTP status, stopping the run on
# anything but 200 or 404. It sets a variable instead of printing because an exit inside $(...)
# ends only that subshell, and the run would go on to copy an error page over the chart's CRDs.
fetch() {
  status="$(curl -sSL -o "$2" -w '%{http_code}' "https://raw.githubusercontent.com/${repo}/${ref}/$1")" || true
  if [[ "$status" != "200" && "$status" != "404" ]]; then
    echo "::error::could not fetch $1 at OpenMetadata ${ref} (HTTP ${status})" >&2
    exit 1
  fi
}

ref="${1:-}"
if [[ -z "$ref" ]]; then
  resolve_ref
fi
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fetch "$marker" /dev/null
if [[ "$status" == "404" ]]; then
  keep_copy "OpenMetadata ${ref} predates its CRDs being the source."
fi

drift=false
for crd in omjob-crd.yaml cronomjob-crd.yaml; do
  fetch "${crd_path}/${crd}" "$tmp/$crd"
  if [[ "$status" == "404" ]]; then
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
