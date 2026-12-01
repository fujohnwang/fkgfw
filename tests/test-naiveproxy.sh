#!/bin/bash
# Run only in the disposable image built from naiveproxy.Dockerfile.
# /fixtures contains unmodified GitHub release JSON and its matching archives:
# release.json, server.tar.xz, client-release.json, client.tar.xz.
# ARM64 additionally uses client-arm64.tar.xz and arm64-build/ (caddy, LICENSE,
# build-info.json), produced once with the real np_download_server on ARM64.
# Real Caddy/Naive traffic; systemctl is simulated, ACME replaced by a local CA.
set -euo pipefail
export LC_ALL=C.UTF-8
[ -f /.dockerenv ] && [ "$EUID" = 0 ] && [ "${FKGFW_CONTAINER_TEST:-}" = 1 ] || exit 1
cd /work
shellcheck install_naiveproxy.sh
bash -n install_naiveproxy.sh
sh install_naiveproxy.sh --help >/dev/null
source ./install_naiveproxy.sh
np_paths
server_arch=$(np_server_arch)
case "$server_arch" in
    amd64) client_arch=x64; client_archive=/fixtures/client.tar.xz ;;
    arm64) client_arch=arm64; client_archive=/fixtures/client-arm64.tar.xz ;;
esac
work=$(mktemp -d)
finish() {
    local result=$?
    jobs -pr | xargs -r kill 2>/dev/null || true
    systemctl stop fkgfw-naiveproxy.service 2>/dev/null || true
    if [ "$result" = 0 ]; then rm -rf "$work"; else echo "Test diagnostics: $work" >&2; fi
}
trap finish EXIT
mkdir -p "$work/download" "$work/mock" /tmp/naive-test
chmod 755 /tmp/naive-test

# Use real upstream artifacts with the installer's real digest/archive checks.
cat > /tmp/naive-test/fixture.sh <<'SH'
np_fetch() {
    case "$1" in
        https://api.github.com/repos/klzgrad/forwardproxy/releases/latest) cp /fixtures/release.json "$2" ;;
        https://github.com/klzgrad/forwardproxy/releases/download/*/caddy-forwardproxy-naive.tar.xz) cp /fixtures/server.tar.xz "$2" ;;
        *) return 1 ;;
    esac
}
if [ "$(np_server_arch)" = arm64 ]; then
    np_build_arm64() {
        if [ -f /tmp/naive-test/fail-build ]; then return 1; fi
        jq -e --arg tag "$2" '.arch == "arm64" and .release == $tag' /fixtures/arm64-build/build-info.json >/dev/null || return 1
        cp /fixtures/arm64-build/caddy /fixtures/arm64-build/LICENSE /fixtures/arm64-build/build-info.json "$1/"
    }
fi
SH
# shellcheck source=/dev/null
source /tmp/naive-test/fixture.sh
np_download_server "$work/download"
server="$work/download/caddy"
digest=$(jq -r --arg suffix "-linux-$client_arch.tar.xz" '.assets[] | select(.name|endswith($suffix)) | .digest' /fixtures/client-release.json)
actual=$(sha256sum "$client_archive")
[ "${actual%% *}" = "${digest#sha256:}" ]
tag=$(jq -r .tag_name /fixtures/client-release.json)
tar -xJOf "$client_archive" "naiveproxy-$tag-linux-$client_arch/naive" > "$work/naive"
chmod 755 "$work/naive"
"$work/naive" --version

# Reject bad metadata before downloading/executing the package.
(
    np_server_arch() { echo amd64; }
    np_fetch() { jq '.assets[0].digest="sha256:bad"' /fixtures/release.json > "$2"; }
    if np_download_server "$work/download" >/dev/null 2>&1; then exit 1; fi
)

# Reject unsupported hosts and wrong-architecture ELF even with binfmt enabled.
(
    uname() { echo armv7l; }
    if np_server_arch >/dev/null 2>&1; then exit 1; fi
    uname() { echo aarch64; }
    [ "$(np_server_arch)" = arm64 ]
    uname() { echo arm64; }
    [ "$(np_server_arch)" = arm64 ]
)
if [ "$server_arch" = arm64 ]; then wrong_arch=amd64; else wrong_arch=arm64; fi
if np_verify_server_binary "$server" "$wrong_arch" >/dev/null 2>&1; then exit 1; fi

# DNS checks: equivalent IPv6, mismatched AAAA, Cloudflare and missing records.
(
    curl() {
        case "$*" in
            *type=AAAA*) printf '%s\n' "$dns_aaaa" ;;
            *type=A*) printf '%s\n' "$dns_a" ;;
            *-4fsS*) echo 192.0.2.1 ;;
            *-6fsS*) echo 2001:db8::1 ;;
            *) return 1 ;;
        esac
    }
    dns_a='{"Status":0,"Answer":[{"type":1,"data":"192.0.2.1"}]}'
    dns_aaaa='{"Status":0,"Answer":[{"type":28,"data":"2001:0db8:0:0:0:0:0:1"}]}'
    np_verify_dns naive.example.com
    dns_aaaa='{"Status":0,"Answer":[{"type":28,"data":"2001:db8::2"}]}'
    if np_verify_dns naive.example.com >/dev/null 2>&1; then exit 1; fi
    dns_aaaa='{"Status":0}'
    dns_a='{"Status":0,"Answer":[{"type":1,"data":"104.16.1.1"}]}'
    if np_verify_dns naive.example.com >/dev/null 2>&1; then exit 1; fi
    dns_a='{"Status":0}'
    if np_verify_dns naive.example.com >/dev/null 2>&1; then exit 1; fi
)

# Preflight detects dormant sing-box HTTP-01, not just currently bound ports.
mkdir -p /etc/sing-box
printf '%s\n' '{"certificate_providers":[{"type":"acme"}]}' > /etc/sing-box/config.json
NP_PORT=14443
if np_check_ports >/dev/null 2>&1; then exit 1; fi
printf '%s\n' '{"inbounds":[]}' > /etc/sing-box/config.json
np_check_ports
echo 'PASS archive/digest, DNS and ACME conflict checks'

# Test-only trusted CA; production still uses public ACME and strict verification.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=NaiveTestCA \
    -keyout /tmp/naive-test/ca.key -out /tmp/naive-test/ca.pem >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -subj /CN=naive.example.com \
    -keyout /tmp/naive-test/key.pem -out "$work/site.csr" >/dev/null 2>&1
printf '%s\n' 'subjectAltName=DNS:naive.example.com' 'extendedKeyUsage=serverAuth' > "$work/ext"
openssl x509 -req -in "$work/site.csr" -CA /tmp/naive-test/ca.pem -CAkey /tmp/naive-test/ca.key \
    -CAcreateserial -out /tmp/naive-test/cert.pem -days 1 -extfile "$work/ext" >/dev/null 2>&1
cp /tmp/naive-test/ca.pem /usr/local/share/ca-certificates/naive-test.crt
update-ca-certificates >/dev/null 2>&1
mkdir -p /root/.pki/nssdb
certutil -N -d sql:/root/.pki/nssdb --empty-password
certutil -A -d sql:/root/.pki/nssdb -n NaiveTestCA -t 'C,,' -i /tmp/naive-test/ca.pem
printf '%s\n' '127.0.0.1 naive.example.com' >> /etc/hosts

# Start the real server as its dedicated user, using the production routes and
# auth. Only certificate loading changes; no auth or ACL bypasses are introduced.
cat > "$work/mock/systemctl" <<'SH'
#!/bin/bash
set -euo pipefail
test_root=/tmp/naive-test
case "$1" in
    show)
        if [[ "$*" == *FragmentPath* ]] && [ -f /etc/systemd/system/fkgfw-naiveproxy.service ]; then
            echo /etc/systemd/system/fkgfw-naiveproxy.service
        fi ;;
    is-active) [ -f "$test_root/pid" ] && kill -0 "$(cat "$test_root/pid")" 2>/dev/null ;;
    is-enabled) [ -f "$test_root/enabled" ] ;;
    enable) touch "$test_root/enabled" ;;
    disable) rm -f "$test_root/enabled" ;;
    daemon-reload) : ;;
    stop|start|restart)
        if [ -f "$test_root/pid" ]; then
            kill -- "-$(cat "$test_root/pid")" 2>/dev/null || true
            rm -f "$test_root/pid"
            sleep .3
        fi
        if [ "$1" != stop ]; then
            if [ -f "$test_root/fail-start" ]; then rm "$test_root/fail-start"; exit 1; fi
            /usr/local/bin/fkgfw-naiveproxy-caddy adapt --config /etc/fkgfw-naiveproxy/Caddyfile --adapter caddyfile 2>/dev/null |
                jq '.apps.tls = {certificates:{load_files:[{certificate:"/tmp/naive-test/cert.pem",key:"/tmp/naive-test/key.pem"}]}}
                  | .apps.http.servers[] |= (.automatic_https={disable:true})' > "$test_root/runtime.json"
            chown fkgfw-naive:fkgfw-naive "$test_root/key.pem" "$test_root/runtime.json"
            chmod 600 "$test_root/key.pem" "$test_root/runtime.json"
            setsid runuser -u fkgfw-naive -- env XDG_DATA_HOME=/var/lib/fkgfw-naiveproxy XDG_CONFIG_HOME=/var/lib/fkgfw-naiveproxy \
                /usr/local/bin/fkgfw-naiveproxy-caddy run --config "$test_root/runtime.json" 9>&- >> "$test_root/server.log" 2>&1 &
            echo $! > "$test_root/pid"
            sleep .5
            kill -0 "$(cat "$test_root/pid")"
        fi ;;
    *) exit 1 ;;
esac
SH
chmod +x "$work/mock/systemctl"
# The builder's temporary Go PATH must remain confined to its subshell.
# shellcheck disable=SC2031
export PATH="$work/mock:$PATH"

# A child shell retains production errexit behavior even in expect-failure tests.
cat > /tmp/naive-test/run.sh <<'SH'
#!/bin/bash
set -euo pipefail
umask 077
source /work/install_naiveproxy.sh
np_paths
source /tmp/naive-test/fixture.sh
np_verify_dns() { :; }
np_check_paths
np_install "$1"
SH
chmod +x /tmp/naive-test/run.sh
np_check_paths
touch /tmp/naive-test/fail-start
if printf 'naive.example.com\n14443\n' | /tmp/naive-test/run.sh 0 > "$work/failed-install.log" 2>&1; then exit 1; fi
[ ! -e "$NP_BIN" ] && [ ! -e "$NP_UNIT" ] && [ ! -e "$NP_DIR" ] && [ ! -e "$NP_STATE" ]
printf 'naive.example.com\n14443\n' | /tmp/naive-test/run.sh 0
systemd-analyze verify "$NP_UNIT"
[ "$(stat -c %a "$NP_DIR/client.json")" = 600 ]
[ "$(stat -c %a "$NP_DIR/Caddyfile")" = 640 ]
runuser -u fkgfw-naive -- test -r "$NP_DIR/Caddyfile"
if runuser -u nobody -- test -r "$NP_DIR/client.json"; then exit 1; fi
curl --noproxy '*' -fsS https://naive.example.com:14443/ | grep -q Welcome
curl --noproxy '*' -sSI http://naive.example.com/ | grep -qi 'location: https://naive.example.com:14443/'
if np_check_ports >/dev/null 2>&1; then exit 1; fi

# A documentation-only IP on loopback exercises default forwardproxy ACLs
# without allowing private upstreams in the production or test config.
ip address add 198.51.100.10/32 dev lo
mkdir -p "$work/origin"
dd if=/dev/urandom of="$work/origin/payload.bin" bs=1M count=1 status=none
"$server" file-server --root "$work/origin" --listen 198.51.100.10:18080 > "$work/origin.log" 2>&1 &
"$work/naive" "$NP_DIR/client.json" --log > "$work/client.log" 2>&1 &
sleep 1
curl --noproxy '' -fsS --proxy socks5h://127.0.0.1:1080 --max-time 15 \
    http://198.51.100.10:18080/payload.bin -o "$work/received"
cmp "$work/origin/payload.bin" "$work/received"
jq '.listen="socks://127.0.0.1:1081" | .proxy |= sub("https://[^@]+@";"https://wrong:password@")' "$NP_DIR/client.json" > "$work/wrong.json"
"$work/naive" "$work/wrong.json" --log > "$work/wrong.log" 2>&1 &
sleep .3
if curl --noproxy '' -fsS --proxy socks5h://127.0.0.1:1081 --max-time 5 http://198.51.100.10:18080/payload.bin -o /dev/null 2>/dev/null; then exit 1; fi
echo 'PASS first-install rollback, permissions, HTTPS cover site, real Naive 1 MiB transfer and wrong-password rejection'

cp "$NP_DIR/client.json" "$work/client-before"
cp "$NP_DIR/Caddyfile" "$work/caddy-before"
sha256sum "$NP_BIN" > "$work/binary-before"
if [ "$server_arch" = arm64 ]; then
    touch /tmp/naive-test/fail-build
    if /tmp/naive-test/run.sh 1 > "$work/failed-build.log" 2>&1; then exit 1; fi
    rm /tmp/naive-test/fail-build
    sha256sum -c "$work/binary-before" >/dev/null
    cmp "$NP_DIR/client.json" "$work/client-before"
    systemctl is-active --quiet "$NP_SERVICE"
fi
/tmp/naive-test/run.sh 1
cmp "$NP_DIR/client.json" "$work/client-before"
# Simulate an install from before build-info.json existed.
rm "$NP_DIR/build-info.json"
touch /tmp/naive-test/fail-start
if /tmp/naive-test/run.sh 1 > "$work/failed-update.log" 2>&1; then exit 1; fi
sha256sum -c "$work/binary-before" >/dev/null
cmp "$NP_DIR/Caddyfile" "$work/caddy-before"
cmp "$NP_DIR/client.json" "$work/client-before"
[ ! -e "$NP_DIR/build-info.json" ]
systemctl is-active --quiet "$NP_SERVICE"
systemctl is-enabled --quiet "$NP_SERVICE"
curl --noproxy '*' -fsS https://naive.example.com:14443/ -o /dev/null
systemctl stop "$NP_SERVICE"
systemctl disable "$NP_SERVICE"
/tmp/naive-test/run.sh 1
if systemctl is-active --quiet "$NP_SERVICE"; then exit 1; fi
if systemctl is-enabled --quiet "$NP_SERVICE"; then exit 1; fi
cmp "$NP_DIR/client.json" "$work/client-before"
echo 'PASS update preservation, failed-update recovery and stopped/disabled state preservation'

# main's repeat path must not reinstall, regenerate secrets or restart services.
mkdir -p /run/systemd/system
np_client_downloads() { echo 'https://github.com/klzgrad/naiveproxy/releases/latest'; }
np_install() { echo 'Unexpected reinstall' >&2; return 1; }
np_main > "$work/show.txt"
grep -q 'socks://127.0.0.1:1080' "$work/show.txt"
cmp "$NP_DIR/client.json" "$work/client-before"
echo 'PASS repeat invocation and client instructions'
