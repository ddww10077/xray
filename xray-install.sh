#!/usr/bin/env bash

# ==============================================================================
# Xray VLESS + REALITY — Universal Management Script
# ------------------------------------------------------------------------------
# A single interactive script that handles the full lifecycle:
#   - First run  : installs Xray-core with VLESS+REALITY (interactive prompts)
#   - Re-run     : management menu (add/remove clients, uninstall)
#
# Usage:
#   sudo bash xray-install.sh
# ==============================================================================

set -euo pipefail

CONFIG="/etc/xray/config.json"
SERVER_ADDR_FILE="/etc/xray/server.addr"
# Private/local destinations clients must not reach through the proxy
# (server's localhost, LAN/provider networks, cloud metadata 169.254.169.254)
PRIVATE_IPS_JSON='["0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "::1/128", "fc00::/7", "fe80::/10"]'

# ==============================================================================
# Utility functions
# ==============================================================================

# Check whether a previous installation exists.
# Deliberately does not require the service to be enabled: a disabled service
# must not trigger a fresh install that would overwrite keys and clients.
is_xray_installed() {
    [[ -f /usr/local/bin/xray ]] && \
    [[ -f "$CONFIG" ]] && \
    [[ -f /etc/systemd/system/xray.service ]]
}

# Make sure Xray starts at boot; re-enable it if autostart was turned off
ensure_xray_autostart() {
    systemctl is-enabled --quiet xray 2>/dev/null && return 0
    if systemctl enable xray &>/dev/null; then
        echo ">>> 检测到 Xray 开机自启已关闭，现已重新启用。"
    else
        echo "警告：无法启用 Xray 开机自启，请检查服务是否被屏蔽。" >&2
    fi
}

# Resolve the server's public IPv4 address (multiple fallbacks)
detect_public_ip() {
    local url ip
    for url in https://api.ipify.org https://ifconfig.me; do
        ip="$(curl -4fsS --connect-timeout 5 --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
        # Accept only something that looks like an IPv4 address (not an error page)
        if [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
            echo "$ip"; return 0
        fi
    done
    hostname -I 2>/dev/null | awk '{print $1}' || true
}

# Return the server address clients connect to.
# Uses the address saved at install time; for older installs without it,
# auto-detects (or asks) and saves it for next time.
get_server_address() {
    local server=""
    [[ -f "$SERVER_ADDR_FILE" ]] && server="$(head -n1 "$SERVER_ADDR_FILE")"
    if [[ -z "$server" ]]; then
        server="$(detect_public_ip)"
        if [[ -z "$server" ]]; then
            echo "无法自动检测 VPS 公网 IP。" >&2
            read -rp "请输入 VPS 公网 IP 或域名：" server
            [[ -z "$server" ]] && { echo "服务器地址不能为空。" >&2; exit 1; }
        fi
        echo "$server" > "$SERVER_ADDR_FILE"
    fi
    echo "$server"
}

# Generate a random UUID using the best available method
generate_uuid() {
    if command -v uuidgen &>/dev/null; then
        uuidgen
    else
        cat /proc/sys/kernel/random/uuid 2>/dev/null \
            || date +%s%N | sha256sum | cut -c1-32 \
               | sed 's/\(........\)\(....\)\(....\)\(....\)\(............\)/\1-\2-\3-\4-\5/'
    fi
}

# Generate an 8-char hex Short ID that does not collide with existing ones
# $1 — space-separated list of existing Short IDs (optional)
generate_short_id() {
    local existing="${1:-}"
    local sid=""
    for _ in {1..10}; do
        if command -v openssl &>/dev/null; then
            sid="$(openssl rand -hex 4)"
        else
            sid="$(head -c 4 /dev/urandom 2>/dev/null | xxd -p || printf '%08x' $((RANDOM * RANDOM)))"
        fi
        # Return immediately if unique
        if [[ ! " $existing " =~ " $sid " ]]; then
            echo "$sid"; return 0
        fi
    done
    echo "$sid"  # last resort after 10 collisions
}

# Set ownership and permissions on config.json and /etc/xray/ directory
set_config_permissions() {
    local path="${1:-$CONFIG}"
    chown root:xray "$(dirname "$path")"
    chmod 750 "$(dirname "$path")"
    chown root:xray "$path"
    chmod 640 "$path"
}

# Validate an Xray config file; print Xray's output and fail if it is invalid
# $1 — path to config (optional, defaults to $CONFIG)
validate_config() {
    local path="${1:-$CONFIG}" output
    if ! output=$(/usr/local/bin/xray run -test -format json -config "$path" 2>&1); then
        echo "Xray 配置文件校验失败（$path）：" >&2
        echo "$output" >&2
        return 1
    fi
}

# Restart the Xray service and make sure it is actually running
restart_xray() {
    systemctl restart xray
    sleep 2
    if ! systemctl is-active --quiet xray; then
        echo "Xray 服务启动失败，最近的运行日志：" >&2
        journalctl -u xray -n 20 --no-pager >&2 || true
        exit 1
    fi
}

# Check whether the config already blocks private destinations
has_private_block() {
    jq -e '[.routing.rules[]? | select(.outboundTag == "block")] | length > 0' "$CONFIG" &>/dev/null
}

# Add the private-address block to an existing config (older installs):
# tag DNS and outbounds, route Xray's own DNS queries directly (the system
# resolver may be 127.0.0.53 / 127.0.0.11), send private IPs to blackhole.
# freedom uses ForceIP: with UseIP, names Xray's DNS can't resolve (localhost,
# entries from /etc/hosts) fall back to the system resolver and bypass the block.
add_private_block() {
    local tmp
    tmp=$(mktemp)
    jq --argjson ips "$PRIVATE_IPS_JSON" '
        .dns.tag = "dns-internal" |
        .outbounds = ((.outbounds // []) | map(if .protocol == "freedom" then (.tag //= "direct") | .settings.domainStrategy = "ForceIP" else . end)) |
        (if any(.outbounds[]; .tag == "block") then . else .outbounds += [{"tag": "block", "protocol": "blackhole"}] end) |
        .routing.domainStrategy = "IPIfNonMatch" |
        .routing.rules = [
            {"type": "field", "inboundTag": ["dns-internal"], "outboundTag": "direct"},
            {"type": "field", "ip": $ips, "outboundTag": "block"}
        ] + ((.routing.rules // []) | map(select(.outboundTag != "block" and .inboundTag != ["dns-internal"])))
    ' "$CONFIG" > "$tmp"
    validate_config "$tmp" || { rm -f "$tmp"; exit 1; }
    mv "$tmp" "$CONFIG"
    set_config_permissions
    restart_xray
    echo ">>> 已阻止客户端访问服务器本机及内网地址。"
}

# Offer the private-address block if the config does not have it yet
offer_private_block() {
    command -v jq &>/dev/null || return 0
    # Only touch a config Xray accepts; a broken one is reported by start/restart
    validate_config &>/dev/null || return 0
    has_private_block && return 0
    echo ""
    echo "当前配置允许客户端访问服务器本机及内网地址"
    echo "（包括本机服务、内网和云平台元数据地址）。"
    local answer
    read -rp "是否立即阻止访问？[Y/n]：" answer
    [[ "$answer" =~ ^[Nn]$ ]] || add_private_block
}

# Create a dedicated system user/group for the Xray service
ensure_xray_user() {
    if ! id -u xray &>/dev/null; then
        useradd --system --no-create-home --shell /usr/sbin/nologin xray
        echo ">>> 已创建系统用户 xray。"
    fi
}

# Install jq if it is not already present
ensure_jq() {
    command -v jq &>/dev/null && return 0
    echo ">>> Installing jq..."
    if command -v apt &>/dev/null; then
        apt-get update -y && DEBIAN_FRONTEND=noninteractive apt-get install -y jq
    elif command -v dnf &>/dev/null; then
        dnf install -y jq
    elif command -v yum &>/dev/null; then
        yum install -y epel-release && yum install -y jq
    elif command -v pacman &>/dev/null; then
        pacman -Sy --noconfirm jq
    else
        echo "请手动安装 jq。" >&2; exit 1
    fi
}

# Install all required packages for a fresh installation
install_deps() {
    echo -e "\n>>> 正在安装系统依赖..."
    if command -v apt &>/dev/null; then
        apt-get update -y
        DEBIAN_FRONTEND=noninteractive apt-get install -y \
            curl unzip tar uuid-runtime qrencode jq
    elif command -v dnf &>/dev/null; then
        dnf install -y curl unzip tar qrencode jq
    elif command -v yum &>/dev/null; then
        yum install -y curl unzip tar qrencode epel-release
        yum install -y jq
    elif command -v pacman &>/dev/null; then
        pacman -Sy --noconfirm curl unzip tar qrencode jq
    else
        echo "不支持当前系统的软件包管理器，请手动安装依赖。" >&2
        exit 1
    fi
}

# Enable TCP BBR congestion control for better throughput
enable_bbr() {
    if sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null | grep -q '^bbr$'; then
        echo ">>> BBR 拥塞控制已启用。"
    else
        echo -e "\n>>> 正在启用 TCP BBR 拥塞控制..."
        # Use a drop-in: /etc/sysctl.conf is no longer read at boot on newer distros (e.g. Debian 13)
        local bbr_conf="/etc/sysctl.d/99-xray-bbr.conf"
        mkdir -p /etc/sysctl.d
        printf '%s\n' 'net.core.default_qdisc=fq' 'net.ipv4.tcp_congestion_control=bbr' > "$bbr_conf"
        sysctl -p "$bbr_conf"
    fi
}

# Check the REALITY target's TLS 1.3 and HTTP/2 support.
# Redirects are informational only: REALITY connects to the originally entered
# SNI host, so a website redirecting visitors to another hostname does not by
# itself make the original TLS endpoint unsuitable.
check_sni_target() {
    local sni="$1" result http_ver code redirect redirect_host answer
    local problems=()
    echo -e "\n>>> 正在检测 SNI 目标 https://$sni（TLS 1.3、HTTP/2）..."

    # Do not use -L here. We need to test the TLS endpoint for the exact SNI
    # entered by the user, not the destination of its HTTP redirect.
    result="$(curl -sS -o /dev/null --tlsv1.3 --http2 --connect-timeout 5 --max-time 10 \
        -w '%{http_version} %{http_code} %{redirect_url}' "https://$sni/" 2>/dev/null || true)"
    read -r http_ver code redirect <<< "$result"

    if [[ -z "$code" || "$code" == "000" ]]; then
        problems+=("无法建立 TLS 1.3 连接（网站不可访问、DNS/网络错误或不支持 TLS 1.3）")
    else
        [[ "$http_ver" == "2" ]] || problems+=("不支持 HTTP/2（检测结果：HTTP/$http_ver）")

        if [[ -n "${redirect:-}" ]]; then
            redirect_host="${redirect#*://}"
            redirect_host="${redirect_host%%/*}"
            redirect_host="${redirect_host%%:*}"
            if [[ -n "$redirect_host" && "$redirect_host" != "$sni" ]]; then
                echo "提示：$sni 会将访问者跳转到 $redirect_host。"
                echo "      跨域跳转不会被直接判定为检测失败。"
                echo "      REALITY 仍将使用你输入的 SNI：$sni"
            else
                echo "提示：网站返回了 HTTP 跳转，这不会被判定为检测失败。"
            fi
        fi
    fi

    if (( ${#problems[@]} == 0 )); then
        echo ">>> SNI 目标 TLS 检测通过。"
        return 0
    fi

    echo "警告：$sni 存在以下检测问题：" >&2
    printf '   - %s\n' "${problems[@]}" >&2
    echo "如果你了解并接受这些检测警告，可以继续使用自己输入的 SNI。"
    read -rp "仍然继续使用原始 SNI '$sni' 吗？[y/N]：" answer
    [[ "$answer" =~ ^[Yy]$ ]] || { echo "已取消操作，请更换 SNI 域名。" >&2; exit 1; }

    echo "已确认：继续使用原始 SNI '$sni'。脚本不会将其替换为跳转后的域名。"
}

# Build a VLESS+REALITY URI and display it along with a QR code
# Arguments: uuid server public_key short_id sni [network] [xhttp_path]
# network: "tcp" (with XTLS Vision) or "xhttp" (no flow; Vision is not supported)
show_connection_info() {
    local uuid="$1" server="$2" pbk="$3" sid="$4" sni="$5" network="${6:-tcp}" path="${7:-/}"
    local fp="chrome" uri spx
    # spiderX: crawler start path, recommended to differ per client
    spx="%2F$(openssl rand -hex 4 2>/dev/null || generate_short_id)"
    if [[ "$network" == "xhttp" ]]; then
        uri="vless://${uuid}@${server}:443?type=xhttp&encryption=none&security=reality&pbk=${pbk}&sid=${sid}&fp=${fp}&sni=${sni}&spx=${spx}&path=${path//\//%2F}&mode=auto#${sid}-${sni}"
    else
        uri="vless://${uuid}@${server}:443?type=tcp&encryption=none&flow=xtls-rprx-vision&security=reality&pbk=${pbk}&sid=${sid}&fp=${fp}&sni=${sni}&spx=${spx}#${sid}-${sni}"
    fi

    echo ""
    echo "已生成 VLESS + REALITY 节点链接（可复制或扫码导入）："
    echo "$uri"

    if command -v qrencode &>/dev/null; then
        local png="/etc/xray/vless-${uuid}.png"
        qrencode -o "$png" -l H -t png -- "$uri"
        qrencode -t ANSIUTF8 -- "$uri"
        echo -e "\n二维码已保存至：$png"
    else
        echo -e "\n未安装 qrencode，已跳过二维码生成。"
    fi
}

# ==============================================================================
# Fresh installation (interactive)
# ==============================================================================

new_install() {
    echo ""
    echo "欢迎使用 Xray VLESS + REALITY 安装脚本！"
    echo ""

    # ---- Public IP ----
    local server
    local detected input
    detected="$(detect_public_ip)"
    if [[ -n "$detected" ]]; then
        echo "检测到 VPS 公网 IP：$detected"
        read -rp "客户端连接地址（IP 或域名）[$detected]：" input
        server="${input:-$detected}"
    else
        echo "无法自动检测 VPS 公网 IP。" >&2
        read -rp "请输入 VPS 公网 IP 或域名：" server
    fi
    [[ -z "$server" ]] && { echo "服务器地址不能为空。" >&2; exit 1; }

    # ---- SNI domain (required) ----
    local sni
    echo ""
    read -rp "请输入 SNI 域名（例如：www.cloudflare.com）：" sni
    while [[ -z "$sni" ]]; do
        read -rp "SNI 域名不能为空，请重新输入：" sni
    done

    # ---- DNS selection ----
    echo ""
    echo "请选择 Xray 使用的 DNS 服务器："
    echo "   1) 使用系统当前 DNS"
    echo "   2) Google DNS    (8.8.8.8, 8.8.4.4)"
    echo "   3) Cloudflare DNS (1.1.1.1, 1.0.0.1)"
    echo "   4) OpenDNS       (208.67.222.222, 208.67.220.220)"
    echo "   5) Quad9 DNS     (9.9.9.9, 149.112.112.112)"
    echo "   6) AdGuard DNS   (94.140.14.14, 94.140.15.15)"
    local dns_choice dns1 dns2
    read -rp "DNS 选择 [1-6，默认 2]：" dns_choice
    case "${dns_choice:-2}" in
        1)
            dns1="$(grep -m1 '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' || true)"
            dns2="$(grep '^nameserver' /etc/resolv.conf 2>/dev/null | awk 'NR==2{print $2}' || true)"
            if [[ -z "$dns1" ]]; then
                dns1="8.8.8.8"; dns2="8.8.4.4"
                echo "未检测到系统 DNS，自动改用 Google DNS。"
            fi
            ;;
        3)  dns1="1.1.1.1";         dns2="1.0.0.1" ;;
        4)  dns1="208.67.222.222";   dns2="208.67.220.220" ;;
        5)  dns1="9.9.9.9";         dns2="149.112.112.112" ;;
        6)  dns1="94.140.14.14";    dns2="94.140.15.15" ;;
        *)  dns1="8.8.8.8";         dns2="8.8.4.4" ;;
    esac

    # ---- Transport ----
    local transport_choice network xhttp_path=""
    echo ""
    echo "请选择传输方式："
    echo "   1) TCP + XTLS Vision（默认；主流客户端均支持）"
    echo "   2) XHTTP（较新的传输方式，将流量拆分为 HTTP 请求，特征更难识别；"
    echo "      请确认你的客户端支持该传输方式）"
    read -rp "传输方式 [1-2，默认 1]：" transport_choice
    if [[ "${transport_choice:-1}" == "2" ]]; then
        network="xhttp"
        xhttp_path="/$(openssl rand -hex 4 2>/dev/null || generate_short_id)"
    else
        network="tcp"
    fi

    # ---- Confirmation summary ----
    echo ""
    echo "即将使用以下参数安装 Xray VLESS + REALITY："
    echo ""
    echo "   服务器地址：$server"
    echo "   SNI 域名：$sni"
    echo "   DNS 服务器：$dns1${dns2:+, $dns2}"
    echo "   传输方式：$network"
    echo ""
    read -rp "按回车键继续，按 Ctrl+C 取消..."

    # ---- Install system packages ----
    install_deps
    enable_bbr

    # ---- Install pinned Xray-core version (no automatic latest-version lookup) ----
    local xray_version="v26.7.28"
    echo -e "\n>>> 正在安装指定版本的 Xray-core：$xray_version"

    local arch_pkg
    case "$(uname -m)" in
        x86_64|amd64)   arch_pkg="xray-linux-64" ;;
        aarch64|arm64)  arch_pkg="xray-linux-arm64-v8a" ;;
        armv7l|armv6l)  arch_pkg="xray-linux-arm32-v7a" ;;
        *) echo "不支持当前 CPU 架构：$(uname -m)" >&2; exit 1 ;;
    esac

    local tmp_dir
    tmp_dir=$(mktemp -d)
    # Clean up the temp dir even if download/unzip fails and set -e aborts the script
    # shellcheck disable=SC2064  # expand now: tmp_dir is local
    trap "rm -rf '$tmp_dir'" EXIT

    local zip_name="${arch_pkg}.zip"
    local download_url="https://github.com/XTLS/Xray-core/releases/download/${xray_version}/${zip_name}"
    echo ">>> 正在下载 Xray-core ${xray_version}（${arch_pkg}）..."
    curl -fL --connect-timeout 10 --max-time 300 "$download_url" -o "$tmp_dir/$zip_name"

    install -d /usr/local/bin /etc/xray
    unzip -qo "$tmp_dir/$zip_name" -d "$tmp_dir"
    install -m 755 "$tmp_dir/xray" /usr/local/bin/xray
    rm -rf "$tmp_dir"
    trap - EXIT

    # ---- Verify the SNI target site ----
    check_sni_target "$sni"

    # ---- Generate X25519 key pair for REALITY ----
    local key_output private_key public_key
    key_output=$(/usr/local/bin/xray x25519)
    
    # Use $NF (last field) to handle varying output formats across Xray versions
    # Support both old ("Private key: / Public key:") and new ("PrivateKey: / Password:") formats
    private_key=$(echo "$key_output" | awk '/PrivateKey/{print $NF}')
    [[ -z "$private_key" ]] && private_key=$(echo "$key_output" | awk '/Private key:/{print $3}')

    public_key=$(echo "$key_output" | awk '/Password/{print $NF}')
    [[ -z "$public_key" ]] && public_key=$(echo "$key_output" | awk '/Public key:/{print $3}')

    if [[ -z "$private_key" || -z "$public_key" ]]; then
        echo "X25519 密钥生成失败，原始输出如下：" >&2
        echo "$key_output" >&2
        exit 1
    fi

    # Persist public key for future client additions
    echo "$public_key" > /etc/xray/public.key
    echo "$server" > "$SERVER_ADDR_FILE"

    # ---- Generate first client credentials ----
    local uuid short_id
    uuid="$(generate_uuid)"
    short_id="$(generate_short_id)"

    # ---- Write config.json (with DNS section) ----
    local dns_json="\"$dns1\""
    [[ -n "$dns2" ]] && dns_json="\"$dns1\", \"$dns2\""

    # Transport-specific parts: Vision flow for TCP, path/mode for XHTTP
    local client_json xhttp_json=""
    if [[ "$network" == "xhttp" ]]; then
        client_json="{ \"id\": \"$uuid\" }"
        xhttp_json=$'\n        "xhttpSettings": { "path": "'"$xhttp_path"'", "mode": "auto" },'
    else
        client_json="{ \"id\": \"$uuid\", \"flow\": \"xtls-rprx-vision\" }"
    fi

    # ---- Create dedicated service user (needed before setting file permissions) ----
    ensure_xray_user

    cat > "$CONFIG" <<EOF
{
  "dns": {
    "servers": [$dns_json],
    "tag": "dns-internal"
  },
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "port": 443,
      "listen": "0.0.0.0",
      "protocol": "vless",
      "settings": {
        "clients": [
          $client_json
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "$network",$xhttp_json
        "security": "reality",
        "realitySettings": {
          "show": false,
          "minClientVer": "1.0.0",
          "target": "$sni:443",
          "xver": 0,
          "serverNames": [
            "$sni"
          ],
          "privateKey": "$private_key",
          "shortIds": [
            "$short_id"
          ]
        }
      }
    }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      { "type": "field", "inboundTag": ["dns-internal"], "outboundTag": "direct" },
      { "type": "field", "ip": $PRIVATE_IPS_JSON, "outboundTag": "block" }
    ]
  },
  "outbounds": [
    { "tag": "direct", "protocol": "freedom", "settings": { "domainStrategy": "ForceIP" } },
    { "tag": "block", "protocol": "blackhole" }
  ]
}
EOF
    set_config_permissions
    validate_config || exit 1

    # ---- Create systemd unit ----
    cat > /etc/systemd/system/xray.service <<SERVICE
[Unit]
Description=Xray Service (VLESS + REALITY)
Documentation=https://github.com/XTLS/Xray-core
After=network.target nss-lookup.target

[Service]
Type=simple
User=xray
Group=xray
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
ExecStart=/usr/local/bin/xray run -config /etc/xray/config.json
Restart=on-failure
LimitNOFILE=51200

[Install]
WantedBy=multi-user.target
SERVICE

    systemctl daemon-reload
    systemctl enable xray
    restart_xray

    # ---- Display connection info ----
    show_connection_info "$uuid" "$server" "$public_key" "$short_id" "$sni" "$network" "$xhttp_path"

    cat <<EOF

Xray-core VLESS + REALITY 安装完成！

配置文件：$CONFIG
Systemd 服务：xray（运行中）
伪装 SNI：$sni
连接地址：$server
REALITY 公钥：$public_key（已保存至 /etc/xray/public.key）
服务器地址：已保存至 $SERVER_ADDR_FILE
传输方式：$network${xhttp_path:+（路径 $xhttp_path）}
Short ID：$short_id
UUID：$uuid

如需管理客户端或卸载 Xray，请再次运行此脚本。
EOF
}

# ==============================================================================
# Add a new client to the running server
# ==============================================================================

add_client() {
    ensure_jq

    local server
    server="$(get_server_address)"

    # Transport of the existing inbound (tcp or xhttp) decides the client format
    local network xhttp_path
    network="$(jq -r '.inbounds[0].streamSettings.network // "tcp"' "$CONFIG")"
    xhttp_path="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.path // "/"' "$CONFIG")"

    # Generate unique credentials
    local uuid short_id existing_sids
    uuid="$(generate_uuid)"
    existing_sids=$(jq -r '.inbounds[0].streamSettings.realitySettings.shortIds[]? // empty' "$CONFIG" 2>/dev/null | tr '\n' ' ' || echo "")
    short_id="$(generate_short_id "$existing_sids")"

    echo ""
    echo "正在添加新客户端..."
    echo "  UUID：$uuid"
    echo "  Short ID：$short_id"

    # Append client and Short ID atomically (write to temp, then mv)
    local tmp
    tmp=$(mktemp)
    # XHTTP clients have no flow (XTLS Vision works only over TCP)
    jq --arg uid "$uuid" --arg sid "$short_id" --arg net "$network" '
        (.inbounds[0].settings.clients //= []) |
        .inbounds[0].settings.clients += [if $net == "xhttp" then {"id":$uid} else {"id":$uid,"flow":"xtls-rprx-vision"} end] |
        (.inbounds[0].streamSettings.realitySettings.shortIds //= []) |
        .inbounds[0].streamSettings.realitySettings.shortIds += [$sid]
    ' "$CONFIG" > "$tmp"
    validate_config "$tmp" || { rm -f "$tmp"; exit 1; }
    mv "$tmp" "$CONFIG"

    set_config_permissions
    restart_xray

    # Build and display the connection URI
    local pbk sni
    pbk="$(cat /etc/xray/public.key 2>/dev/null || echo "")"
    sni="$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0] // empty' "$CONFIG")"
    [[ -z "$sni" ]] && sni="$(jq -r '.inbounds[0].streamSettings.realitySettings | .target // .dest' "$CONFIG" | cut -d: -f1)"

    show_connection_info "$uuid" "$server" "$pbk" "$short_id" "$sni" "$network" "$xhttp_path"

    echo ""
    echo "客户端添加成功！Xray 已重启。"
}

# ==============================================================================
# Remove an existing client from the server
# ==============================================================================

remove_client() {
    ensure_jq

    local num_clients
    num_clients=$(jq '.inbounds[0].settings.clients | length' "$CONFIG")

    # Refuse to remove the last remaining client
    if [[ "$num_clients" -le 1 ]]; then
        echo ""
        echo "当前只配置了一个客户端。"
        echo "不能删除最后一个客户端；如需彻底卸载 Xray，请使用菜单中的“卸载 Xray”选项。"
        return
    fi

    echo ""
    echo "当前客户端列表："
    echo ""

    # List every client with its positional Short ID
    local i=0
    local uuids=()
    while IFS= read -r uid; do
        uuids+=("$uid")
        local sid
        sid=$(jq -r --argjson idx "$i" \
            '.inbounds[0].streamSettings.realitySettings.shortIds[$idx] // "未设置"' "$CONFIG")
        echo "   $((i + 1))) $uid  (Short ID: $sid)"
        i=$((i + 1))
    done < <(jq -r '.inbounds[0].settings.clients[].id' "$CONFIG")

    echo ""
    read -rp "请选择要删除的客户端 [1-$num_clients]：" choice

    # Validate the selection
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > num_clients )); then
        echo "选择无效。" >&2
        return
    fi

    local idx=$(( choice - 1 ))
    local target_uuid="${uuids[$idx]}"

    echo ""
    read -rp "确认删除客户端 $target_uuid 吗？[y/N]：" confirm
    [[ ! "$confirm" =~ ^[Yy]$ ]] && { echo "已取消。"; return; }

    # Remove both the client object and its corresponding Short ID by index
    jq --argjson idx "$idx" '
        .inbounds[0].settings.clients |= del(.[$idx]) |
        .inbounds[0].streamSettings.realitySettings.shortIds |= del(.[$idx])
    ' "$CONFIG" > "${CONFIG}.tmp"
    validate_config "${CONFIG}.tmp" || { rm -f "${CONFIG}.tmp"; exit 1; }
    mv "${CONFIG}.tmp" "$CONFIG"

    set_config_permissions
    restart_xray

    # Clean up QR code image if it exists
    rm -f "/etc/xray/vless-${target_uuid}.png"

    echo "客户端已删除，Xray 已重启。"
}

# ==============================================================================
# Completely uninstall Xray and clean up all related files
# ==============================================================================

remove_xray() {
    echo ""
    read -rp "确定要彻底卸载 Xray 吗？[y/N]：" confirm
    [[ ! "$confirm" =~ ^[Yy]$ ]] && { echo "已取消。"; return; }

    echo ""
    echo ">>> 正在停止并禁用 Xray 服务..."
    systemctl stop xray 2>/dev/null || true
    systemctl disable xray 2>/dev/null || true

    echo ">>> 正在删除 Xray 程序、配置文件和服务单元..."
    rm -f /usr/local/bin/xray
    rm -rf /etc/xray
    rm -f /etc/systemd/system/xray.service
    rm -f /etc/sysctl.d/99-xray-bbr.conf
    systemctl daemon-reload

    echo ""
    echo "Xray 已彻底卸载。"
}

# ==============================================================================
# Display existing VLESS+REALITY client links (read-only)
# ==============================================================================

show_saved_connections() {
    ensure_jq

    if [[ ! -s "$CONFIG" ]]; then
        echo "未找到 Xray 配置文件：$CONFIG" >&2
        return 1
    fi

    local pbk server
    pbk="$(cat /etc/xray/public.key 2>/dev/null || true)"
    if [[ -z "$pbk" ]]; then
        echo "未找到 REALITY 公钥文件：/etc/xray/public.key" >&2
        echo "无法安全生成客户端链接。脚本不会显示服务端私钥。" >&2
        return 1
    fi

    server="$(get_server_address)"
    local found=0 inbound_json port network path sni sid uuid flow uri spx
    echo ""
    echo "已搭建的 VLESS + REALITY 节点链接（只读查看）："
    echo "服务器地址：$server"

    while IFS= read -r inbound_json; do
        [[ -z "$inbound_json" ]] && continue
        port="$(jq -r '.port // empty' <<< "$inbound_json")"
        network="$(jq -r '.streamSettings.network // "tcp"' <<< "$inbound_json")"
        sni="$(jq -r '.streamSettings.realitySettings.serverNames[0] // empty' <<< "$inbound_json")"
        sid="$(jq -r '.streamSettings.realitySettings.shortIds[0] // empty' <<< "$inbound_json")"
        path="$(jq -r '.streamSettings.xhttpSettings.path // "/"' <<< "$inbound_json")"

        if [[ -z "$port" || -z "$sni" || -z "$sid" ]]; then
            echo "检测到某个入站配置缺少端口、SNI 或 Short ID，已跳过。" >&2
            continue
        fi

        while IFS= read -r uuid; do
            [[ -z "$uuid" ]] && continue
            found=1
            spx="%2F$(openssl rand -hex 4 2>/dev/null || generate_short_id)"
            flow="$(jq -r --arg uid "$uuid" '.settings.clients[] | select(.id == $uid) | .flow // empty' <<< "$inbound_json")"

            if [[ "$network" == "xhttp" ]]; then
                local encoded_path
                encoded_path="${path//\//%2F}"
                uri="vless://${uuid}@${server}:${port}?type=xhttp&encryption=none&security=reality&pbk=${pbk}&sid=${sid}&fp=chrome&sni=${sni}&spx=${spx}&path=${encoded_path}&mode=auto#${sid}-${sni}"
            else
                uri="vless://${uuid}@${server}:${port}?type=tcp&encryption=none&security=reality&pbk=${pbk}&sid=${sid}&fp=chrome&sni=${sni}"
                [[ -n "$flow" ]] && uri+="&flow=${flow}"
                uri+="&spx=${spx}#${sid}-${sni}"
            fi

            echo ""
            echo "端口：$port | 传输方式：$network | UUID：$uuid"
            echo "$uri"
            if command -v qrencode &>/dev/null; then
                local qr_file="/etc/xray/vless-${uuid}-${port}.png"
                qrencode -o "$qr_file" -l H -t png -- "$uri"
                qrencode -t ANSIUTF8 -- "$uri"
                echo "二维码已保存至：$qr_file"
            fi
        done < <(jq -r '.settings.clients[]?.id // empty' <<< "$inbound_json")
    done < <(jq -c '.inbounds[]? | select(.protocol == "vless" and .streamSettings.security == "reality")' "$CONFIG")

    if [[ "$found" -eq 0 ]]; then
        echo "在 $CONFIG 中未找到参数完整的 VLESS + REALITY 客户端。"
        return 1
    fi
}

# ==============================================================================
# Management menu (shown when Xray is already installed)
# ==============================================================================

# Print a short summary of the service state and configuration
show_status() {
    local state since autostart version server clients sni
    state="$(systemctl is-active xray 2>/dev/null || true)"
    autostart="$(systemctl is-enabled xray 2>/dev/null || true)"
    [[ "$state" == "active" ]] && since="$(systemctl show xray -p ActiveEnterTimestamp --value 2>/dev/null || true)"
    case "$state" in
        active) state="运行中" ;;
        inactive) state="已停止" ;;
        failed) state="启动失败" ;;
        activating) state="启动中" ;;
        *) state="未知（$state）" ;;
    esac
    case "$autostart" in
        enabled) autostart="已启用" ;;
        disabled) autostart="未启用" ;;
        masked) autostart="已屏蔽" ;;
        *) autostart="未知（$autostart）" ;;
    esac
    version="$(/usr/local/bin/xray version 2>/dev/null | awk 'NR==1{print $2}' || true)"
    server="$(head -n1 "$SERVER_ADDR_FILE" 2>/dev/null || true)"

    # Don't install jq just to show the menu — print "?" if it is missing
    local transport="?"
    clients="?"; sni="?"
    if command -v jq &>/dev/null; then
        clients="$(jq '.inbounds[0].settings.clients | length' "$CONFIG" 2>/dev/null || echo "?")"
        sni="$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0] // "?"' "$CONFIG" 2>/dev/null || echo "?")"
        transport="$(jq -r '.inbounds[0].streamSettings | if .network == "xhttp" then "XHTTP (path \(.xhttpSettings.path // "/"))" else "TCP + XTLS Vision" end' "$CONFIG" 2>/dev/null || echo "?")"
    fi

    echo ""
    echo "   服务状态：${state:-未知}${since:+（自 $since 起）}"
    echo "   开机自启：${autostart:-未知}"
    echo "   Xray 版本：${version:-未知}"
    echo "   服务器地址：${server:-未保存}"
    echo "   SNI 域名：$sni"
    echo "   传输方式：$transport"
    echo "   客户端数量：$clients"
    echo "   日志查看命令：journalctl -u xray"
}

manage_menu() {
    echo ""
    echo "Xray VLESS + REALITY 已安装。"
    show_status
    echo ""
    echo "请选择操作："
    echo "   1) 添加客户端"
    echo "   2) 删除客户端"
    echo "   3) 查看已搭建的 VLESS 节点链接 / 二维码"
    echo "   4) 启动 / 重启 Xray"
    echo "   5) 卸载 Xray"
    echo "   6) 退出"

    local option
    read -rp "请输入选项 [1-6]：" option
    case "$option" in
        1) add_client ;;
        2) remove_client ;;
        3) show_saved_connections ;;
        4) validate_config || exit 1; restart_xray; echo ">>> Xray 已重启。" ;;
        5) remove_xray ;;
        6) exit 0 ;;
        *) echo "无效选项。" >&2; exit 1 ;;
    esac
}

# ==============================================================================
# Entry point
# ==============================================================================

# This script must be executed as root
if [[ "$EUID" -ne 0 ]]; then
    echo "此脚本必须以 root 权限运行。请使用：sudo bash $0" >&2
    exit 1
fi

if is_xray_installed; then
    ensure_xray_autostart
    offer_private_block
    manage_menu
else
    new_install
fi
