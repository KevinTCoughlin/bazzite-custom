#!/usr/bin/env bash
# Regression tests for tests/validate.sh policy checks.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmpdir="$(mktemp -d)"
trap 'rm -rf -- "${tmpdir}"' EXIT

fail() {
  echo "validate-test failed: $*" >&2
  exit 1
}

make_fixture() {
  local dest="$1"
  mkdir -p "${dest}/.github/workflows" "${dest}/repos/keys" "${dest}/systemd" "${dest}/tests"
  cp -- "${repo_root}/Containerfile" "${dest}/Containerfile"
  cp -- "${repo_root}/repos/wezterm-nightly.repo" "${dest}/repos/wezterm-nightly.repo"
  cp -- "${repo_root}/repos/keys/RPM-GPG-KEY-wezterm-nightly" "${dest}/repos/keys/RPM-GPG-KEY-wezterm-nightly"
  cp -- "${repo_root}/systemd/nextdns.service" "${dest}/systemd/nextdns.service"
  cp -- "${repo_root}/.github/workflows/build.yml" "${dest}/.github/workflows/build.yml"
  cp -- "${repo_root}/.github/workflows/nextdns-pin.yml" "${dest}/.github/workflows/nextdns-pin.yml"
  cp -- "${repo_root}/tests/validate.sh" "${dest}/tests/validate.sh"
  chmod +x "${dest}/tests/validate.sh"
}

# 1. Sibling keys (env:/if:) after run: at the same indentation are not part of run:.
fixture_sibling="${tmpdir}/sibling"
make_fixture "${fixture_sibling}"
cat > "${fixture_sibling}/.github/workflows/sibling.yml" <<'EOF'
name: Sibling keys after run

on:
  workflow_dispatch:

jobs:
  check:
    runs-on: ubuntu-24.04
    steps:
      - name: Run with trailing env and if
        run: |
          echo "${EVENT_NAME}"
        env:
          EVENT_NAME: ${{ github.event_name }}
        if: ${{ always() }}
EOF

if ! output="$("${fixture_sibling}/tests/validate.sh" 2>&1)"; then
  echo "${output}" >&2
  fail "sibling env:/if: after run: should not be flagged as run: interpolation"
fi

# 2. Expression interpolation inside a run: block must still fail validation.
fixture_interp="${tmpdir}/interp"
make_fixture "${fixture_interp}"
cat > "${fixture_interp}/.github/workflows/interp.yml" <<'EOF'
name: Interpolated run expression

on:
  workflow_dispatch:

jobs:
  check:
    runs-on: ubuntu-24.04
    steps:
      - name: Unsafe run interpolation
        run: |
          echo "${{ github.event_name }}"
EOF

if output="$("${fixture_interp}/tests/validate.sh" 2>&1)"; then
  echo "${output}" >&2
  fail "expression inside run: block should fail validation"
fi
grep -Fq 'run: scripts must read expressions from env:' <<< "${output}" \
  || fail "expected run: interpolation failure message, got: ${output}"

# 3. Missing gpgcheck=1 in an earlier .repo file must report that file, not the next one.
fixture_repo="${tmpdir}/repo-name"
make_fixture "${fixture_repo}"
cat > "${fixture_repo}/repos/a-missing-gpg.repo" <<'EOF'
[missing-gpg]
name=Missing gpgcheck
baseurl=https://example.invalid/repo
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-wezterm-nightly
EOF

if output="$("${fixture_repo}/tests/validate.sh" 2>&1)"; then
  echo "${output}" >&2
  fail "repo section without gpgcheck=1 should fail validation"
fi
grep -Fq 'repos/a-missing-gpg.repo: [missing-gpg]: no gpgcheck=1' <<< "${output}" \
  || fail "expected repos/a-missing-gpg.repo in error output, got: ${output}"

echo "validate.sh regression tests passed"
