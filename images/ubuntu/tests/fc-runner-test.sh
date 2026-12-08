#!/usr/bin/env bash
# Tests fc-runner's job path without a microVM: the boot contract's console
# lines. Runs in a throwaway privileged container, with a fake MMDS on
# 169.254.169.254, a fake runner, and /dev/console as a file read the way a
# host reads the serial console:
#
#   docker run --rm --privileged -v "$PWD:/src:ro" ubuntu:24.04 \
#     /src/images/ubuntu/tests/fc-runner-test.sh [fc-runner]
#
# It changes the system it runs on, so it won't run outside a container.
set -euo pipefail

if [[ ! -e /.dockerenv && ! -e /run/.containerenv ]]; then
  echo "fc-runner-test.sh: run this in a throwaway container; see the top of the file" >&2
  exit 1
fi
fc_runner=$(realpath "${1:-$(dirname "$0")/../files/fc-runner}")

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends curl jq python3 iproute2 ca-certificates openssl >/dev/null

# What fc-runner uses in the guest: the runner user and the runner, the smoke
# test, the console and the metadata service. The fake runner notes how it was
# started, then prints what the real one does.
useradd -m runner
install -d -o runner -g runner /home/runner/actions-runner
cat >/home/runner/actions-runner/run.sh <<'EOF'
#!/bin/bash
{
  echo "jitconfig=${ACTIONS_RUNNER_INPUT_JITCONFIG:-}"
  echo "user=$(id -un)"
  echo "node_ca=${NODE_EXTRA_CA_CERTS:-}"
  echo "metadata=$(cat /tmp/mmds.json)"
} >/tmp/runner.started
echo "√ Connected to GitHub"
if [[ $(cat /tmp/runner.mode) == fail ]]; then
  echo "An error occurred: Not configured"
  exit 3
fi
echo "2026-11-25 10:00:00Z: Listening for Jobs"
echo "2026-11-25 10:00:01Z: Listening for Jobs"
echo "2026-11-25 10:00:05Z: Running job: build"
printf 'a last line without a newline'
EOF
chmod 0755 /home/runner/actions-runner/run.sh
install -d /usr/local/libexec/fc-image
printf '#!/bin/sh\necho "smoke: fine"\n' >/usr/local/libexec/fc-image/smoke
chmod 0755 /usr/local/libexec/fc-image/smoke
touch /dev/console
ip addr add 169.254.169.254/32 dev lo
python3 - <<'EOF' &
import http.server

TOKEN = b"test-token"


class MMDS(http.server.BaseHTTPRequestHandler):
    """MMDS version 2: GET / with a token from PUT /latest/api/token."""

    def reply(self, code, body=b""):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_PUT(self):
        if self.path == "/latest/api/token" and self.headers["X-metadata-token-ttl-seconds"]:
            self.reply(200, TOKEN)
        else:
            self.reply(400)

    def do_GET(self):
        if (self.headers["X-metadata-token"] or "").encode() != TOKEN:
            self.reply(401)
        elif self.path != "/" or self.headers["Accept"] != "application/json":
            self.reply(404)
        else:
            with open("/tmp/mmds.json", "rb") as f:
                self.reply(200, f.read())

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer(("169.254.169.254", 80), MMDS).serve_forever()
EOF
until curl -fs -o /dev/null -X PUT -H 'X-metadata-token-ttl-seconds: 1' http://169.254.169.254/latest/api/token; do
  sleep 0.1
done

failures=0
check() { # description expected actual
  if [[ $2 == "$3" ]]; then
    echo "ok    $1"
  else
    printf 'FAIL  %s\n        expected: %s\n        got:      %s\n' "$1" "$2" "$3"
    failures=$((failures + 1))
  fi
}

# run_case <metadata> <runner mode>: runs fc-runner. Sets status, lines
# (fc-runner's console lines, without the prefix) and started (how the runner
# was started).
run_case() {
  printf '%s' "$1" >/tmp/mmds.json
  echo "$2" >/tmp/runner.mode
  : >/dev/console
  rm -f /tmp/runner.started
  status=0
  "$fc_runner" >/dev/null 2>&1 || status=$?
  lines=$(sed -n 's/^fc-runner: //p' /dev/console | paste -sd '|' -)
  started=$(paste -sd ' ' /tmp/runner.started 2>/dev/null || echo "never")
}

echo "== $fc_runner"
echo "-- a job"
run_case '{"runner": {"jitconfig": "abc"}}' listen
check "exits with the runner's status" 0 "$status"
check "console lines" "starting the runner|listening|the runner exited with status 0" "$lines"
check "\"listening\" follows the runner's first \"Listening for Jobs\"" "fc-runner: listening" \
  "$(awk 'found { print; exit } /Listening for Jobs/ { found = 1 }' /dev/console)"
check "a last line without a newline stays a line of its own" yes \
  "$(grep -qx 'a last line without a newline' /dev/console && echo yes || echo no)"
check "the runner gets the JIT config, as the runner user" 'jitconfig=abc user=runner node_ca= metadata={"runner": {"jitconfig": "abc"}}' "$started"

echo "-- a job for a GitHub with a private CA"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout /dev/null \
  -subj /CN=fc-runner-test-ca -days 1 2>/dev/null >/tmp/ca.pem
metadata=$(jq -cn --rawfile ca /tmp/ca.pem '{runner: {jitconfig: "abc", caCerts: $ca}}')
run_case "$metadata" listen
check "exits with the runner's status" 0 "$status"
check "console lines" "trusting the CA certificates in the metadata|starting the runner|listening|the runner exited with status 0" "$lines"
check "the CA is in the system's store" yes \
  "$(grep -qF "$(sed -n 2p /tmp/ca.pem)" /etc/ssl/certs/ca-certificates.crt && echo yes || echo no)"
check "the runner gets NODE_EXTRA_CA_CERTS" "node_ca=/usr/local/share/fc-scaleset/ca-certs.pem" \
  "$(grep -o 'node_ca=[^ ]*' /tmp/runner.started)"

echo "-- two CA certificates"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout /tmp/key.pem \
  -subj /CN=fc-runner-test-ca-2 -days 1 2>/dev/null >/tmp/ca2.pem
metadata=$(jq -cn --rawfile a /tmp/ca.pem --rawfile b /tmp/ca2.pem '{runner: {jitconfig: "abc", caCerts: ($a + "\n" + $b)}}')
rm -f /usr/local/share/ca-certificates/fc-scaleset*
run_case "$metadata" listen
check "exits with the runner's status" 0 "$status"
# Each one by hash in /etc/ssl/certs, as clients that use the directory
# look them up.
for ca in /tmp/ca.pem /tmp/ca2.pem; do
  check "$(openssl x509 -noout -subject -in "$ca") is linked by hash" yes \
    "$([[ -e /etc/ssl/certs/$(openssl x509 -noout -hash -in "$ca").0 ]] && echo yes || echo no)"
done
check "the bundle for Node.js has both" 2 "$(grep -c 'BEGIN CERTIFICATE' /usr/local/share/fc-scaleset/ca-certs.pem)"

# Each of these must stop fc-runner before the runner starts.
bad_ca() { # description caCerts
  run_case "$(jq -cn --arg ca "$2" '{runner: {jitconfig: "abc", caCerts: $ca}}')" listen
  check "$1: exits without starting the runner" "1 never" "$status $started"
  check "$1: console lines" "runner.caCerts isn't PEM certificates of at most 16 KiB" "$lines"
}
echo "-- caCerts that aren't only certificates"
bad_ca "a block that isn't base64" $'-----BEGIN CERTIFICATE-----\nnot base64\n-----END CERTIFICATE-----'
bad_ca "a malformed header" "$(sed 's/BEGIN CERTIFICATE/BEGIN CERTIFICATES/' /tmp/ca.pem)"
bad_ca "a certificate and its private key" "$(cat /tmp/ca2.pem /tmp/key.pem)"
bad_ca "text before a certificate" "$(printf 'note\n'; cat /tmp/ca.pem)"
bad_ca "a block that doesn't parse" $'-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----'
bad_ca "an unfinished block" "$(head -n 3 /tmp/ca.pem)"

echo "-- a job whose runner fails"
run_case '{"runner": {"jitconfig": "abc"}}' fail
check "exits with the runner's status" 3 "$status"
check "console lines" "starting the runner|the runner exited with status 3" "$lines"

echo "-- the smoke test"
run_case '{"smoke": true}' listen
check "exits with the smoke test's status" 0 "$status"
check "console lines" "running the smoke test|smoke test PASS" "$lines"

if ((failures > 0)); then
  echo "$failures checks failed"
  exit 1
fi
echo "all checks passed"
