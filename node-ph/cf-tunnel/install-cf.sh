#!/usr/bin/env bash
# Cloudflare Tunnel 线路（零成本验证用）：不需要中转 VPS。
# 本机跑 sing-box（VLESS over WebSocket，只听 127.0.0.1），cloudflared 主动外连 Cloudflare，
# 用户连 https://<域名>:443，Cloudflare 把 WebSocket 送进本机，流量从宿舍出口出去。
# 只有 TCP 上的 WebSocket，没有 Hysteria2 / Reality；单用户、静态配置，不接订阅服务。
#
# 用法：
#   sudo bash install-cf.sh                         临时隧道：随机 *.trycloudflare.com 域名，重启就变，不需要 Cloudflare 账号
#   sudo CF_HOST=ph.example.com bash install-cf.sh  固定域名：先执行一次 sudo cloudflared tunnel login 并在浏览器里授权该域名
#   CF_PREFER_IPS="104.18.1.1 162.159.1.1"        可选，优选 IP：为每个 IP 多生成一个节点（直连该 Cloudflare 入口，SNI 和 Host 仍是域名），
#                                                 并加一个自动测速选优的策略组；会记住，重跑不传则沿用，传空串清除
#   CF_LOG_LEVEL=info                               可选，排障时让 sing-box 记录每条连接（来源 IP、目标、耗时）；默认 warn，不会记住
# 装完用 sudo bash test-cf.sh 自测；客户端配置在 /etc/proxy-accelerator/cf/clash-cf.yaml
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "请以 root 运行" >&2; exit 1; }
CF_HOST="${CF_HOST:-}"
PORT="${CF_LOCAL_PORT:-18080}"
TUNNEL_NAME="${CF_TUNNEL_NAME:-pa-ph}"
PA_DIR=/etc/proxy-accelerator/cf
mkdir -p "$PA_DIR"; chmod 700 "$PA_DIR"

echo "==> 依赖"
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq jq curl ca-certificates >/dev/null
if ! command -v sing-box >/dev/null 2>&1; then
  echo "==> 安装 sing-box（官方 deb 源）"
  bash <(curl -fsSL https://sing-box.app/deb-install.sh)
fi
if ! command -v cloudflared >/dev/null 2>&1; then
  echo "==> 安装 cloudflared（Cloudflare 官方 apt 源）"
  install -d -m 0755 /usr/share/keyrings
  curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg -o /usr/share/keyrings/cloudflare-main.gpg
  echo 'deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main' > /etc/apt/sources.list.d/cloudflared.list
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq cloudflared >/dev/null
fi
sing-box version | head -1; cloudflared --version

echo "==> 凭据（只生成一次）"
if [[ ! -f "$PA_DIR/cf.env" ]]; then
  printf 'CF_UUID=%s\nCF_WS_PATH=/%s\n' "$(sing-box generate uuid)" "$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')" > "$PA_DIR/cf.env"
  chmod 600 "$PA_DIR/cf.env"
fi
# cf.env 里记着上次的域名，source 后恢复成本次传入的值（空 = 临时隧道）
req_host="$CF_HOST"
req_ips="${CF_PREFER_IPS-__unset__}"
# shellcheck disable=SC1091
source "$PA_DIR/cf.env"
CF_HOST="$req_host"
[[ "$req_ips" != "__unset__" ]] && CF_PREFER_IPS="$req_ips"
CF_PREFER_IPS="${CF_PREFER_IPS:-}"
for ip in $CF_PREFER_IPS; do
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { echo "CF_PREFER_IPS 里有不合法的 IPv4: $ip" >&2; exit 1; }
done

echo "==> sing-box 配置"
# 路由：先解析域名，再拒绝内网地址（否则外部用户能借它进宿舍局域网和本机），封 25 端口和 BT
# 本机没有全局 IPv6（如 WSL NAT 模式）时只解析 A 记录，免得白白尝试拨 IPv6
if ip -6 addr show scope global 2>/dev/null | grep -q inet6; then strategy=prefer_ipv4; else strategy=ipv4_only; fi
jq -n --arg uuid "$CF_UUID" --arg path "$CF_WS_PATH" --argjson port "$PORT" --arg strategy "$strategy" --arg level "${CF_LOG_LEVEL:-warn}" '{
  log: { level: $level, timestamp: true },
  dns: { servers: [ { type: "local", tag: "dns-local" } ] },
  inbounds: [ { type: "vless", tag: "vless-ws", listen: "127.0.0.1", listen_port: $port,
                users: [ { name: "cf", uuid: $uuid } ],
                # 多路复用：新请求复用已建立的 WebSocket，省掉 TCP+TLS+WS 三次握手（经 Cloudflare 往返一次约 400 ms）
                multiplex: { enabled: true },
                # 早期数据：首个请求随 WebSocket 握手一起到达，每条新连接再省一次往返；不带早期数据的客户端照常可用
                transport: { type: "ws", path: $path, max_early_data: 2560, early_data_header_name: "Sec-WebSocket-Protocol" } } ],
  outbounds: [ { type: "direct", tag: "direct", domain_resolver: "dns-local" } ],
  route: {
    rules: [ { action: "sniff" }, { action: "resolve", strategy: $strategy },
             { ip_is_private: true, action: "reject" },
             { port: 25, action: "reject" },
             { protocol: "bittorrent", action: "reject" } ],
    final: "direct", default_domain_resolver: "dns-local" }
}' > "$PA_DIR/config.json"
chmod 600 "$PA_DIR/config.json"
sing-box check -c "$PA_DIR/config.json"

cat > /etc/systemd/system/pa-cf-singbox.service <<UNIT
[Unit]
Description=proxy-accelerator: sing-box (VLESS-WS for Cloudflare Tunnel)
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=/usr/bin/sing-box run -c $PA_DIR/config.json
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
UNIT

echo "==> 隧道"
if [[ -n "$CF_HOST" ]]; then
  [[ -f /root/.cloudflared/cert.pem ]] || { echo "!! 还没授权。先执行: sudo cloudflared tunnel login，在浏览器里选中 $CF_HOST 所在的域名，再重跑本脚本" >&2; exit 1; }
  tid="$(cloudflared tunnel list -o json 2>/dev/null | jq -r --arg n "$TUNNEL_NAME" '(. // [])[] | select(.name==$n) | .id' | head -1)"
  if [[ -z "$tid" ]]; then
    cloudflared tunnel create "$TUNNEL_NAME"
    tid="$(cloudflared tunnel list -o json | jq -r --arg n "$TUNNEL_NAME" '(. // [])[] | select(.name==$n) | .id' | head -1)"
  fi
  [[ -f "/root/.cloudflared/$tid.json" ]] || { echo "!! 找不到隧道凭据 /root/.cloudflared/$tid.json（隧道是在别的机器上建的？换个 CF_TUNNEL_NAME 重跑）" >&2; exit 1; }
  cat > "$PA_DIR/cloudflared.yml" <<YML
tunnel: $tid
credentials-file: /root/.cloudflared/$tid.json
ingress:
  - hostname: $CF_HOST
    service: http://127.0.0.1:$PORT
  - service: http_status:404
YML
  # 不带 --overwrite-dns：域名上已有同名记录时让它报错，不悄悄覆盖
  cloudflared tunnel route dns "$TUNNEL_NAME" "$CF_HOST"
  exec_start="/usr/bin/cloudflared tunnel --no-autoupdate --config $PA_DIR/cloudflared.yml run"
else
  exec_start="/usr/bin/cloudflared tunnel --no-autoupdate --url http://127.0.0.1:$PORT"
fi
cat > /etc/systemd/system/pa-cf-tunnel.service <<UNIT
[Unit]
Description=proxy-accelerator: cloudflared tunnel
After=network-online.target pa-cf-singbox.service
Wants=network-online.target
[Service]
ExecStart=$exec_start
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable -q pa-cf-singbox.service pa-cf-tunnel.service
systemctl restart pa-cf-singbox.service pa-cf-tunnel.service

host="$CF_HOST"
if [[ -z "$host" ]]; then
  echo "==> 等临时隧道分配域名"
  since="$(date '+%Y-%m-%d %H:%M:%S' -d '-20 seconds')"
  for _ in $(seq 1 30); do
    host="$(journalctl -u pa-cf-tunnel.service --since "$since" --no-pager 2>/dev/null | grep -oE '[a-z0-9-]+\.trycloudflare\.com' | tail -1 || true)"
    [[ -n "$host" ]] && break; sleep 2
  done
  [[ -n "$host" ]] || { echo "!! 没拿到临时域名，看 journalctl -u pa-cf-tunnel" >&2; exit 1; }
fi
sed -i '/^CF_HOST=/d; /^CF_PREFER_IPS=/d' "$PA_DIR/cf.env"
printf 'CF_HOST=%s
CF_PREFER_IPS="%s"
' "$host" "$CF_PREFER_IPS" >> "$PA_DIR/cf.env"

# 节点列表：域名节点 + 每个优选 IP 一个节点（只换连接地址，SNI / Host / 凭据都不变）
node() {   # $1=节点名  $2=连接地址
  cat <<NODE
  - name: "$1"
    type: vless
    server: $2
    port: 443
    uuid: $CF_UUID
    udp: true
    tls: true
    servername: $host
    client-fingerprint: chrome
    network: ws
    ws-opts:
      path: $CF_WS_PATH
      headers:
        Host: $host
      max-early-data: 2560
      early-data-header-name: Sec-WebSocket-Protocol
    smux:
      enabled: true
      protocol: h2mux
      max-connections: 4
      min-streams: 4
NODE
}
nodes="$(node PH-CF "$host")"; names='"PH-CF"'; n=0
for ip in $CF_PREFER_IPS; do
  n=$((n + 1)); nodes+=$'
'"$(node "PH-CF-优选$n" "$ip")"; names+=", \"PH-CF-优选$n\""
done
if (( n > 0 )); then
  groups="  - name: \"🚀 节点选择\"
    type: select
    proxies: [\"♻️ 自动选优\", $names, DIRECT]
  - name: \"♻️ 自动选优\"
    type: url-test
    url: https://www.gstatic.com/generate_204
    interval: 300
    tolerance: 100
    proxies: [$names]"
else
  groups="  - name: \"🚀 节点选择\"
    type: select
    proxies: [$names, DIRECT]"
fi

cat > "$PA_DIR/clash-cf.yaml" <<YML
# proxy-accelerator · Cloudflare Tunnel 线路 · 完整配置，Clash Verge / mihomo 直接导入即可
# 通用设置、DNS、规则与订阅服务的模板（subscribe/templates/clash.yaml.j2）保持一致
mixed-port: 7890
allow-lan: false
mode: rule
log-level: warning
unified-delay: true
tcp-concurrent: true

dns:
  enable: true
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-filter: ["*.lan", "localhost.ptlogin2.qq.com", "+.msftconnecttest.com", "+.msftncsi.com"]
  nameserver: ["223.5.5.5", "119.29.29.29"]
  # 节点域名只用国内 DNS 解析。否则它解析出海外 IP 会触发 fallback，而 1.1.1.1 / 8.8.8.8 的 DoH 在国内连不上，节点直接失效
  proxy-server-nameserver: ["223.5.5.5", "119.29.29.29"]
  fallback: ["https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query"]
  fallback-filter: { geoip: true, geoip-code: CN, ipcidr: ["240.0.0.0/4"] }

proxies:
$nodes

proxy-groups:
$groups

rules:
  - GEOSITE,private,DIRECT
  - GEOIP,private,DIRECT,no-resolve
  - GEOSITE,cn,DIRECT
  - GEOIP,cn,DIRECT,no-resolve
  - MATCH,🚀 节点选择
YML
chmod 600 "$PA_DIR/clash-cf.yaml"
echo
echo "==> 完成。域名: $host"
echo "    客户端配置: $PA_DIR/clash-cf.yaml"
echo "    手机导入链接: vless://$CF_UUID@$host:443?encryption=none&security=tls&sni=$host&fp=chrome&type=ws&host=$host&path=$(jq -rn --arg p "$CF_WS_PATH" '$p|@uri')#PH-CF"
echo "    自测: sudo bash $(cd "$(dirname "$0")" && pwd)/test-cf.sh"
