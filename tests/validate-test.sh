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

# 4. Multi-URL gpgkey= with a trailing unvendored URL must fail validation.
fixture_multi_key="${tmpdir}/multi-key"
make_fixture "${fixture_multi_key}"
cat > "${fixture_multi_key}/repos/extra-key.repo" <<'EOF'
[extra-key]
name=Extra unvendored key
baseurl=https://example.invalid/repo
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-wezterm-nightly https://evil.invalid/key.gpg
EOF

if output="$("${fixture_multi_key}/tests/validate.sh" 2>&1)"; then
  echo "${output}" >&2
  fail "multi-URL gpgkey with remote URL should fail validation"
fi
grep -Fq 'key not vendored' <<< "${output}" \
  || fail "expected unvendored key failure for multi-URL gpgkey, got: ${output}"

# 4b. Continuation-line unvendored gpgkey URL must also fail validation.
fixture_cont_key="${tmpdir}/cont-key"
make_fixture "${fixture_cont_key}"
cat > "${fixture_cont_key}/repos/cont-key.repo" <<'EOF'
[cont-key]
name=Continuation unvendored key
baseurl=https://example.invalid/repo
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-wezterm-nightly
       https://evil.invalid/key.gpg
EOF

if output="$("${fixture_cont_key}/tests/validate.sh" 2>&1)"; then
  echo "${output}" >&2
  fail "continuation-line unvendored gpgkey should fail validation"
fi
grep -Fq 'key not vendored' <<< "${output}" \
  || fail "expected unvendored key failure for continuation gpgkey, got: ${output}"

# 5. Path traversal in gpgkey= must fail validation.
fixture_traversal="${tmpdir}/traversal"
make_fixture "${fixture_traversal}"
cat > "${fixture_traversal}/repos/traversal.repo" <<'EOF'
[traversal]
name=Traversal key
baseurl=https://example.invalid/repo
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/../../tmp/untrusted.key
EOF

if output="$("${fixture_traversal}/tests/validate.sh" 2>&1)"; then
  echo "${output}" >&2
  fail "gpgkey path traversal should fail validation"
fi
grep -Fq 'key not vendored' <<< "${output}" \
  || fail "expected unvendored key failure for traversal gpgkey, got: ${output}"

# 6. A repo section with gpgcheck=1 but no gpgkey= must fail validation.
fixture_nokey="${tmpdir}/no-key"
make_fixture "${fixture_nokey}"
cat > "${fixture_nokey}/repos/no-key.repo" <<'EOF'
[no-key]
name=Missing gpgkey
baseurl=https://example.invalid/repo
gpgcheck=1
EOF

if output="$("${fixture_nokey}/tests/validate.sh" 2>&1)"; then
  echo "${output}" >&2
  fail "repo section without gpgkey= should fail validation"
fi
grep -Fq 'repos/no-key.repo: [no-key]: no vendored gpgkey' <<< "${output}" \
  || fail "expected missing gpgkey error, got: ${output}"

# 7. Unsafe run: expression interpolation in a .yaml workflow must fail validation.
fixture_yaml="${tmpdir}/yaml-workflow"
make_fixture "${fixture_yaml}"
cat > "${fixture_yaml}/.github/workflows/interp.yaml" <<'EOF'
name: Interpolated run expression in yaml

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

if output="$("${fixture_yaml}/tests/validate.sh" 2>&1)"; then
  echo "${output}" >&2
  fail "expression inside run: block in .yaml workflow should fail validation"
fi
grep -Fq 'run: scripts must read expressions from env:' <<< "${output}" \
  || fail "expected run: interpolation failure for .yaml workflow, got: ${output}"

# 8. Privileged triggers (pull_request_target / workflow_run) must be caught in
# scalar, flow-sequence, flow-mapping, block-sequence, and quoted-key forms.
check_privileged_trigger() {
  local case_name="$1"
  local trigger_yaml="$2"
  local fixture_priv="${tmpdir}/priv-${case_name}"
  local out
  make_fixture "${fixture_priv}"
  cat > "${fixture_priv}/.github/workflows/priv.yml" <<EOF
name: Privileged trigger (${case_name})

${trigger_yaml}

jobs:
  check:
    runs-on: ubuntu-24.04
    steps:
      - run: echo "ok"
EOF
  if out="$("${fixture_priv}/tests/validate.sh" 2>&1)"; then
    echo "${out}" >&2
    fail "privileged trigger form '${case_name}' should fail validation"
  fi
  grep -Fq 'workflows must not run privileged on pull_request_target or workflow_run' <<< "${out}" \
    || fail "expected privileged trigger failure for '${case_name}', got: ${out}"
}

check_privileged_trigger "scalar" "on: pull_request_target"
check_privileged_trigger "flow-list" "on: [push, workflow_run]"
check_privileged_trigger "flow-map" "on: { pull_request_target: {} }"
check_privileged_trigger "quoted-key" $'on:\n  "pull_request_target":'
check_privileged_trigger "block-seq" $'on:\n  - push\n  - workflow_run'
check_privileged_trigger "zero-indent-seq" $'on:\n- pull_request_target'

# 9. Comments or job expressions mentioning pull_request_target must not false-positive.
fixture_priv_comment="${tmpdir}/priv-comment"
make_fixture "${fixture_priv_comment}"
cat > "${fixture_priv_comment}/.github/workflows/comment.yml" <<'EOF'
name: Mentioning privileged triggers safely

# Never use pull_request_target or workflow_run here.
on:
  pull_request: # not pull_request_target

jobs:
  check:
    if: github.event_name != 'pull_request_target'
    runs-on: ubuntu-24.04
    steps:
      - run: echo "ok"
EOF

if ! output="$("${fixture_priv_comment}/tests/validate.sh" 2>&1)"; then
  echo "${output}" >&2
  fail "comments and job if: referencing pull_request_target should pass validation"
fi

echo "validate.sh regression tests passed"
