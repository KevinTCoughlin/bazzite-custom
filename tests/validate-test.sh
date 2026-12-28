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

# 4. Multi-URL, comma-separated, continuation-line, traversal, and missing gpgkey= must fail.
for case_name in space comma continuation traversal missing; do
  fixture_key="${tmpdir}/gpgkey-${case_name}"
  make_fixture "${fixture_key}"
  case "${case_name}" in
    space)
      cat > "${fixture_key}/repos/extra.repo" <<'EOF'
[extra]
name=Extra
baseurl=https://example.invalid/repo
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-wezterm-nightly https://evil.invalid/key.asc
EOF
      ;;
    comma)
      cat > "${fixture_key}/repos/extra.repo" <<'EOF'
[extra]
name=Extra
baseurl=https://example.invalid/repo
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-wezterm-nightly,https://evil.invalid/key.asc
EOF
      ;;
    continuation)
      cat > "${fixture_key}/repos/extra.repo" <<'EOF'
[extra]
name=Extra
baseurl=https://example.invalid/repo
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-wezterm-nightly
  https://evil.invalid/key.asc
EOF
      ;;
    traversal)
      cat > "${fixture_key}/repos/extra.repo" <<'EOF'
[extra]
name=Extra
baseurl=https://example.invalid/repo
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/../evil.key
EOF
      ;;
    missing)
      cat > "${fixture_key}/repos/extra.repo" <<'EOF'
[extra]
name=Extra
baseurl=https://example.invalid/repo
gpgcheck=1
EOF
      ;;
    *)
      fail "unexpected case ${case_name}"
      ;;
  esac
  if output="$("${fixture_key}/tests/validate.sh" 2>&1)"; then
    echo "${output}" >&2
    fail "gpgkey case '${case_name}' should fail validation"
  fi
  grep -Fq 'every repository must keep gpgcheck=1 and a vendored key' <<< "${output}" \
    || fail "expected vendored-key failure for '${case_name}', got: ${output}"
done

# 5. Expression interpolation inside a .yaml workflow file must fail validation.
fixture_yaml="${tmpdir}/interp-yaml"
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
  fail "expression inside .yaml run: block should fail validation"
fi
grep -Fq 'run: scripts must read expressions from env:' <<< "${output}" \
  || fail "expected run: interpolation failure for .yaml, got: ${output}"

# 6. Multiple vendored keys (space-separated and continuation line) still pass.
fixture_multi_ok="${tmpdir}/gpgkey-multi-ok"
make_fixture "${fixture_multi_ok}"
cat > "${fixture_multi_ok}/repos/extra.repo" <<'EOF'
[extra]
name=Extra
baseurl=https://example.invalid/repo
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-wezterm-nightly file:///etc/pki/rpm-gpg/RPM-GPG-KEY-extra
  file:///etc/pki/rpm-gpg/RPM-GPG-KEY-extra-2
EOF

if ! output="$("${fixture_multi_ok}/tests/validate.sh" 2>&1)"; then
  echo "${output}" >&2
  fail "multiple vendored gpgkey entries should pass validation"
fi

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
check_privileged_trigger "quoted-hash-flow-list" 'on: ["push # note", pull_request_target]'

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

# 10. Unpinned uses: must be caught even with trailing comments, quoted keys,
# flow-mapping steps, malformed quotes, trailing tokens, or invalid local paths.
check_unpinned_uses() {
  local case_name="$1"
  local step_yaml="$2"
  local fixture_uses="${tmpdir}/uses-${case_name}"
  local out
  make_fixture "${fixture_uses}"
  cat > "${fixture_uses}/.github/workflows/unpinned.yml" <<EOF
name: Unpinned action (${case_name})

on:
  workflow_dispatch:

jobs:
  check:
    runs-on: ubuntu-24.04
    steps:
      ${step_yaml}
EOF
  if out="$("${fixture_uses}/tests/validate.sh" 2>&1)"; then
    echo "${out}" >&2
    fail "unpinned uses form '${case_name}' should fail validation"
  fi
  grep -Fq 'GitHub Actions must be pinned to immutable commit SHAs' <<< "${out}" \
    || fail "expected unpinned action failure for '${case_name}', got: ${out}"
}

check_unpinned_uses "comment-local" "- uses: actions/checkout@v4 # uses: ./local"
check_unpinned_uses "comment-sha" "- uses: actions/checkout@v4 # uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1"
check_unpinned_uses "double-quoted-key" '- "uses": actions/checkout@v4'
check_unpinned_uses "single-quoted-key" "- 'uses': actions/checkout@v4"
check_unpinned_uses "space-before-colon" "- uses : actions/checkout@v4"
check_unpinned_uses "flow-map" "- { uses: actions/checkout@v4 }"
check_unpinned_uses "bare-local" "- uses: ./"
check_unpinned_uses "local-traversal" "- uses: ./../outside"
check_unpinned_uses "mismatched-quote" '- uses: "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1'
check_unpinned_uses "trailing-garbage" "- uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 extra"
check_unpinned_uses "flow-map-quoted-hash" '- { name: "issue #1", uses: actions/checkout@v4 }'

# 11. Valid pinned uses: forms (quoted SHA, local action, digest-pinned docker,
# flow mapping) must pass validation.
fixture_pinned_uses="${tmpdir}/uses-valid"
make_fixture "${fixture_pinned_uses}"
cat > "${fixture_pinned_uses}/.github/workflows/pinned.yml" <<'EOF'
name: Valid pinned actions

on:
  workflow_dispatch:

jobs:
  check:
    runs-on: ubuntu-24.04
    steps:
      - uses: "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1" # v7.0.1
      - uses: 'actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1'
      - uses: ./local/action
      - uses: ./.github/actions/check
      - uses: docker://ghcr.io/example/tool@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
      - uses: docker://ghcr.io/example/tool:1.0@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
      - { name: Checkout, uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 }
EOF

if ! output="$("${fixture_pinned_uses}/tests/validate.sh" 2>&1)"; then
  echo "${output}" >&2
  fail "valid pinned uses forms should pass validation"
fi

# 12. Quoted run: keys with expression interpolation must fail validation.
fixture_quoted_run="${tmpdir}/quoted-run"
make_fixture "${fixture_quoted_run}"
cat > "${fixture_quoted_run}/.github/workflows/quoted-run.yml" <<'EOF'
name: Quoted run key

on:
  workflow_dispatch:

jobs:
  check:
    runs-on: ubuntu-24.04
    steps:
      - name: Quoted run interpolation
        "run": |
          echo "${{ github.event_name }}"
EOF

if output="$("${fixture_quoted_run}/tests/validate.sh" 2>&1)"; then
  echo "${output}" >&2
  fail "expression inside quoted run: block should fail validation"
fi
grep -Fq 'run: scripts must read expressions from env:' <<< "${output}" \
  || fail "expected run: interpolation failure for quoted run:, got: ${output}"

# 13. Flow-mapping run: steps with expression interpolation must fail validation,
# even after a quoted '#' or inside a flow sequence, while sibling env: stays valid.
check_flow_run_expr() {
  local case_name="$1"
  local step_yaml="$2"
  local fixture_flow="${tmpdir}/flow-run-${case_name}"
  local out
  make_fixture "${fixture_flow}"
  cat > "${fixture_flow}/.github/workflows/flow-run.yml" <<EOF
name: Flow run expression (${case_name})

on:
  workflow_dispatch:

jobs:
  check:
    runs-on: ubuntu-24.04
    steps:
      ${step_yaml}
EOF
  if out="$("${fixture_flow}/tests/validate.sh" 2>&1)"; then
    echo "${out}" >&2
    fail "flow-mapping run: case '${case_name}' should fail validation"
  fi
  grep -Fq 'run: scripts must read expressions from env:' <<< "${out}" \
    || fail "expected run: interpolation failure for '${case_name}', got: ${out}"
}

check_flow_run_expr "double-quoted" "- { name: Bad, run: \"echo \${{ github.event_name }}\" }"
check_flow_run_expr "single-quoted" "- { name: Bad, run: 'echo \${{ github.event_name }}' }"
check_flow_run_expr "quoted-hash" "- { name: \"issue #1\", run: \"echo \${{ github.event_name }}\" }"
check_flow_run_expr "quoted-key" "- { name: Bad, \"run\": \"echo \${{ github.event_name }}\" }"
check_flow_run_expr "unquoted" "- { name: Bad, run: echo \${{ github.event_name }} }"

fixture_flow_safe="${tmpdir}/flow-run-safe"
make_fixture "${fixture_flow_safe}"
cat > "${fixture_flow_safe}/.github/workflows/flow-run-safe.yml" <<'EOF'
name: Safe flow run with sibling env

on:
  workflow_dispatch:

jobs:
  check:
    runs-on: ubuntu-24.04
    steps:
      - { name: Safe, run: 'echo "$E"', env: { E: "${{ github.event_name }}" } }
      - { name: "note, run: ${{ github.event_name }}", run: 'echo ok' }
EOF

if ! output="$("${fixture_flow_safe}/tests/validate.sh" 2>&1)"; then
  echo "${output}" >&2
  fail "safe flow-mapping run: with sibling env: or quoted name should pass validation"
fi

echo "validate.sh regression tests passed"
