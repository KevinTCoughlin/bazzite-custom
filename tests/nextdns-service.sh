#!/usr/bin/env bash
# Runs inside the built image as root, with no network:
#   podman run -i --rm --network=none --entrypoint /usr/bin/sh IMAGE \
#     -c 'cp /usr/bin/bash /tmp/systemd && exec /tmp/systemd -s' \
#     < tests/nextdns-service.sh
#
# NextDNS picks its config file by init system and treats PID 1 named systemd
# as systemd, so running the script as a bash copy named systemd matches a
# booted host.
#
# Starts NextDNS with the shipped unit's Environment= and ExecStart= and checks
# that it reads /etc/nextdns.conf, where `nextdns config set` saves the profile.
# `nextdns run` ignores that file unless SERVICE_RUN_MODE=1 is set, so a unit
# without it silently runs with no profile.
set -euo pipefail

unit=/usr/lib/systemd/system/nextdns.service
conf=/etc/nextdns.conf
listen=127.0.0.1:5354

fail() {
  echo "nextdns service test failed: $*" >&2
  exit 1
}

[[ -f "${unit}" ]] || fail "${unit} is missing"
[[ ! -e "${conf}" ]] || fail "the image must not ship ${conf}"

exec_lines="$(grep -c '^ExecStart=' "${unit}" || true)"
[[ "${exec_lines}" == 1 ]] || fail "expected one ExecStart= line, found ${exec_lines}"
exec_line="$(sed -n 's/^ExecStart=//p' "${unit}")"
read -ra exec_start <<< "${exec_line}"
env_lines="$(sed -n 's/^Environment=//p' "${unit}")"
environment=()
while read -ra assignments; do
  environment+=("${assignments[@]}")
done <<< "${env_lines}"

output="$(mktemp)"
trap 'rm -f -- "${output}" "${conf}"' EXIT
printf 'listen %s\n' "${listen}" > "${conf}"

status=0
env -i PATH=/usr/sbin:/usr/bin "${environment[@]}" \
  timeout 5 "${exec_start[@]}" > "${output}" 2>&1 || status=$?
cat -- "${output}"

# 124 means NextDNS was still running when timeout stopped it.
[[ "${status}" == 124 ]] || fail "NextDNS exited early with status ${status}"
grep -Fq "Listening on UDP/${listen}" "${output}" \
  || fail "the unit's NextDNS ignored ${conf}; set Environment=SERVICE_RUN_MODE=1"

echo "NextDNS service reads ${conf}"
