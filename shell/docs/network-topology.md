# 网络拓扑

截止 2026-11-14，从各机器实测（`fleet.sh status` / `ss` / `nginx -T` / `dig`）整理，不是凭记忆。

## 一句话

一台应用机挂 5 个公网 IP 跑所有网站，一台阿里云机器跑数据库/缓存/RADIUS，一台老机器 8.217.122.83 兼做 book 站和 ok123find.top 的入口，另外 6 台散落在各机房的机器都是 VPN 节点。

## 域名层

| 域名 | 解析到 | 谁在服务 |
|---|---|---|
| sspacee.com / www | 64.32.22.150 | 应用机：301 → https://jc.sspacee.com |
| jc.sspacee.com | 64.32.22.150 | 应用机：JobCome（Next.js + API） |
| gpt.sspacee.com | 64.32.22.150 | 应用机：New API |
| ok123find.top / www | 8.217.122.83 | 8.217.122.83 反代 → 应用机 104.160.191.87 的 WordPress |
| book.ok123find.top | 8.217.122.83 | 8.217.122.83：openapi 反代 |
| api.ok123find.top / file.ok123find.top | 8.217.122.83 | 8.217.122.83：openapi 反代 |
| api.sspacee.com | 8.217.122.83 | 8.217.122.83：api.ok123find.top 的镜像（2026-11-26 起有独立 vhost） |
| file/book/game/livekit.sspacee.com | 待改 | 83 上镜像 vhost 已装好（自签占位证书）；A 记录还在 64.32.22.150，DNSOwl 改到 8.217.122.83 后用 certbot 换正式证书 |
| mysql.sspacee.com | 47.82.163.162 | 基础组件机：MySQL（业务库 `vpn`） |
| newdb.sspacee.com | 47.82.163.162 | 同上，历史名字，ss-panel 在用 |
| redis.sspacee.com | 47.82.163.162 | 基础组件机：Redis 6380（vvv-link 在用） |
| radius.sspacee.com | 47.82.163.162 | 基础组件机：FreeRADIUS（VPN 节点靠它认证） |

DNS 在 DNSOwl（`ns1/2/3.dnsowl.com`）。

> ok123find.top 的站点其实跑在应用机上，只是 DNS 还指着 8.217.122.83，所以那台做了一层反代。
> 哪天把 A 记录改到 64.32.22.150，8.217.122.83 上的 `acme-ok123find.conf` 就可以删掉。

## 机器

### 应用机 — 一块网卡 5 个公网 IP

`104.160.191.87`、`64.32.22.150`、`64.32.22.208`、`104.160.191.19`、`64.32.22.3`
（同一 machine-id，全部在 ens3 上；任何"某台机器连不上"的判断都要先想到这一点）

- 本地编译版 nginx 1.24.0，`/root/local/nginx-1.24.0`，配置快照见 `conf/nginx/app-87/`
- systemd unit `nginx.service`（本仓库补的，`ExecStartPre` 先 `nginx -t`）
- PHP 7.4 + php-fpm 池 `[web]` → `/home/web/var/run/php.sock`
- 跑的站点：
  - `jc.sspacee.com` — JobCome：Next.js `:3001`、API `:8000`
  - `gpt.sspacee.com` — New API `:3000`
  - `ok123find.top` — WordPress（`/home/web/webroot/wordpress`），HTTPS 用 Let's Encrypt 证书
  - `book.ok123find.top` — openapi 反代
  - `sspacee.com` — 只做跳转，301 到 jc
- 其它监听：`:8081`、`:8082`（python）、`:2000`（v2ray）、`:8888`、`:9002`
- **性能瓶颈**：WordPress 的 MySQL 在 47.82.163.162，RTT 172ms，一页 60+ 查询要 13–15 秒

### 基础组件机 — 47.82.163.162（SSH 22）

| 服务 | 端口 | 备注 |
|---|---|---|
| MySQL 8.0 | 6666 | 库：`wordpress`、`sspanel`、`vpn`、`radius`、`test` |
| PostgreSQL | 5432 | |
| Redis | 6380 | 只监听内网 172.17.31.6 |
| FreeRADIUS 3.2.10 | udp 1812/1813 | 21 个 NAS 客户端，`conf/radius/clients.conf` |
| OpenResty | 80/443 | 静态文件 `/home/file/html`，`:80` 返回 403 |

`mysql.sspacee.com` 和 `radius.sspacee.com` 都指这里。这台机器的 RAM 上跑着 pmcd/pmlogger（4330、44321）。

### 老 nginx 机 — 8.217.122.83

- 本地编译 nginx，配置在 `/root/local/nginx-1.24.0/conf/server/`
- `book.ok123find.top`、`api/file.ok123find.top`、`sspacee.com`（配置还在，但 DNS 已不指这里）
- `api.sspacee.com` / `book.sspacee.com` / `monitor.sspacee.com` 已于 2026-11-14 从 DNS 删除
  （原本解析到这台但没有对应 vhost，实测 404）。仓库里 `python/monitor/pingport.py` 仍写着
  `http://api.sspacee.com/vpn/api/noapp/ping.json`，域名删掉后它必然失败；该脚本没有 cron/service
  在跑，路径本身也是旧的（正确前缀是 `/vvv/`）。
- 真正在用的是 **`api.ok123find.top`**（`vpn.conf`，`/vvv/` 路由到后端），返回 200。`api.ok124find.top` 是它的备用域名，共用同一套路由
- 游戏模块（2026-11-22）：`/vvv/api/game/ws` 单独一块做 WebSocket 升级，`/vvv/api/game/v1/` 走 JSON。升级头靠 `conf/nginx/00-upgrade-map.conf` 的 `$connection_upgrade`；游戏这块不能用 `rewrite ... break`，要用带 URI 的 `proxy_pass` 并把 Host 写死成 `127.0.0.1:8888`，否则后端收到 `Host: vpn_server` 直接 400。实测握手返回 401（与直连后端一致，缺的是鉴权）
- ok123find.top 的 **反向代理入口**（当前 DNS 指向，等 DNS 迁移后可撤）
- 另有 `:8888` java 服务、`:8388` ss-server、`:9002` 本机 nginx_check
- 上面有 certbot，ok123find.top 的证书就是在这里签的
- 是一台 VPN 节点（登录服务也在这台）

### VPN 节点

| 机器 | SSH | 跑的东西 |
|---|---|---|
| 38.135.52.212 | 22 | 2026-11-21 新装（Ubuntu 20.04，洛杉矶，1 核/461M/9G，2G swap，BBR）：strongSwan（IKE 8081/NAT-T 8080，EAP-RADIUS）、Xray Reality `:443`（SNI www.samsung.com）、sing-box（VMess-WS 8880、Trojan 8443、SS 8388、Hysteria2 udp/8444）、WireGuard `wg0` 10.66.0.1/16。数据库 hostId 43117–43122，免费美国线路。本机实测 Reality（Google 204，2.3s）和 Hysteria2（204，1.3s）均通，出口即本机；IKEv2/WireGuard 未做真实客户端验证。WireGuard App 设备同步未启用。Trojan/Hysteria2 仍是自签证书 + insecure。本机到它的 SSH 直连时通时不通，安装经 103.115.18.229 跳板 |
| 182.255.89.188 | 22 | 2026-11-19 新装（Ubuntu 24.04，1 核/1G/25G，2G swap，BBR）：strongSwan（IKE 8081/NAT-T 8080，EAP-RADIUS）、Xray Reality `:443`（SNI www.samsung.com）、sing-box（VMess-WS 8880、Trojan 8443、SS 8388、Hysteria2 udp/8444）、WireGuard `wg0` 10.66.0.1/16。数据库 hostId 43111–43116，免费线路。本机实测 Reality 和 Hysteria2 均通（出口即本机）；IKEv2/WireGuard 未做真实客户端验证。WireGuard App 设备同步未启用。Trojan/Hysteria2 仍是自签证书 + insecure |
| 38.78.147.253 | 17966 | 全部服务在跑（2026-11-28 复核）：strongSwan（IKE 8081 / NAT-T 8080）、Xray Reality `:2096`、sing-box（VMess-WS 8880、Trojan 8443、SS 8388、Hysteria2 udp/8444）、WireGuard `wg0` 10.66.0.1/16。2026-11-18 曾因国内到它的 TCP 被阻断（SYN-ACK 回不去）停过 xray 与 sing-box 的 TCP 协议，当时只保留 UDP；**当时连服务带配置一起停了，而要求只是数据库 enable=0**，2026-11-28 已全部恢复并 enable=1。实测 2096/8880/8443/8388 从国内 TCP 可连，Reality 经日本节点握手 Google 204（0.33s）、出口即本机。SSH 从国内直连不通，需经 103.115.18.229 跳板 |
| 103.115.18.229 | 22 | 日本（东京，Ubuntu 20.04，1 核/461M/9G）：strongSwan（IKE 8081/NAT-T 8080，EAP-RADIUS）、Xray Reality `:443`（SNI www.samsung.com）、sing-box（VMess-WS 8880、Trojan 8443、SS 8388、Hysteria2 udp/8444）、WireGuard `wg0` 10.66.0.1/16。数据库 hostId 6010–6015。2026-11-21 补齐：VMess 的 hostId 从 0 改为 6010 并补上地区行；IKEv2 证书换成节点上的现用证书（CN=本机 IP，到 2029-11-14）；Reality 补上 proxyLinks；WireGuard 补上 clientAddress。本机实测 Reality（Google 204，1.4s）和 Hysteria2（204，2.2s）均通，出口即本机。Shadowsocks 行仍是 enable=0。IKEv2/WireGuard 未做真实客户端验证，WireGuard App 设备同步未启用。Trojan/Hysteria2 仍是自签证书 + insecure |
| 43.110.45.118 | 22 | xray `:443` |
| 8.217.122.83 | 22 | 见上，同时是节点 |
| 91.149.239.221 | 22 | vvv-link java `:8888`（登录服务），**SSH 时通时不通** |
| 64.32.22.208 | 22 | 就是应用机（同一台的另一个 IP） |
| 104.160.191.19 | — | 就是应用机（同一台的另一个 IP） |

所有节点的 RADIUS 客户端指向 `radius.sspacee.com:1812`，共享密钥在 `conf/radius/clients.conf`。

### 应用服务 — 104.160.191.87

- JobCome（agent）、New API、companion agent，web 根在 `/home/web/webroot/{job-come,new-api,companion-agent,testserverV,wordpress}`

### 新机 — 104.219.211.217（SSH **18425**，2026-11-28 复核）

- 现在的机器：Intel Xeon E3-1230 **v6** @3.5GHz，8 线程，15 GiB RAM，LVM `ubuntu-vg/ubuntu-lv` 892 GiB（`/` 用 6.8G），Ubuntu 24.04.1 / 6.8.0-151 内核，无 IPv6，主机名 `S202611264543`（像是 2026-11-26 重新开通的实例）。**AES-NI 在**（`/proc/cpuinfo` 有 `aes`），所以旧记录里"优先 ChaCha20"的结论对这台不再适用。
- **sshd 只监听 18425**（`Port 18425`，22/17874 无监听），root 密钥登录可用。fleet 清单已改成 `104.219.211.217:18425:app`。
- 2026-11-26 那台的一切都不在了：`/root/work/myconf` 不存在、没有 node/npm、`/etc/security/limits.d` 空、`99-bbr.conf` 与 `99-box-extra.conf` 没有、`ip_forward=0`、`tcp_fastopen=1`、eth0 根 qdisc 是 `mq`+pfifo_fast。只有 `/etc/sysctl.d/99-sysctl.conf` 里的 `bbr`/`fq` 还在生效（新连接已是 bbr/fq，但 `tc qdisc replace` 那步没做）。多队列网卡，IRQ 情况与旧机不同。
- 旧记录（2026-11-26，已过期，留作对照）：Supermicro X9SCL/X9SCM、E3-1230 **v2** 4c/8t、962 GiB、Ubuntu 24.04.5、SSH 17874；那台 CPU 没有 AES 单元（CPUID leaf1 ECX=0x7dbae3ff bit25=0，执行 AESENC 触发 #UD；实测 AES-256-GCM ≈361 MB/s、ChaCha20-Poly1305 ≈1.05 GB/s），当时做过 apt 全量升级、node 22、ffmpeg 6.1、BBR+fq、TFO/MTU probing。**这些都不适用于当前机器**，如再遇到那台硬件要重新判断。
- 部署：`bash shell/app-deploy.sh all --target 104.219.211.217 --port 18425`（见 `docs/deploy-plan-104219211217.md`）。切流仍未做，DNS 未改，旧机 64.32.22.150 / 83 继续运行。切流前还要办：47.82.163.162 的 Postgres 白名单加这个 IP、LiveKit 媒体端口（7881/3478 UDP）可达性验收、file/book/game/livekit.sspacee.com 的 DNS 与 certbot。
- 网络评价（见 2026-11-26 分析，针对该 IP，机器换了但仍适用）：不是 CN2/精品网；北京 ICMP min-RTT 186.6ms/抖动 35.8（150 是 236.5/95.0），1 Gbps 口，互联带宽实测 900 Mbit 级。

## 已知问题

1. **WordPress 慢**（13–15 秒/页）：跨机房 MySQL RTT 172ms × 60 条查询。要么迁本地 MySQL，要么上 Redis 对象缓存。
2. **ok123find.top 的证书续期**：目前由 8.217.122.83 上的 certbot 签、手工拷到应用机。DNS 改指应用机后，应在应用机上按 sspacee.com 同样的 webroot 方式续。
3. **91.149.239.221 SSH 不稳定**：多次出现连接超时，`fleet.sh` 对它的操作需要重试。
4. **应用机重启后**：nginx 和 php7.4-fpm 都已 enable，会自己起来。
5. **ok123find.com 没注册**（whois 无记录），不能配域名。

## 管理入口

```bash
cd shell
bash fleet.sh hosts        # 清单
bash fleet.sh status       # 各机服务 + 仓库版本
bash fleet.sh vpn restart  # 逐台重启 VPN
bash fleet.sh radius add-ip <ip>
```

机器清单在仓库根的 `.env`（不进 git）。
