#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

fail() {
  echo "validation failed: $*" >&2
  exit 1
}

grep -Eq '^FROM ghcr\.io/ublue-os/bazzite-dx:stable@sha256:[0-9a-f]{64}$' Containerfile \
  || fail "the base image must be pinned by digest"

grep -Eq '^ARG NEXTDNS_SHA256=[0-9a-f]{64}$' Containerfile \
  || fail "the unsigned NextDNS RPM must have a pinned checksum"

grep -Eq '^ARG WEZTERM_VERSION="([0-9]{8}_[0-9]{6}_[0-9a-f]+)?"$' Containerfile \
  || fail "the WezTerm pin must be empty or an exact nightly build identifier"

grep -Fq 'wezterm_packages="wezterm wezterm-common wezterm-gui wezterm-mux-server"' \
  Containerfile \
  || fail "the WezTerm subpackages must be layered as one consistent set"

grep -Fq 'skip_if_unavailable=False' repos/wezterm-nightly.repo \
  || fail "the WezTerm repository must fail closed"
grep -Fq 'gpgcheck=1' repos/wezterm-nightly.repo \
  || fail "WezTerm RPM signature checking must remain enabled"
grep -Fq 'gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-wezterm-nightly' repos/wezterm-nightly.repo \
  || fail "the WezTerm key must be vendored"

fingerprint="$(
  gpg --show-keys --with-colons repos/keys/RPM-GPG-KEY-wezterm-nightly 2>/dev/null \
    | awk -F: '$1 == "fpr" { print $10; exit }'
)"
[[ "${fingerprint}" == "FD909B6288A84250AD58020FA69891C5CEA2757D" ]] \
  || fail "the vendored WezTerm key fingerprint changed"

# Every remote action must name a full 40-character commit SHA. Matching only
# known-bad refs would let tags such as @v4.8.0 or other branch names through.
pinned_uses='uses:[[:space:]]+("|'"'"')?([^[:space:]@"'"'"']+@[0-9a-f]{40}|\./[^[:space:]]*|docker://[^[:space:]]+@sha256:[0-9a-f]{64})("|'"'"')?([[:space:]]|$)'
uses_lines="$(grep -REn '^[[:space:]]*(-[[:space:]]+)?uses:' .github/workflows || true)"
if grep -Ev "${pinned_uses}" <<< "${uses_lines}" | grep .; then
  fail "GitHub Actions must be pinned to immutable commit SHAs"
fi

if grep -REn '^[[:space:]]*(pull_request_target|workflow_run):' .github/workflows; then
  fail "workflows must not run privileged on pull_request_target or workflow_run"
fi

# Expressions expand before the shell parses a run: script, so untrusted values
# such as branch names or PR titles must reach scripts through env: instead.
run_expressions="$(
  awk '
    in_run {
      if ($0 ~ /^[[:space:]]*$/) { next }
      match($0, /^[[:space:]]*/)
      if (RLENGTH > run_indent) {
        if (index($0, "${{") > 0) { print FILENAME ":" FNR ": " $0 }
        next
      }
      in_run = 0
    }
    /^[[:space:]]*(-[[:space:]]+)?run:/ {
      match($0, /^[[:space:]]*(-[[:space:]]+)?/)
      run_indent = RLENGTH - 1
      in_run = 1
      if (index($0, "${{") > 0) { print FILENAME ":" FNR ": " $0 }
    }
  ' .github/workflows/*.yml
)"
if [[ -n "${run_expressions}" ]]; then
  echo "${run_expressions}" >&2
  fail "run: scripts must read expressions from env: rather than interpolate them"
fi

grep -Fq 'pull_request:' .github/workflows/build.yml \
  || fail "pull requests must build and test the image"
grep -Fq 'actions/attest-build-provenance@' .github/workflows/build.yml \
  || fail "published images must receive provenance attestations"

validate_job="$(sed -n '/^  validate:/,/^  publish:/p' .github/workflows/build.yml)"
publish_job="$(sed -n '/^  publish:/,$p' .github/workflows/build.yml)"

grep -Fq "if: github.event_name == 'pull_request'" <<< "${validate_job}" \
  || fail "the read-only validation job must be limited to pull requests"
grep -Fq 'contents: read' <<< "${validate_job}" \
  || fail "pull-request validation must explicitly use read-only contents access"
if grep -Eq '(attestations|id-token|packages): write' <<< "${validate_job}"; then
  fail "pull-request validation must not receive publishing permissions"
fi
grep -Fq 'persist-credentials: false' <<< "${validate_job}" \
  || fail "pull-request checkout credentials must not persist"

grep -Fq "if: github.event_name != 'pull_request'" <<< "${publish_job}" \
  || fail "the privileged publishing job must reject pull requests"
grep -Fq 'packages: write' <<< "${publish_job}" \
  || fail "the publishing job must explicitly receive registry access"
grep -Fq 'persist-credentials: false' <<< "${publish_job}" \
  || fail "publishing checkout credentials must not persist"
grep -Fq "rollback_tag=sha-\${short_sha}-run-\${GITHUB_RUN_ID}-\${GITHUB_RUN_ATTEMPT}" \
  <<< "${publish_job}" \
  || fail "rollback tags must be unique to a commit and workflow run attempt"

# The OpenPGP bypass is reserved for the checksum-pinned NextDNS RPM.
if grep -n -- '--nogpgcheck\|--no-gpgchecks' Containerfile | grep -v '/nextdns\.rpm'; then
  fail "only the checksum-pinned NextDNS RPM may skip OpenPGP checks"
fi
if grep -Eq '^gpgcheck[[:space:]]*=[[:space:]]*(0|false|no)' repos/*.repo; then
  fail "repository package signature checks must stay enabled"
fi
if grep -En '(curl|wget)[^|]*\|[[:space:]]*(sudo[[:space:]]+)?(ba|z|da)?sh' Containerfile; then
  fail "downloaded scripts must not be piped into a shell"
fi

grep -Fq 'ExecStart=/usr/bin/nextdns run' systemd/nextdns.service \
  || fail "the image must provide deterministic NextDNS systemd integration"

echo "Static validation passed"
