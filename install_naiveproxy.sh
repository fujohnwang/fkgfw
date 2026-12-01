#!/bin/bash
# Standalone installer: no dependency on install.sh or lib/.
if [ -z "${BASH_VERSION:-}" ]; then exec /bin/bash "$0" "$@"; fi
set +o posix

np_paths() {
    NP_DIR=/etc/fkgfw-naiveproxy
    NP_STATE=/var/lib/fkgfw-naiveproxy
    NP_BIN=/usr/local/bin/fkgfw-naiveproxy-caddy
    NP_UNIT=/etc/systemd/system/fkgfw-naiveproxy.service
    NP_SERVICE=fkgfw-naiveproxy.service
    NP_USER=fkgfw-naive
    NP_BACKUPS=/var/backups/fkgfw
}

np_error() { printf '错误: %s\n' "$*" >&2; return 1; }

np_server_arch() {
    case "$(uname -m)" in
        x86_64) echo amd64 ;;
        aarch64|arm64) echo arm64 ;;
        *) np_error '仅支持 Linux x86_64 和 ARM64（aarch64）。'; return 1 ;;
    esac
}

np_dependencies() {
    local tool missing=0
    for tool in curl jq openssl tar xz sha256sum flock ss getent useradd; do
        command -v "$tool" >/dev/null 2>&1 || missing=1
    done
    if [ "$missing" = 1 ]; then
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update && apt-get install -y curl jq openssl tar xz-utils coreutils util-linux iproute2 ca-certificates passwd || return 1
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y curl jq openssl tar xz coreutils util-linux iproute ca-certificates shadow-utils || return 1
        else
            np_error '请先安装 curl jq openssl tar xz coreutils util-linux iproute2 和 CA 证书。'; return 1
        fi
    fi
    for tool in curl jq openssl tar xz sha256sum flock ss getent useradd; do
        command -v "$tool" >/dev/null 2>&1 || { np_error "缺少命令 $tool"; return 1; }
    done
}

np_fetch() {
    curl --proto '=https' --proto-redir '=https' -fLSs --retry 2 \
        --connect-timeout 10 --max-time "${3:-180}" "$1" -o "$2"
}

np_build_arm64() (
    # Build in the installation's private temporary directory, never in /usr/local/go.
    # Explicit exits also work when the caller is checking a failure with `if`.
    work="$1" tag="$2" build="$1/build"
    if ! command -v git >/dev/null 2>&1; then
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update && apt-get install -y git || exit 1
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y git || exit 1
        else np_error 'ARM64 源码构建需要 git。'; exit 1; fi
    fi
    mkdir -p "$build/tmp" "$build/bin" || exit 1
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
    echo "ARM64：按上游 $tag 的源码和补丁构建，首次安装/更新可能需要数分钟..." >&2
    git -c advice.detachedHead=false clone --quiet --depth 1 --single-branch --branch "$tag" \
        https://github.com/klzgrad/forwardproxy.git "$build/forwardproxy" || exit 1
    caddy_version=$(cat "$build/forwardproxy/CADDY_VERSION") || exit 1
    [[ "$caddy_version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { np_error '上游 CADDY_VERSION 无效。'; exit 1; }
    go_series=$(sed -nE 's/^[[:space:]]*go-version: \^([0-9]+\.[0-9]+)\.x[[:space:]]*$/\1/p' "$build/forwardproxy/.github/workflows/build.yml") || exit 1
    [[ "$go_series" =~ ^[0-9]+\.[0-9]+$ ]] || { np_error '上游 Go 构建规则已改变，请更新安装脚本。'; exit 1; }
    git -c advice.detachedHead=false clone --quiet --depth 1 --single-branch --branch "$caddy_version" \
        https://github.com/caddyserver/caddy.git "$build/caddy" || exit 1
    git -C "$build/caddy" apply --check "$build/forwardproxy/caddy-sing-quic-bbrv1.patch" \
        "$build/forwardproxy/caddy-read-idle-timeout.patch" || exit 1
    git -C "$build/caddy" apply "$build/forwardproxy/caddy-sing-quic-bbrv1.patch" \
        "$build/forwardproxy/caddy-read-idle-timeout.patch" || exit 1

    np_fetch 'https://go.dev/dl/?mode=json&include=all' "$build/go-releases.json" || exit 1
    sdk=$(jq -cer --arg series "go$go_series." '[.[] | select(.stable and (.version | startswith($series)))
        | .files[] | select(.os == "linux" and .arch == "arm64" and .kind == "archive")][0] // error("No matching Go SDK")' "$build/go-releases.json") || exit 1
    sdk_file=$(jq -er .filename <<< "$sdk") || exit 1
    sdk_digest=$(jq -er .sha256 <<< "$sdk") || exit 1
    if ! [[ "$sdk_file" =~ ^go[0-9]+\.[0-9]+\.[0-9]+\.linux-arm64\.tar\.gz$ ]] || \
        ! [[ "$sdk_digest" =~ ^[a-f0-9]{64}$ ]]; then
        np_error 'Go ARM64 下载元数据无效。'; exit 1
    fi
    echo "下载并校验构建工具链 $sdk_file ..." >&2
    np_fetch "https://go.dev/dl/$sdk_file" "$build/go.tar.gz" 900 || exit 1
    actual=$(sha256sum "$build/go.tar.gz") || exit 1
    [ "${actual%% *}" = "$sdk_digest" ] || { np_error 'Go 工具链 SHA-256 校验失败。'; exit 1; }
    tar -xzf "$build/go.tar.gz" -C "$build" --no-same-owner || exit 1
    np_fetch https://api.github.com/repos/caddyserver/xcaddy/releases/latest "$build/xcaddy-release.json" || exit 1
    xcaddy_version=$(jq -er 'select(.draft == false and .prerelease == false) | .tag_name' "$build/xcaddy-release.json") || exit 1
    [[ "$xcaddy_version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
    export GOROOT="$build/go" GOPATH="$build/gopath" GOBIN="$build/bin"
    export GOCACHE="$build/cache" GOMODCACHE="$build/modcache" TMPDIR="$build/tmp"
    export GOENV=off GOWORK=off GOTOOLCHAIN=local GOOS=linux GOARCH=arm64 CGO_ENABLED=0
    export GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org GOPRIVATE='' GONOPROXY='' GONOSUMDB=''
    # Limit parallel compilation to reduce peak memory on small VPS instances.
    export GOMAXPROCS=2 GOFLAGS=-p=1
    export PATH="$GOROOT/bin:$PATH"
    cd "$build" || exit 1
    echo "使用 $sdk_file / xcaddy $xcaddy_version 编译 Caddy $caddy_version ..." >&2
    if ! go install "github.com/caddyserver/xcaddy/cmd/xcaddy@$xcaddy_version" > "$work/build.log" 2>&1 || \
        ! "$GOBIN/xcaddy" build "$caddy_version" --output "$work/caddy" \
            --replace "github.com/caddyserver/caddy/v2=$build/caddy" \
            --with "github.com/caddyserver/forwardproxy=$build/forwardproxy" >> "$work/build.log" 2>&1; then
        tail -n 40 "$work/build.log" >&2
        np_error 'ARM64 构建失败，未替换现有服务。请检查网络、可用内存和磁盘空间。'; exit 1
    fi
    cp "$build/forwardproxy/LICENSE" "$work/LICENSE" || exit 1
    jq -n --arg release "$tag" --arg caddy "$caddy_version" --arg sdk "$sdk_file" --arg xcaddy "$xcaddy_version" \
        --arg plugin_commit "$(git -C "$build/forwardproxy" rev-parse HEAD)" \
        --arg caddy_commit "$(git -C "$build/caddy" rev-parse HEAD)" \
        '{arch:"arm64",release:$release,caddy:$caddy,go_sdk:$sdk,xcaddy:$xcaddy,
          plugin_commit:$plugin_commit,caddy_commit:$caddy_commit}' > "$work/build-info.json" || exit 1
)

np_verify_server_binary() {
    local binary="$1" arch="$2" magic machine expected
    magic=$(od -An -tx1 -N6 "$binary" | tr -d ' \n') || return 1
    machine=$(od -An -tx1 -j18 -N2 "$binary" | tr -d ' \n') || return 1
    case "$arch" in amd64) expected=3e00 ;; arm64) expected=b700 ;; *) return 1 ;; esac
    if [ "$magic" != 7f454c460201 ] || [ "$machine" != "$expected" ]; then
        np_error "服务端不是预期的 Linux $arch ELF 程序。"; return 1
    fi
}

np_download_server() {
    local work="$1" tag url digest actual arch
    arch=$(np_server_arch) || return 1
    np_fetch https://api.github.com/repos/klzgrad/forwardproxy/releases/latest "$work/release.json" || return 1
    tag=$(jq -er 'select(.draft == false and .prerelease == false) | .tag_name' "$work/release.json") || return 1
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-naive[0-9]*$ ]] || { np_error '无法识别上游稳定版编号。'; return 1; }
    if [ "$arch" = arm64 ]; then
        np_build_arm64 "$work" "$tag" || return 1
    else
        url=$(jq -er '.assets[] | select(.name == "caddy-forwardproxy-naive.tar.xz") | .browser_download_url' "$work/release.json") || return 1
        [ "$url" = "https://github.com/klzgrad/forwardproxy/releases/download/$tag/caddy-forwardproxy-naive.tar.xz" ] || return 1
        digest=$(jq -er '.assets[] | select(.name == "caddy-forwardproxy-naive.tar.xz") | .digest' "$work/release.json") || return 1
        [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || { np_error '上游缺少 SHA-256，停止安装。'; return 1; }
        echo "下载 Naive 服务端 $tag（Linux x86_64）..." >&2
        np_fetch "$url" "$work/server.tar.xz" || return 1
        actual=$(sha256sum "$work/server.tar.xz") || return 1
        [ "${actual%% *}" = "${digest#sha256:}" ] || { np_error '服务端 SHA-256 校验失败。'; return 1; }
        # Extract exactly one file; never unpack upstream paths into the filesystem.
        tar -xJOf "$work/server.tar.xz" caddy-forwardproxy-naive/caddy > "$work/caddy" || return 1
        tar -xJOf "$work/server.tar.xz" caddy-forwardproxy-naive/LICENSE > "$work/LICENSE" || return 1
        jq -n --arg release "$tag" --arg digest "$digest" \
            '{arch:"amd64",release:$release,asset_sha256:$digest}' > "$work/build-info.json" || return 1
    fi
    np_verify_server_binary "$work/caddy" "$arch" || return 1
    chmod 755 "$work/caddy" || return 1
    "$work/caddy" version || return 1
    "$work/caddy" list-modules > "$work/modules" || return 1
    grep -Fxq http.handlers.forward_proxy "$work/modules" || { np_error '程序不包含 Naive forwardproxy 插件。'; return 1; }
    printf '%s\n' "$tag" > "$work/version"
}

np_prompt() {
    local domain port
    echo '域名的 A/AAAA 必须全部指向本机；Cloudflare 请设为灰云「仅 DNS」。' >&2
    while true; do
        read -r -p 'NaiveProxy 自有域名: ' domain || return 1
        if jq -en --arg value "$domain" '$value | length <= 253 and test("^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\.)+[A-Za-z]{2,63}$")' >/dev/null; then
            NP_DOMAIN=$(printf '%s' "$domain" | tr '[:upper:]' '[:lower:]')
            break
        fi
        echo '请输入完整域名，不含协议、路径、通配符或 IP。' >&2
    done
    while true; do
        read -r -p 'HTTPS 端口 [默认 443]: ' port || return 1
        port=${port:-443}
        if [[ "$port" =~ ^[0-9]{1,5}$ ]] && [ "$((10#$port))" -ge 1 ] && [ "$((10#$port))" -le 65535 ] && [ "$((10#$port))" -ne 80 ]; then
            NP_PORT=$((10#$port)); break
        fi
        echo '端口应为 1–65535，且不能使用证书验证所需的 TCP 80。' >&2
    done
}

np_ip_key() {
    jq -Rr 'ascii_downcase | if contains(":") then
      split("::") as $s
      | ($s[0] | split(":") | map(select(length > 0))) as $l
      | (($s[1] // "") | split(":") | map(select(length > 0))) as $r
      | (if ($s | length) == 2 then $l + [range(0; 8 - ($l | length) - ($r | length)) | "0"] + $r else $l end)
      | map(sub("^0+"; "") | if . == "" then "0" else . end) | join(":") else . end'
}

np_verify_dns() {
    local domain="$1" kind response values records='' known='' family value
    for kind in A AAAA; do
        response=$(curl --proto '=https' -fsS --connect-timeout 5 --max-time 15 --get \
            --data-urlencode "name=$domain" --data-urlencode "type=$kind" https://dns.google/resolve) || return 1
        values=$(jq -er 'if .Status == 0 then [.Answer[]? | select(.type == 1 or .type == 28) | .data] | join("\n") else error("DNS lookup failed") end' <<< "$response") || return 1
        records="${records}${values}"$'\n'
    done
    records=$(printf '%s' "$records" | sed '/^$/d' | np_ip_key | sort -u)
    [ -n "$records" ] || { np_error '域名没有公网 A/AAAA 记录。'; return 1; }
    for family in 4 6; do
        if value=$(curl -"$family"fsS --connect-timeout 5 --max-time 8 https://api.ipify.org 2>/dev/null); then
            known="${known}${value}"$'\n'
        fi
    done
    if [[ "${SERVER_ADDRESS:-}" =~ ^[0-9a-fA-F:.]+$ ]]; then known="${known}${SERVER_ADDRESS}"$'\n'; fi
    known=$(printf '%s' "$known" | sed '/^$/d' | np_ip_key | sort -u)
    [ -n "$known" ] || { np_error '无法探测公网 IP，可用 SERVER_ADDRESS 指定。'; return 1; }
    while IFS= read -r value; do
        grep -Fxq -- "$value" <<< "$known" || {
            np_error 'A/AAAA 未全部指向本机。请关闭橙云，修正错误记录或无效 AAAA 后重试。'; return 1;
        }
    done <<< "$records"
}

np_check_ports() {
    local port listeners
    for port in 80 "$NP_PORT"; do
        listeners=$(ss -H -ltn "sport = :$port") || return 1
        [ -z "$listeners" ] || { np_error "TCP $port 已被占用，请选择其他代理端口或使用空闲服务器。不会停止现有服务。"; return 1; }
    done
    # sing-box only binds HTTP-01 while issuing/renewing: ss alone misses it.
    if [ -f /etc/sing-box/config.json ]; then
        jq -e . /etc/sing-box/config.json >/dev/null || { np_error '无法检查现有 sing-box 的证书配置。'; return 1; }
        if jq -e 'any(.certificate_providers[]?; .type == "acme" and (.disable_http_challenge != true) and (.dns01_challenge == null))
          or any(.inbounds[]?; .tls.acme.enabled == true and (.tls.acme.disable_http_challenge != true) and (.tls.acme.dns01_challenge == null))' /etc/sing-box/config.json >/dev/null; then
            np_error '现有 sing-box 使用 TCP 80 签发/续期证书；此独立脚本也需要独占 TCP 80，请使用另一台服务器。'; return 1
        fi
    fi
}

np_render_caddy() {
    local domain="$1" port="$2" username="$3" password="$4"
    cat <<EOF
{
    admin off
    persist_config off
    auto_https disable_redirects
    order forward_proxy before file_server
    log {
        exclude http.log.error
    }
    servers {
        protocols h1 h2
    }
}
:$port, $domain:$port {
    tls {
        issuer acme {
            dir https://acme-v02.api.letsencrypt.org/directory
            disable_tlsalpn_challenge
        }
    }
    encode gzip
    forward_proxy {
        basic_auth $username $password
        hide_ip
        hide_via
        probe_resistance
    }
    file_server {
        root $NP_DIR/www
    }
}
http://$domain {
    redir https://$domain:$port{uri} permanent
}
EOF
}

np_render_unit() {
    cat <<EOF
[Unit]
Description=NaiveProxy (Caddy forwardproxy)
Wants=network-online.target
After=network-online.target
[Service]
Type=simple
User=$NP_USER
Group=$NP_USER
ExecStart=$NP_BIN run --config $NP_DIR/Caddyfile --adapter caddyfile
Environment=XDG_DATA_HOME=$NP_STATE
Environment=XDG_CONFIG_HOME=$NP_STATE
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$NP_STATE
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
UMask=0077
[Install]
WantedBy=multi-user.target
EOF
}

np_installed() {
    [ -f "$NP_DIR/install.json" ] && jq -e '.managed_by == "fkgfw-naiveproxy-v1"' "$NP_DIR/install.json" >/dev/null
}

np_check_paths() {
    local entry fragment drops
    for entry in "$NP_DIR" "$NP_STATE" "$NP_BIN" "$NP_UNIT"; do
        [ ! -L "$entry" ] || { np_error "拒绝写入符号链接 $entry"; return 1; }
    done
    if np_installed; then
        if [ ! -f "$NP_UNIT" ] || [ ! -x "$NP_BIN" ] || [ ! -f "$NP_DIR/Caddyfile" ] || [ ! -f "$NP_DIR/client.json" ]; then
            np_error 'NaiveProxy 安装不完整，请先检查安装目录与服务文件。'; return 1;
        fi
        fragment=$(systemctl show "$NP_SERVICE" -p FragmentPath --value) || return 1
        drops=$(systemctl show "$NP_SERVICE" -p DropInPaths --value) || return 1
        if [ "$fragment" != "$NP_UNIT" ] || [ -n "$drops" ]; then
            np_error 'NaiveProxy 服务存在其他加载路径或覆盖配置，请先检查。'; return 1;
        fi
    else
        for entry in "$NP_DIR" "$NP_STATE" "$NP_BIN" "$NP_UNIT"; do
            if [ -e "$entry" ]; then np_error "已有未识别路径 $entry，停止安装。"; return 1; fi
        done
        fragment=$(systemctl show "$NP_SERVICE" -p FragmentPath --value) || return 1
        [ -z "$fragment" ] || { np_error '存在同名服务，停止安装。'; return 1; }
        if id "$NP_USER" >/dev/null 2>&1; then
            # A failed first install may leave the dedicated, unprivileged account.
            getent passwd "$NP_USER" | awk -F: -v home="$NP_STATE" \
                '$3 != 0 && $6 == home && $7 == "/usr/sbin/nologin" {ok=1} END {exit !ok}' || {
                np_error "已有用户 $NP_USER 不符合专用服务账号设置。"; return 1;
            }
            [ "$(id -gn "$NP_USER")" = "$NP_USER" ] || return 1
        fi
    fi
}

np_wait_ready() {
    local domain="$1" port="$2" deadline=$((SECONDS + 180))
    echo '等待 HTTPS 证书和站点就绪（最长约 180 秒）...'
    while [ "$SECONDS" -lt "$deadline" ]; do
        systemctl is-active --quiet "$NP_SERVICE" || return 1
        if curl --noproxy '*' --proto '=https' -fsS --connect-timeout 3 --max-time 5 \
            --resolve "$domain:$port:127.0.0.1" "https://$domain:$port/" -o /dev/null 2>/dev/null; then return 0; fi
        sleep 3
    done
    np_error '证书或 HTTPS 验证失败。请检查 DNS、CAA、安全组 TCP 80 和代理端口。'
}

# Snapshot before mutation; failed first installs and updates both roll back.
np_apply() (
    set -e
    umask 077
    work="$1" updating="$2" active=0 enabled=0 changed=0 backup=''
    if [ "$updating" = 1 ]; then
        systemctl is-active --quiet "$NP_SERVICE" && active=1
        systemctl is-enabled --quiet "$NP_SERVICE" && enabled=1
    fi
    install -d -m 700 "$NP_BACKUPS"
    backup=$(mktemp -d "$NP_BACKUPS/naiveproxy.XXXXXX")
    if [ "$updating" = 1 ]; then
        cp -a "$NP_DIR" "$backup/config"
        cp -p "$NP_BIN" "$backup/caddy"
        cp -p "$NP_UNIT" "$backup/service"
    fi
    # Invoked indirectly by the EXIT trap.
    # shellcheck disable=SC2317
    np_rollback() {
        local result=$? restored=1
        trap - EXIT
        if [ "$result" -ne 0 ] && [ "$changed" = 1 ]; then
            echo "安装未完成，正在回滚；备份与失败日志: $backup" >&2
            journalctl -u "$NP_SERVICE" -n 60 --no-pager > "$backup/service.log" 2>&1 || true
            systemctl stop "$NP_SERVICE" || true
            if [ "$updating" = 1 ]; then
                if ! cp -p "$backup/caddy" "$NP_BIN.restore" || ! mv -f "$NP_BIN.restore" "$NP_BIN"; then restored=0; fi
                cp -p "$backup/service" "$NP_UNIT" || restored=0
                cp -a "$backup/config/." "$NP_DIR/" || restored=0
                # Older installs have no build metadata; do not leave the failed candidate's provenance behind.
                if [ ! -e "$backup/config/build-info.json" ]; then rm -f "$NP_DIR/build-info.json" || restored=0; fi
            else
                systemctl disable "$NP_SERVICE" >/dev/null 2>&1 || true
                # Keep any issued certs and the failed configuration in the backup.
                [ ! -d "$NP_DIR" ] || mv "$NP_DIR" "$backup/failed-config" || true
                [ ! -d "$NP_STATE" ] || mv "$NP_STATE" "$backup/failed-state" || true
                rm -f "$NP_BIN" "$NP_UNIT"
            fi
            systemctl daemon-reload || true
            if [ "$updating" = 1 ]; then
                if [ "$enabled" = 1 ]; then systemctl enable "$NP_SERVICE" >/dev/null || true; else systemctl disable "$NP_SERVICE" >/dev/null 2>&1 || true; fi
                if [ "$restored" = 0 ]; then
                    echo "错误: 自动恢复文件失败，服务保持停止；请根据 $backup 手动恢复。" >&2
                elif [ "$active" = 1 ]; then
                    systemctl start "$NP_SERVICE" || echo '错误: 旧版本已恢复，但服务未能启动，请检查服务日志。' >&2
                fi
            fi
        fi
        exit "$result"
    }
    trap np_rollback EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    changed=1
    if [ "$updating" = 0 ]; then
        if ! id "$NP_USER" >/dev/null 2>&1; then
            useradd --system --user-group --home-dir "$NP_STATE" --no-create-home --shell /usr/sbin/nologin "$NP_USER"
        fi
        install -d -m 750 -o root -g "$NP_USER" "$NP_DIR"
        install -d -m 700 -o "$NP_USER" -g "$NP_USER" "$NP_STATE"
        install -d -m 755 "$NP_DIR/www"
        install -m 640 -o root -g "$NP_USER" "$work/Caddyfile" "$NP_DIR/Caddyfile"
        install -m 600 "$work/client.json" "$NP_DIR/client.json"
        install -m 600 "$work/install.json" "$NP_DIR/install.json"
        printf '%s\n' '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Welcome</title><body><main><h1>Welcome</h1><p>This website is ready.</p></main></body></html>' > "$NP_DIR/www/index.html"
        chmod 644 "$NP_DIR/www/index.html"
        install -m 644 "$work/service" "$NP_UNIT"
    fi
    install -d -m 755 "$(dirname "$NP_BIN")"
    install -m 755 "$work/caddy" "$NP_BIN.new"
    mv -f "$NP_BIN.new" "$NP_BIN"
    install -m 600 "$work/version" "$NP_DIR/server-version"
    install -m 644 "$work/LICENSE" "$NP_DIR/LICENSE"
    install -m 600 "$work/build-info.json" "$NP_DIR/build-info.json"
    systemctl daemon-reload
    if [ "$updating" = 0 ]; then systemctl enable "$NP_SERVICE"; active=1; fi
    if [ "$active" = 1 ]; then
        systemctl restart "$NP_SERVICE"
        np_wait_ready "$NP_DOMAIN" "$NP_PORT"
    fi
    echo "✓ NaiveProxy 服务端已安装/更新。备份: $backup"
    if [ "$active" = 0 ]; then echo '保留原来的停止状态；启动命令: sudo systemctl start fkgfw-naiveproxy'; fi
)

np_install() (
    set -e
    umask 077
    updating="$1"
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    if [ "$updating" = 1 ]; then
        NP_DOMAIN=$(jq -er '.domain' "$NP_DIR/install.json")
        NP_PORT=$(jq -er '.port' "$NP_DIR/install.json")
        cp "$NP_DIR/Caddyfile" "$work/Caddyfile"
    else
        np_prompt
        np_verify_dns "$NP_DOMAIN"
        np_check_ports
        echo "需要在安全组/防火墙放行 TCP 80 和 TCP $NP_PORT；脚本不修改防火墙。"
        username="naive_$(openssl rand -hex 6)"
        password=$(openssl rand -hex 32)
        np_render_caddy "$NP_DOMAIN" "$NP_PORT" "$username" "$password" > "$work/Caddyfile"
        jq -n --arg proxy "https://$username:$password@$NP_DOMAIN:$NP_PORT" \
            '{listen:"socks://127.0.0.1:1080",proxy:$proxy}' > "$work/client.json"
        jq -n --arg domain "$NP_DOMAIN" --argjson port "$NP_PORT" \
            '{managed_by:"fkgfw-naiveproxy-v1",domain:$domain,port:$port}' > "$work/install.json"
        np_render_unit > "$work/service"
    fi
    np_download_server "$work"
    "$work/caddy" fmt --overwrite "$work/Caddyfile"
    # Adapt validates directive syntax without starting ACME or binding ports.
    "$work/caddy" adapt --config "$work/Caddyfile" --adapter caddyfile > "$work/validated.json"
    np_apply "$work" "$updating"
)

np_client_downloads() (
    set -e
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    echo '官方客户端下载（请保持最新版本）:'
    echo 'https://github.com/klzgrad/naiveproxy/releases/latest'
    if curl --proto '=https' -fsS --connect-timeout 5 --max-time 15 \
        https://api.github.com/repos/klzgrad/naiveproxy/releases/latest -o "$work/client-release.json"; then
        jq -r 'select(.draft == false and .prerelease == false) | .tag_name as $tag | .assets[]
          | select(.name | test("-(linux-(x64|arm64)|mac-(x64-x64|arm64-arm64)|win-(x64|arm64))\\.(tar\\.xz|zip)$"))
          | select(.browser_download_url == ("https://github.com/klzgrad/naiveproxy/releases/download/" + $tag + "/" + .name))
          | "\(.name)\n  \(.browser_download_url)\n  SHA-256: \(.digest // "请查看发布页")"' "$work/client-release.json" || true
    else
        echo '暂时无法列出各平台文件，请打开上面的官方发布页下载。'
    fi
)

np_show_client() {
    np_client_downloads
    cat <<EOF

客户端配置（包含密码，请妥善保管）: $NP_DIR/client.json
EOF
    cat "$NP_DIR/client.json"
    cat <<'EOF'

使用方法:
1. 按客户端系统/CPU 下载并解压官方程序，将上面的 JSON 保存为同目录 config.json。
2. macOS / Linux: chmod +x naive && ./naive config.json
   Windows PowerShell: .\naive.exe config.json
3. 浏览器或支持 SOCKS5 的应用连接 127.0.0.1:1080。
   验证: curl --noproxy '' --proxy socks5h://127.0.0.1:1080 https://example.com/

FlClash/Mihomo 不能直接导入 Naive 节点。需先运行上述客户端，再添加:
  - name: NaiveProxy-local
    type: socks5
    server: 127.0.0.1
    port: 1080
    udp: false
并把 NaiveProxy-local 加入使用中的策略组。使用 TUN 时，需让 naive 程序
连接 VPS 的流量绕过 TUN/代理，避免循环；初次验证可先关闭 TUN。
本配置使用 HTTPS/HTTP2，不提供通用 UDP 转发。

服务状态: sudo systemctl status fkgfw-naiveproxy --no-pager
服务日志: sudo journalctl -u fkgfw-naiveproxy -n 60 --no-pager
再次查看: sudo bash install_naiveproxy.sh --show-client
更新服务端（保留域名/端口/认证信息）: sudo bash install_naiveproxy.sh --update
EOF
}

np_main() {
    local action="${1:-install}"
    if [ "$#" -gt 1 ]; then np_error '每次只接受一个选项。'; return 1; fi
    case "$action" in
        --help|-h)
            echo '用法: sudo bash install_naiveproxy.sh [--show-client|--update]'
            echo '独立 NaiveProxy 安装器；Linux x86_64 / ARM64、systemd、自有域名、空闲 TCP 80 和 HTTPS 端口。'
            echo 'x86_64 下载上游成品；ARM64 自动下载临时 Go 工具链并按上游源码构建。'
            return 0 ;;
        install|--show-client|--update) ;;
        *) np_error "未知选项: $action"; return 1 ;;
    esac
    [ "$(uname -s)" = Linux ] || { np_error '仅支持 Linux。'; return 1; }
    np_server_arch >/dev/null || return 1
    [ "$EUID" = 0 ] || { np_error '请用 sudo bash install_naiveproxy.sh 运行。'; return 1; }
    if [ ! -d /run/systemd/system ] || ! command -v systemctl >/dev/null; then
        np_error '需要运行 systemd 的 Linux。'; return 1
    fi
    np_paths
    np_dependencies
    install -d -m 755 /run/lock
    exec 9>/run/lock/fkgfw-naiveproxy.lock
    flock -n 9 || { np_error '另一个 NaiveProxy 安装器正在运行。'; return 1; }
    np_check_paths
    if np_installed; then
        if [ "$action" = --update ]; then np_install 1; fi
        np_show_client
    else
        [ "$action" = install ] || { np_error '尚未安装，请先不带参数运行脚本。'; return 1; }
        np_install 0
        np_show_client
    fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -euo pipefail
    umask 077
    np_main "$@"
fi
