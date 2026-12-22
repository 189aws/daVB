#!/usr/bin/env bash

# ===============================================================
# Sing-box Docker 版 TUIC v5 部署与 TG 推送脚本 (随机端口版)
#
# 用法:
#   bash <(wget -qO- ...) "<TG_TOKEN>" ["<TG_CHAT_ID>"]
#   TG_TOKEN="xxx" TG_CHAT_ID="yyy" bash <(wget -qO- ...)
# ===============================================================

set -e

# ========== TG 配置区 (不写死，运行时通过参数或环境变量传入) ==========
ARG1="${1:-}"
ARG2="${2:-}"

TG_TOKEN="${TG_TOKEN:-}"
TG_CHAT_ID="${TG_CHAT_ID:-}"

if [[ -n "$ARG1" ]]; then
    if [[ -z "$TG_TOKEN" ]]; then
        TG_TOKEN="$ARG1"
    elif [[ -z "$TG_CHAT_ID" ]]; then
        TG_CHAT_ID="$ARG1"
    fi
fi

if [[ -n "$ARG2" && -z "$TG_CHAT_ID" ]]; then
    TG_CHAT_ID="$ARG2"
fi

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
PLAIN='\033[0m'

log() {
    echo -e "${GREEN}[INFO] $1${PLAIN}"
}

warn() {
    echo -e "${YELLOW}[WARN] $1${PLAIN}"
}

err() {
    echo -e "${RED}[ERROR] $1${PLAIN}"
}

if [[ $EUID -ne 0 ]]; then
   err "错误：请使用 root 权限运行此脚本！"
   exit 1
fi

echo -e "${GREEN}=== 开始部署 Sing-box Docker TUIC v5 服务 ===${PLAIN}"

# 1. 检查并安装 Docker 环境（自动修复包名/源问题）
log "1. 检查并配置 Docker 环境..."

if ! command -v docker &>/dev/null; then
    log "检测到未安装 Docker，开始自动安装 Docker 官方源..."
    if command -v apt &>/dev/null; then
        apt update -y && apt install -y ca-certificates curl gnupg
        install -m 0755 -d /etc/apt/keyrings
        curl -fsSL https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg || true
        chmod a+r /etc/apt/keyrings/docker.gpg || true
        
        # 写入 Docker 官方 APT 源
        echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" > /etc/apt/sources.list.d/docker.list
        
        apt update -y
        apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin jq openssl
    elif command -v yum &>/dev/null; then
        yum install -y curl jq openssl yum-utils
        yum-config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
        yum install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    fi
else
    log "Docker 已安装，安装辅助工具 (jq, openssl)..."
    if command -v apt &>/dev/null; then
        apt update -y && apt install -y jq openssl curl
    elif command -v yum &>/dev/null; then
        yum install -y jq openssl curl
    fi
fi

systemctl enable docker --now &>/dev/null || true

# 2. 从内置域名池中并发筛选可用域名
log "2. 正在并发测试并筛选可用 SNI 域名..."

TMP_POOL=$(mktemp)
cat << 'EOF' > "$TMP_POOL"
v.qq.com
EOF

check_domain() {
    local domain=$1
    if timeout 2 bash -c "echo | openssl s_client -connect '${domain}:443' -servername '${domain}' -tls1_3 -brief 2>&1" | grep -iq "established"; then
        echo "$domain"
    fi
}
export -f check_domain

VALID_DOMAINS=()
while IFS= read -r domain; do
    [ -n "$domain" ] && VALID_DOMAINS+=("$domain")
done < <(xargs -P 10 -I {} bash -c 'check_domain "$@"' _ {} < "$TMP_POOL")

rm -f "$TMP_POOL"

if [ ${#VALID_DOMAINS[@]} -eq 0 ]; then
    warn "探测未匹配到响应成功的域名，回退默认伪装域名: debian.org"
    DEST_DOMAIN="debian.org"
else
    RANDOM_INDEX=$((RANDOM % ${#VALID_DOMAINS[@]}))
    DEST_DOMAIN="${VALID_DOMAINS[$RANDOM_INDEX]}"
    log "挑选伪装域名: ${CYAN}${DEST_DOMAIN}${PLAIN}"
fi

# 3. 生成 TUIC v5 UUID、密码、自签名证书与随机端口
log "3. 生成 TUIC v5 参数与 TLS 自签名证书..."

CONFIG_DIR="/etc/sing-box"
mkdir -p "${CONFIG_DIR}"

UUID=$(docker run --rm ghcr.io/sagernet/sing-box:latest generate uuid)
PASSWORD=$(docker run --rm ghcr.io/sagernet/sing-box:latest generate rand --hex 16)

openssl req -x509 -nodes -days 3650 \
    -newkey rsa:2048 \
    -keyout "${CONFIG_DIR}/key.pem" \
    -out "${CONFIG_DIR}/cert.pem" \
    -subj "/CN=${DEST_DOMAIN}" \
    -addext "subjectAltName=DNS:${DEST_DOMAIN}" &>/dev/null

# 生成 10000 - 65000 之间未占用的随机端口 (TUIC 走 UDP)
get_random_port() {
    local port
    while true; do
        port=$((10000 + RANDOM % 55000))
        if ! ss -tuln | grep -q ":${port} "; then
            echo "$port"
            break
        fi
    done
}

PORT=$(get_random_port)
log "生成的随机端口为: ${CYAN}${PORT}${PLAIN}"

# 4. 生成配置文件与启动 Docker 容器
log "4. 写入 Sing-box 配置文件..."

cat <<EOF > "${CONFIG_DIR}/config.json"
{
  "log": {
    "level": "warn",
    "timestamp": true
  },
  "inbounds": [
    {
      "type": "tuic",
      "tag": "tuic-in",
      "listen": "::",
      "listen_port": ${PORT},
      "users": [
        {
          "uuid": "${UUID}",
          "password": "${PASSWORD}"
        }
      ],
      "congestion_control": "bbr",
      "tls": {
        "enabled": true,
        "server_name": "${DEST_DOMAIN}",
        "alpn": [
          "h3"
        ],
        "certificate_path": "/etc/sing-box/cert.pem",
        "key_path": "/etc/sing-box/key.pem"
      }
    }
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    },
    {
      "type": "block",
      "tag": "block"
    }
  ]
}
EOF

# 清理已有容器并重新启动
docker rm -f sing-box &>/dev/null || true

log "启动 Sing-box Docker 容器..."
docker run -d \
  --name sing-box \
  --restart=always \
  --network=host \
  -v "${CONFIG_DIR}:/etc/sing-box" \
  ghcr.io/sagernet/sing-box:latest \
  run -c /etc/sing-box/config.json

# 5. 构建节点信息
SERVER_IP=$(curl -s4 --connect-timeout 5 ifconfig.me || curl -s4 --connect-timeout 5 ip.sb || echo "127.0.0.1")

# 生成 5 位随机大小写字母 + 数字的字符串
RANDOM_TAG=$(tr -dc 'a-zA-Z0-9' < /dev/urandom | head -c 5)

TUIC_LINK="tuic://${UUID}:${PASSWORD}@${SERVER_IP}:${PORT}?congestion_control=bbr&alpn=h3&sni=${DEST_DOMAIN}&udp_relay_mode=native&allow_insecure=1#${RANDOM_TAG}-${DEST_DOMAIN}"

# 6. 推送节点链接到 Telegram
log "推送配置到 Telegram..."
if [ -n "$TG_TOKEN" ] && [ -n "$TG_CHAT_ID" ]; then
    TG_TEXT="<b>Sing-box TUIC v5 节点部署成功</b>

<b>服务器 IP:</b> <code>${SERVER_IP}</code>
<b>监听端口 (UDP):</b> <code>${PORT}</code>
<b>伪装域名:</b> <code>${DEST_DOMAIN}</code>

<b>节点链接:</b>
<code>${TUIC_LINK}</code>"

    # 使用 4 强制使用 IPv4，--data-urlencode 避免传输编码解析异常，输出完整 API 异常
    RESPONSE=$(curl -s4 --connect-timeout 10 -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
        -d "chat_id=${TG_CHAT_ID}" \
        -d "parse_mode=HTML" \
        --data-urlencode "text=${TG_TEXT}")

    if echo "$RESPONSE" | grep -q '"ok":true'; then
        log "Telegram 推送成功！"
    else
        warn "Telegram 推送失败，返回接口结果如下："
        echo -e "${RED}${RESPONSE}${PLAIN}"
    fi
else
    warn "未提供完整的 TG_TOKEN 或 TG_CHAT_ID，已跳过 Telegram 推送。"
fi

# 7. 控制台结果展示
echo -e "\n${GREEN}====================================================${PLAIN}"
echo -e "${GREEN}      Sing-box Docker TUIC v5 部署完成！            ${PLAIN}"
echo -e "${GREEN}====================================================${PLAIN}"
echo -e "服务器 IP    : ${YELLOW}${SERVER_IP}${PLAIN}"
echo -e "监听端口(UDP): ${YELLOW}${PORT}${PLAIN}"
echo -e "UUID         : ${YELLOW}${UUID}${PLAIN}"
echo -e "Password     : ${YELLOW}${PASSWORD}${PLAIN}"
echo -e "SNI 伪装域名 : ${CYAN}${DEST_DOMAIN}${PLAIN}"
echo -e "----------------------------------------------------"
echo -e "客户端分享链接:"
echo -e "${GREEN}${TUIC_LINK}${PLAIN}"
echo -e "----------------------------------------------------"
echo -e "配置文件路径: ${CONFIG_DIR}/config.json"
echo -e "查看日志: ${YELLOW}docker logs -f sing-box${PLAIN}"
echo -e "${GREEN}====================================================${PLAIN}"