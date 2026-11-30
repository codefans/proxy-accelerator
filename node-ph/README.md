# node-ph · 宿舍出口节点

旧笔记本，Debian 12 最小安装，**接网线**。先在中转跑完 `relay/install.sh`，把它打印的 `ph-node-wg0.conf` 拷过来。

```bash
# 把 node-ph/ 目录和 ph-node-wg0.conf 拷到笔记本后：
sudo RATE_MBIT=40 RATE_MBIT_PEAK=25 bash install.sh ./ph-node-wg0.conf
# RATE_MBIT = 平时限速（宿舍实测上行 × 0.65）；RATE_MBIT_PEAK = 20–23 点晚高峰；夜间 23–08 点默认不限；0 = 不限速
# 想顺便装 Tailscale 远程管理：TAILSCALE=1 ...，装完手动 tailscale up --ssh
```

节点上没有 sing-box，只有三样东西：

| 组件 | 作用 | 看状态 |
|---|---|---|
| `wg-quick@wg0` | 主动连到中转，keepalive 25s 穿 CGNAT | `wg show` |
| nftables `pa_filter` / `pa_nat` | wg0 → 宿舍网卡 NAT；封 25/tcp 和 BT 端口 | `nft list ruleset` |
| `pa-watchdog.timer` | 每分钟：隧道断了重启 wg0；没网重启网络；10 分钟没网重启机器；停电放电到 5%（`BATTERY_MIN`）正常关机 | `journalctl -t pa-watchdog -f` |
| `unattended-upgrades` | 只装安全更新，不自动重启 | `journalctl -u unattended-upgrades` |
| `pa-tc.sh` | 按时段出口限速（平时 / 晚高峰 / 夜间），watchdog 每分钟调用，速率没变不动 qdisc | `tc qdisc show dev <网卡>`、`journalctl -t pa-tc` |

改参数：编辑 `/etc/proxy-accelerator/node.env`，一分钟内自动生效。
故障告警不在这台机上做：中转侧的订阅服务直接看 WireGuard 握手和经隧道的出网探测，断了发 Telegram。

手动要做：BIOS 开来电自启；笔记本合盖不休眠已由脚本配置。

## IPv6 直连线路（可选，`v6/`）

宿舍有公网 IPv6 时，本机再跑一个 sing-box 监听 IPv6，国内有 IPv6 的用户（手机流量基本都有）直连，少一跳、不占中转流量；没 IPv6 的用户和故障时仍走中转。Clash 的 fallback 组把它排在最前，连不上自动跳过。

```bash
# 先确认 WireGuard 已通（wg show 有握手），然后：
sudo V6_HOST=ph.example.com CF_API_TOKEN=<Zone.DNS:Edit 的 token> CF_ZONE=example.com bash v6/install-v6.sh
# 中转上：
pa nodes add-v6 ph.example.com
```

- Reality 密钥、short_id、端口、有效用户列表都经 WireGuard 每分钟从中转 `GET /internal/node` 拉取（watchdog 调 `pa-sync-v6.sh`），用户变化一分钟内生效，到期/停用的用户同样被踢
- DDNS：本机稳定的全局 IPv6 变了就更新 Cloudflare 的 AAAA（灰云，TTL 120）；不给 token 就自己维护 AAAA
- 防火墙 `/etc/nftables.d/v6.nft`：IPv6 公网只放 sing-box 端口，其余（含 SSH）丢弃
- **限制**：走这条线的流量不经中转，**不计入用户配额**，月配额只管中转流量；宿舍出口总限速（tc）仍然生效
- 验证：国内用户用手机流量在 Clash 里手动选 `PH-直连 IPv6 hy2`。不通先查宿舍路由器有没有放 IPv6 入站（很多光猫/路由器默认拦），`journalctl -t pa-v6 -f` 看同步与 DDNS

## Cloudflare Tunnel 线路（零成本验证用，`cf-tunnel/`）

没有中转 VPS 时，用它先验证宿舍出口的效果：本机跑 sing-box（VLESS over WebSocket，只听 127.0.0.1），cloudflared 主动外连 Cloudflare，用户连 `https://<域名>:443`。不依赖 `install.sh`、WireGuard 和中转，可以单独装。

```bash
sudo bash cf-tunnel/install-cf.sh                          # 临时隧道：随机 *.trycloudflare.com，重启就变，不需要 Cloudflare 账号
sudo cloudflared tunnel login                              # 固定域名第一步：浏览器里授权域名（只做一次）
sudo CF_HOST=ph.example.com bash cf-tunnel/install-cf.sh   # 固定域名第二步：建隧道、加 CNAME、起服务
sudo bash cf-tunnel/test-cf.sh                             # 自测：出口 IP、吞吐、内网拦截
sudo CF_HOST=ph.example.com CF_PREFER_IPS="104.16.1.1 104.18.1.1 162.159.1.1" bash cf-tunnel/install-cf.sh   # 可选：优选 IP
```

- 客户端配置在 `/etc/proxy-accelerator/cf/clash-cf.yaml`，是带策略组和分流规则的完整配置，Clash Verge 直接导入即可；安装结束时也会打印手机用的 `vless://` 链接
- 订阅链接：把 `clash-cf.yaml` 放进 `<随机 token>/ph-cf.yaml`，连同一个设置 `Content-Type: text/yaml` 与 `Profile-Update-Interval` 的 `_headers` 打成 zip，在 Cloudflare 控制台 Workers & Pages → Create → Upload your static files 上传成一个纯静态 Worker，再在它的 Domains 页绑定 `sub.<域名>`（workers.dev 国内不通）。链接形如 `https://sub.<域名>/<token>/ph-cf.yaml`，其余路径都是 404；配置变了要重新上传（New deployment）
- 优选 IP（`CF_PREFER_IPS`）：每个 IP 多生成一个节点，只把连接地址换成该 Cloudflare 入口 IP，SNI / Host / 凭据不变；配置里加 `♻️ 自动选优`（url-test）并设为默认，由客户端自己挑当地最快的入口。IP 节点不需要解析节点域名，顺带排除客户端 DNS 问题。候选 IP 先用 `curl --resolve <域名>:443:<IP>` 确认能完成 WebSocket 握手（104.16–104.19.x、162.159.x 实测可用，172.64.1.1 不可用）
- 降延迟（2026-11-30）：节点日志显示国内客户端经 Cloudflare 到本机往返一次中位约 400 ms、P90 约 1.2 s，而本机解析加拨号只要几十毫秒，慢在路上不在本机。因此服务端开 `multiplex`、WS `max_early_data`，客户端节点带 `smux`（h2mux）和早期数据，新请求复用已有连接，少走 TCP+TLS+WS 三次握手；本机无 IPv6 时 `resolve` 只取 A 记录。菲律宾本地实测访问新站点中位耗时 800 ms → 500 ms，旧配置的客户端仍可连接。排障时用 `CF_LOG_LEVEL=info` 重跑安装脚本可记录每条连接的来源 IP 与耗时
- 国内可达性（2026-11-29，92 个国内拨测节点，HTTPS）：成功约 85%，域名解析无污染；失败集中在新疆、福建福州和各地联通，与同组 IP 上的其他域名失败率相同，属于国内到 Cloudflare 免费入口的普遍波动，不是域名被封
- sing-box 路由先解析域名再拒绝内网地址，外部用户不能借它访问宿舍局域网和本机；另封 25 端口和 BT
- **限制**：只有 TCP 上的 WebSocket，没有 Hysteria2 / Reality；单用户、静态配置，不接订阅服务，没有流量统计和限速；大流量代理不符合 Cloudflare 免费套餐的预期用途，可能被限速
- 实测（2026-11-26，PLDT 有线，自测绕 Cloudflare 一圈）：临时隧道（入口 HKG）下行约 100–150 Mbps，上行约 30–90 Mbps；固定域名（免费套餐入口，PLDT 被绕到 SIN）下行只有 2–10 Mbps，但不经隧道直连同一入口也是这个速度，慢在"宿舍本机 → 免费套餐入口"这一段，与隧道和节点无关。**在宿舍本机测固定域名没有参考价值**，`test-cf.sh` 会打印入口基线帮助区分；国内到 Cloudflare 这一段必须让国内用户实测
- WSL 里跑时要保证发行版不被自动关停（登录时起一个 `wsl -d <发行版> --exec /bin/sleep infinity`），否则没有会话时 WSL 会停，隧道跟着断

验证（在中转上）：`curl --interface wg0 -4 -s https://ip.sb` 显示本机的菲律宾 IP。
