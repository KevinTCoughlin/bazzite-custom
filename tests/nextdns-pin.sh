#!/usr/bin/env bash
# Checks the NextDNS RPM pin in the Containerfile against the upstream releases.
#
#   tests/nextdns-pin.sh [--fail-if-behind]
#
# The pinned SHA-256 must match the pinned release's checksums.txt. When a newer
# stable release exists, prints the ARG lines for it, with the SHA-256 taken
# from that release's checksums.txt, and fails only with --fail-if-behind.
#
# Dependabot cannot update these ARGs, so the scheduled workflow runs this with
# --fail-if-behind. Requires gh; GH_TOKEN may be a read-only token.
set -euo pipefail
shopt -s inherit_errexit

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
upstream=nextdns/nextdns
fail_if_behind=0

case "${1-}" in
  "") ;;
  --fail-if-behind) fail_if_behind=1 ;;
  *) echo "usage: $0 [--fail-if-behind]" >&2; exit 64 ;;
esac

fail() {
  echo "::error::nextdns pin check failed: $*" >&2
  exit 1
}

summary() {
  if [[ -n "${GITHUB_STEP_SUMMARY-}" ]]; then
    printf '%s\n' "$@" >> "${GITHUB_STEP_SUMMARY}"
  fi
}

version_re='^[0-9]+\.[0-9]+\.[0-9]+$'
sha_re='^[0-9a-f]{64}$'

pinned_version="$(sed -n 's/^ARG NEXTDNS_VERSION=//p' "${repo_root}/Containerfile")"
pinned_sha="$(sed -n 's/^ARG NEXTDNS_SHA256=//p' "${repo_root}/Containerfile")"
[[ "${pinned_version}" =~ ${version_re} ]] || fail "unexpected NEXTDNS_VERSION '${pinned_version}'"
[[ "${pinned_sha}" =~ ${sha_re} ]] || fail "unexpected NEXTDNS_SHA256 '${pinned_sha}'"

# Prints the SHA-256 that release v$1 publishes in checksums.txt for the amd64
# RPM. GitHub's own asset digest, when the API reports one, must agree.
release_sha() {
  local version="$1" asset checksums sha digest
  asset="nextdns_${version}_linux_amd64.rpm"
  checksums="$(gh release download "v${version}" --repo "${upstream}" \
    --pattern checksums.txt --output -)" \
    || fail "cannot download checksums.txt for v${version}"
  sha="$(awk -v asset="${asset}" '$2 == asset { print $1 }' <<< "${checksums}")"
  [[ "${sha}" =~ ${sha_re} ]] || fail "checksums.txt for v${version} has no single entry for ${asset}"
  digest="$(gh api "repos/${upstream}/releases/tags/v${version}" \
    --jq ".assets[] | select(.name == \"${asset}\") | .digest // empty")" \
    || fail "cannot read the v${version} release assets"
  if [[ -n "${digest}" && "${digest}" != "sha256:${sha}" ]]; then
    fail "${asset}: checksums.txt says ${sha}, GitHub says ${digest}"
  fi
  echo "${sha}"
}

expected_sha="$(release_sha "${pinned_version}")"
[[ "${pinned_sha}" == "${expected_sha}" ]] \
  || fail "NEXTDNS_SHA256 for ${pinned_version} is ${pinned_sha}, but the release publishes ${expected_sha}"
echo "NextDNS ${pinned_version} pin matches the release checksums"

# releases/latest excludes drafts and prereleases.
latest_tag="$(gh api "repos/${upstream}/releases/latest" --jq .tag_name)" \
  || fail "cannot read the latest release"
latest_version="${latest_tag#v}"
[[ "${latest_version}" =~ ${version_re} ]] || fail "unexpected latest tag '${latest_tag}'"

if [[ "${latest_version}" == "${pinned_version}" ]]; then
  echo "NextDNS ${pinned_version} is the latest release"
  summary "NextDNS ${pinned_version} is pinned, matches its release checksums and is the latest release."
  exit 0
fi
newest="$(printf '%s\n' "${pinned_version}" "${latest_version}" | sort -V | tail -n 1)"
[[ "${newest}" == "${latest_version}" ]] \
  || fail "the pinned ${pinned_version} is newer than the latest release ${latest_version}"

latest_sha="$(release_sha "${latest_version}")"
echo "::warning::NextDNS ${latest_version} is out; the Containerfile pins ${pinned_version}"
echo "Update the Containerfile to:"
echo "ARG NEXTDNS_VERSION=${latest_version}"
echo "ARG NEXTDNS_SHA256=${latest_sha}"
summary \
  "### NextDNS ${latest_version} is available" \
  "" \
  "The Containerfile pins ${pinned_version}. Read the release notes at" \
  "https://github.com/${upstream}/releases/tag/${latest_tag}, then set:" \
  "" \
  '```dockerfile' \
  "ARG NEXTDNS_VERSION=${latest_version}" \
  "ARG NEXTDNS_SHA256=${latest_sha}" \
  '```' \
  "" \
  "The SHA-256 is the amd64 RPM's entry in the release's checksums.txt."

if (( fail_if_behind )); then
  exit 1
fi
