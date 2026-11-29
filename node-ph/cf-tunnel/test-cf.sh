#!/usr/bin/env bash
# 自测 Cloudflare Tunnel 线路：本机起一个临时 sing-box 客户端，经 Cloudflare 绕一圈回到本机再出去。
# 能验证功能和 Cloudflare 这一段的吞吐；国内到 Cloudflare 的质量要让国内用户实测。
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "请以 root 运行" >&2; exit 1; }
# shellcheck disable=SC1091
source /etc/proxy-accelerator/cf/cf.env
# 临时隧道每次重启都换域名，以 cloudflared 本次启动日志里的为准
if [[ "$CF_HOST" == *.trycloudflare.com ]]; then
  cur="$(journalctl -u pa-cf-tunnel.service -b --no-pager | grep -oE '[a-z0-9-]+\.trycloudflare\.com' | tail -1 || true)"
  [[ -n "$cur" && "$cur" != "$CF_HOST" ]] && { echo "临时域名已变: $CF_HOST → $cur（客户端配置里的域名要跟着改）"; CF_HOST="$cur"; }
fi
SOCKS="${SOCKS_PORT:-11080}"
tmp="$(mktemp -d)"; trap 'kill "${pid:-0}" 2>/dev/null || true; rm -rf "$tmp"' EXIT
jq -n --arg host "$CF_HOST" --arg uuid "$CF_UUID" --arg path "$CF_WS_PATH" --argjson socks "$SOCKS" '{
  log: { level: "error" },
  inbounds: [ { type: "socks", listen: "127.0.0.1", listen_port: $socks } ],
  outbounds: [ { type: "vless", server: $host, server_port: 443, uuid: $uuid,
                 tls: { enabled: true, server_name: $host },
                 transport: { type: "ws", path: $path, headers: { Host: $host } } } ]
}' > "$tmp/client.json"
sing-box run -c "$tmp/client.json" & pid=$!
# 等客户端端口就绪（磁盘慢时 2 秒不够，第一项会误报失败）
for _ in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/$SOCKS") 2>/dev/null && break; sleep 0.2; done
px=(--socks5-hostname "127.0.0.1:$SOCKS" -sS --max-time 60)
mbps() { awk '{printf "%.1f Mbps\n", $1*8/1e6}'; }
echo "线路:         $CF_HOST"
echo "直连出口:     $(curl -4 -sS --max-time 10 https://api.ipify.org || echo 失败)"
echo "经隧道出口:   $(curl "${px[@]}" https://api.ipify.org || echo 失败)"
echo "隧道入口机房: $(curl -4 -sS --max-time 10 "https://$CF_HOST/cdn-cgi/trace" | grep -E '^colo=' || echo '?')"
# 入口基线：不经隧道，直接从同一个 Cloudflare 入口 IP 下载。它慢说明慢在"本机 → 该入口"这一段，
# 与隧道和本节点无关（PLDT 到免费套餐入口实测只有 2–5 Mbps）；此时下面的吞吐数字没有参考价值。
entry_ip="$(getent ahostsv4 "$CF_HOST" | awk '{print $1; exit}')"
echo "入口基线:     $(curl -4 -sS --max-time 20 -o /dev/null --resolve "speed.cloudflare.com:443:$entry_ip" -w '%{speed_download}' 'https://speed.cloudflare.com/__down?bytes=20000000' 2>/dev/null | mbps)（不经隧道，本机直连入口 $entry_ip）"
echo "下行:         $(curl "${px[@]}" -o /dev/null -w '%{speed_download}' 'https://speed.cloudflare.com/__down?bytes=50000000' | mbps)"
head -c 10000000 /dev/urandom > "$tmp/up.bin"
echo "上行:         $(curl "${px[@]}" -o /dev/null -X POST --data-binary @"$tmp/up.bin" -w '%{speed_upload}' https://speed.cloudflare.com/__up | mbps)"
# 内网拦截：本机临时起一个 HTTP 服务，直连必须能通（证明目标可达），经隧道必须不通（证明是规则拦的）
lan_ip="$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')"
python3 -m http.server 18999 --bind 0.0.0.0 --directory "$tmp" >/dev/null 2>&1 & web=$!
trap 'kill "${pid:-0}" "${web:-0}" 2>/dev/null || true; rm -rf "$tmp"' EXIT
sleep 1
for target in "$lan_ip" 127.0.0.1 localhost; do
  direct="$(curl -sS -o /dev/null --max-time 5 -w '%{http_code}' "http://$target:18999/" 2>/dev/null || true)"
  via="$(curl "${px[@]}" --max-time 8 -o /dev/null -w '%{http_code}' "http://$target:18999/" 2>/dev/null || true)"
  if [[ "$direct" == 200 && "$via" != 200 ]]; then r="已拦截"; elif [[ "$via" == 200 ]]; then r="!! 没拦住"; else r="无法判断（直连也不通）"; fi
  echo "内网拦截:     $target → 直连 HTTP $direct，经隧道 HTTP ${via:-无响应}  $r"
done
