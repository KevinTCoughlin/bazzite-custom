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

# Whole-line matches: a substring check would accept repo_gpgcheck=1 or a
# comment while gpgcheck itself is off.
grep -Fxq 'skip_if_unavailable=False' repos/wezterm-nightly.repo \
  || fail "the WezTerm repository must fail closed"
grep -Fxq 'gpgcheck=1' repos/wezterm-nightly.repo \
  || fail "WezTerm RPM signature checking must remain enabled"
grep -Fxq 'gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-wezterm-nightly' repos/wezterm-nightly.repo \
  || fail "the WezTerm key must be vendored"

# Every section of every repo file sets gpgcheck=1 and nothing else, and every
# gpgkey entry (including multi-URL lists and indented continuations) points to
# a vendored key directly under /etc/pki/rpm-gpg/. dnf reads keys
# case-insensitively and accepts False, no and off as well as 0.
repo_gpg_problems="$(
  awk '
    function check_keys(file, lineno, val,    n, i, items, item) {
      n = split(val, items, /[[:space:],]+/)
      for (i = 1; i <= n; i++) {
        item = items[i]
        if (item == "") { continue }
        has_key = 1
        if (item !~ /^file:\/\/\/etc\/pki\/rpm-gpg\/[A-Za-z0-9][A-Za-z0-9._+-]*$/) {
          print file ":" lineno ": key not vendored: " item
        }
      }
    }
    function finish(file) {
      if (section != "") {
        if (!checked) { print file ": " section ": no gpgcheck=1" }
        if (!has_key) { print file ": " section ": no vendored gpgkey" }
      }
    }
    FNR == 1 {
      finish(prev_file)
      prev_file = FILENAME
      section = ""
      checked = 0
      has_key = 0
      in_gpgkey = 0
    }
    /^[[:space:]]*($|[#;])/ { next }
    /^[[:space:]]*\[/ {
      finish(FILENAME)
      section = $0
      checked = 0
      has_key = 0
      in_gpgkey = 0
      next
    }
    in_gpgkey && /^[[:space:]]+/ {
      check_keys(FILENAME, FNR, $0)
      next
    }
    {
      in_gpgkey = 0
      key = $0
      sub(/^[[:space:]]+/, "", key)
      eq = index(key, "=")
      if (eq == 0) { next }
      name = tolower(substr(key, 1, eq - 1))
      gsub(/[[:space:]]/, "", name)
      val = substr(key, eq + 1)
    }
    name == "gpgcheck" {
      norm = tolower(val)
      gsub(/[[:space:]]/, "", norm)
      if (norm == "1") { checked = 1 } else { print FILENAME ":" FNR ": " $0 }
    }
    name == "gpgkey" {
      in_gpgkey = 1
      check_keys(FILENAME, FNR, val)
    }
    END { finish(prev_file) }
  ' repos/*.repo
)"
if [[ -n "${repo_gpg_problems}" ]]; then
  echo "${repo_gpg_problems}" >&2
  fail "every repository must keep gpgcheck=1 and a vendored key"
fi

# One primary key with the reviewed fingerprint. Checking only the first one
# would let a key appended to the file be trusted for WezTerm packages too.
primary_fingerprints="$(
  gpg --show-keys --with-colons repos/keys/RPM-GPG-KEY-wezterm-nightly 2>/dev/null \
    | awk -F: '$1 == "pub" { want = 1; next } $1 == "fpr" && want { print $10; want = 0 }'
)"
[[ "${primary_fingerprints}" == "FD909B6288A84250AD58020FA69891C5CEA2757D" ]] \
  || fail "the vendored WezTerm key file must hold exactly the reviewed key"

shopt -s nullglob
workflow_files=(.github/workflows/*.yml .github/workflows/*.yaml)
shopt -u nullglob

# Every remote action must name a full 40-character commit SHA. Matching only
# known-bad refs would let tags such as @v4.8.0 or other branch names through,
# and an unanchored match would let a trailing comment spoof a pinned ref.
unpinned_uses=""
if [[ "${#workflow_files[@]}" -gt 0 ]]; then
  unpinned_uses="$(
    awk '
      function is_hex(s, n) {
        return length(s) == n && s ~ /^[0-9a-f]+$/
      }
      function is_pinned(val,    inner, idx, ref, sha) {
        if (val ~ /^".*"$/) {
          inner = substr(val, 2, length(val) - 2)
        } else if (val ~ /^\047.*\047$/) {
          inner = substr(val, 2, length(val) - 2)
        } else if (val ~ /^["\047]/ || val ~ /["\047]$/) {
          return 0
        } else {
          inner = val
        }
        if (inner == "" || inner ~ /[[:space:]"\047]/) { return 0 }
        if (inner ~ /^\.\//) {
          return length(inner) > 2 && inner !~ /(^|\/)\.\.(\/|$)/
        }
        if (inner ~ /^docker:\/\//) {
          idx = index(inner, "@sha256:")
          if (idx <= 10) { return 0 }
          sha = substr(inner, idx + 8)
          return is_hex(sha, 64)
        }
        idx = index(inner, "@")
        if (idx <= 1) { return 0 }
        ref = substr(inner, idx + 1)
        return is_hex(ref, 40)
      }
      function strip_comment(s,    i, n, ch, prev, quote) {
        n = length(s)
        quote = ""
        prev = ""
        for (i = 1; i <= n; i++) {
          ch = substr(s, i, 1)
          if (quote == "\047") {
            if (ch == "\047") {
              if (substr(s, i + 1, 1) == "\047") { i++; continue }
              quote = ""
            }
          } else if (quote == "\"") {
            if (ch == "\\") { i++; continue }
            if (ch == "\"") { quote = "" }
          } else if (ch == "\047" || ch == "\"") {
            quote = ch
          } else if (ch == "#" && (i == 1 || prev ~ /[[:space:]]/)) {
            return substr(s, 1, i - 1)
          }
          prev = ch
        }
        return s
      }
      {
        line = strip_comment($0)
      }
      line ~ /^[[:space:]]*$/ { next }
      line ~ /^[[:space:]]*(-[[:space:]]+)?("uses"|\047uses\047|uses)[[:space:]]*:/ {
        val = line
        sub(/^[[:space:]]*(-[[:space:]]+)?("uses"|\047uses\047|uses)[[:space:]]*:[[:space:]]*/, "", val)
        sub(/[[:space:]]+$/, "", val)
        if (!is_pinned(val)) { print FILENAME ":" FNR ": " $0 }
        next
      }
      index(line, "{") > 0 {
        rest = line
        while (match(rest, /[{,][[:space:]]*("uses"|\047uses\047|uses)[[:space:]]*:/)) {
          rest = substr(rest, RSTART + RLENGTH)
          sub(/^[[:space:]]*/, "", rest)
          val = rest
          sub(/[[:space:]]*[,}].*$/, "", val)
          sub(/[[:space:]]+$/, "", val)
          if (!is_pinned(val)) { print FILENAME ":" FNR ": " $0; break }
        }
      }
    ' "${workflow_files[@]}"
  )"
fi
if [[ -n "${unpinned_uses}" ]]; then
  echo "${unpinned_uses}" >&2
  fail "GitHub Actions must be pinned to immutable commit SHAs"
fi

privileged_triggers=""
if [[ "${#workflow_files[@]}" -gt 0 ]]; then
  privileged_triggers="$(
    awk '
      function has_privileged(text) {
        return text ~ /(^|[^A-Za-z0-9_-])(pull_request_target|workflow_run)([^A-Za-z0-9_-]|$)/
      }
      function strip_comment(s,    i, n, ch, prev, quote) {
        n = length(s)
        quote = ""
        prev = ""
        for (i = 1; i <= n; i++) {
          ch = substr(s, i, 1)
          if (quote == "\047") {
            if (ch == "\047") {
              if (substr(s, i + 1, 1) == "\047") { i++; continue }
              quote = ""
            }
          } else if (quote == "\"") {
            if (ch == "\\") { i++; continue }
            if (ch == "\"") { quote = "" }
          } else if (ch == "\047" || ch == "\"") {
            quote = ch
          } else if (ch == "#" && (i == 1 || prev ~ /[[:space:]]/)) {
            return substr(s, 1, i - 1)
          }
          prev = ch
        }
        return s
      }
      FNR == 1 { in_on = 0 }
      {
        line = strip_comment($0)
      }
      line ~ /^[[:space:]]*$/ { next }
      line ~ /^[\047"]?on[\047"]?[[:space:]]*:/ {
        in_on = 1
        rest = line
        sub(/^[\047"]?on[\047"]?[[:space:]]*:/, "", rest)
        if (has_privileged(rest)) { print FILENAME ":" FNR ": " $0 }
        next
      }
      in_on {
        if (line ~ /^[^[:space:]-]/) {
          in_on = 0
          next
        }
        if (has_privileged(line)) { print FILENAME ":" FNR ": " $0 }
      }
    ' "${workflow_files[@]}"
  )"
fi
if [[ -n "${privileged_triggers}" ]]; then
  echo "${privileged_triggers}" >&2
  fail "workflows must not run privileged on pull_request_target or workflow_run"
fi

# Expressions expand before the shell parses a run: script, so untrusted values
# such as branch names or PR titles must reach scripts through env: instead.
run_expressions=""
if [[ "${#workflow_files[@]}" -gt 0 ]]; then
  run_expressions="$(
    awk '
      function flow_run_has_expr(s,    i, n, ch, prev, quote, after, start, next_ch, val, j, c2) {
        n = length(s)
        quote = ""
        prev = ""
        for (i = 1; i <= n; i++) {
          ch = substr(s, i, 1)
          if (quote == "\047") {
            if (ch == "\047") {
              if (substr(s, i + 1, 1) == "\047") { i++; continue }
              quote = ""
            }
            prev = ch
            continue
          }
          if (quote == "\"") {
            if (ch == "\\") { i++; continue }
            if (ch == "\"") { quote = "" }
            prev = ch
            continue
          }
          if (ch == "\047" || ch == "\"") {
            quote = ch
            prev = ch
            continue
          }
          if (ch == "#" && (i == 1 || prev ~ /[[:space:]]/)) {
            return 0
          }
          if (ch == "{" || ch == ",") {
            after = substr(s, i + 1)
            if (match(after, /^[[:space:]]*("run"|\047run\047|run)[[:space:]]*:/)) {
              start = i + 1 + RLENGTH
              after = substr(s, start)
              sub(/^[[:space:]]*/, "", after)
              next_ch = substr(after, 1, 1)
              val = ""
              if (next_ch == "\"" || next_ch == "\047") {
                val = next_ch
                for (j = 2; j <= length(after); j++) {
                  c2 = substr(after, j, 1)
                  val = val c2
                  if (next_ch == "\"" && c2 == "\\" && j < length(after)) {
                    j++
                    val = val substr(after, j, 1)
                    continue
                  }
                  if (next_ch == "\047" && c2 == "\047" && substr(after, j + 1, 1) == "\047") {
                    j++
                    val = val "\047"
                    continue
                  }
                  if (c2 == next_ch) { break }
                }
              } else {
                val = after
                sub(/[[:space:]]*[,}].*$/, "", val)
              }
              if (index(val, "${{") > 0) { return 1 }
            }
          }
          prev = ch
        }
        return 0
      }
      FNR == 1 { in_run = 0 }
      in_run {
        if ($0 ~ /^[[:space:]]*$/) { next }
        match($0, /^[[:space:]]*/)
        if (RLENGTH > run_indent) {
          if (index($0, "${{") > 0) { print FILENAME ":" FNR ": " $0 }
          next
        }
        in_run = 0
      }
      /^[[:space:]]*(-[[:space:]]+)?("run"|\047run\047|run)[[:space:]]*:/ {
        match($0, /^[[:space:]]*(-[[:space:]]+)?/)
        run_indent = RLENGTH
        in_run = 1
        if (index($0, "${{") > 0) { print FILENAME ":" FNR ": " $0 }
        next
      }
      index($0, "{") > 0 && flow_run_has_expr($0) {
        print FILENAME ":" FNR ": " $0
      }
    ' "${workflow_files[@]}"
  )"
fi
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

# The NextDNS RPM is checked against its pinned SHA-256 before it installs.
# These are literal Containerfile lines, ending in a line continuation.
# shellcheck disable=SC1003,SC2016
checksum_line="$(grep -Fnx '    && test "$(sha256sum /nextdns.rpm)" = "${NEXTDNS_SHA256}  /nextdns.rpm" \' \
  Containerfile | cut -d: -f1 || true)"
# shellcheck disable=SC1003
install_line="$(grep -Fnx '    && dnf5 -y install --nogpgcheck /nextdns.rpm \' Containerfile \
  | cut -d: -f1 || true)"
[[ -n "${checksum_line}" && -n "${install_line}" && "${checksum_line}" -lt "${install_line}" ]] \
  || fail "the NextDNS RPM must be checksum-verified before it is installed"

# The OpenPGP bypass is reserved for that one install line. Anything else that
# mentions gpgcheck (--setopt=gpgcheck=0, --no-gpgchecks, localpkg_gpgcheck)
# outside a comment is rejected.
if grep -Ein 'gpgcheck' Containerfile \
  | grep -Ev '^[0-9]+:[[:space:]]*#' \
  | grep -Fvx "${install_line}:    && dnf5 -y install --nogpgcheck /nextdns.rpm \\"; then
  fail "only the checksum-pinned NextDNS RPM may skip OpenPGP checks"
fi

# Repositories come only from the reviewed files in repos/, never from COPR
# enable, config-manager, ad hoc repo paths or downloaded keys.
if grep -Ein 'copr[[:space:]]+enable|config-manager|addrepo|repofrompath|--import|yum\.repos\.d' \
  Containerfile \
  | grep -Ev '^[0-9]+:COPY repos/[a-z0-9-]+\.repo /etc/yum\.repos\.d/[a-z0-9-]+\.repo$' \
  | grep -Ev '^[0-9]+:[[:space:]]+/etc/yum\.repos\.d/[a-z0-9-]+\.repo( \\)?$'; then
  fail "repositories and keys must come from the vendored files in repos/"
fi
if grep -En '(curl|wget)[^|]*\|[[:space:]]*(sudo[[:space:]]+)?(ba|z|da)?sh' Containerfile; then
  fail "downloaded scripts must not be piped into a shell"
fi

grep -Fxq 'ExecStart=/usr/bin/nextdns run' systemd/nextdns.service \
  || fail "the image must provide deterministic NextDNS systemd integration"
# Without it `nextdns run` ignores /etc/nextdns.conf and runs with no profile.
grep -Fxq 'Environment=SERVICE_RUN_MODE=1' systemd/nextdns.service \
  || fail "the NextDNS unit must run in service mode to read /etc/nextdns.conf"
grep -Fxq 'Before=nss-lookup.target' systemd/nextdns.service \
  || fail "the NextDNS resolver must start before nss-lookup.target"

echo "Static validation passed"
