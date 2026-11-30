#!/usr/bin/env bash
# 逐层模拟客户端连接 VPN 节点，判定故障在客户端还是服务端。
#
#   bash vpn-probe.sh                       全部 vpn 角色节点（自动发现端口）
#   bash vpn-probe.sh <ip> [<ip> ...]       指定节点
#   bash vpn-probe.sh --udp-window          额外验证 UDP 到达性（本机发包 + 节点抓包）
#
# 层次:
#   L0 节点侧盘点  服务状态、实际监听端口、wg 握手计数（一次 ssh 拿全）
#   L1 登录网关    HTTPS 状态与证书
#   L2 TCP 可达    从本机握每个发现到的 VPN 端口
#   L3 TLS 特征    Reality 应透传 dest 证书
#   L4 UDP 到达    WG/Hysteria2/IKE 端口是否收到本机包（需 --udp-window）
#   L5 就地握手    节点本机起真客户端走 Reality 出网（凭据不出节点）
#
# 兼容 macOS 自带 bash 3.2（不用 mapfile / 关联数组）。不打印密钥、密码或 UUID。

VPN_PROBE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLEET="${VPN_PROBE_DIR}/fleet.sh"
cd "$VPN_PROBE_DIR" || exit 1

UDP_WINDOW=0
TARGETS=()
for a in "$@"; do
    case "$a" in
        --udp-window) UDP_WINDOW=1 ;;
        -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
        *) TARGETS+=("$a") ;;
    esac
done

pass=0; fail=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
info() { printf  '       %s\n' "$1"; }

# 每台节点的发现结果落在独立文件，避免 bash 3.2 没有关联数组
WORK="$(mktemp -d "${TMPDIR:-/tmp}/vpnprobe.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# ------------------------------------------------------------------ 目标清单
if [ ${#TARGETS[@]} -eq 0 ]; then
    while read -r h; do [ -n "$h" ] && TARGETS+=("$h"); done \
        < <(bash "$FLEET" hosts 2>/dev/null | awk '$3 ~ /vpn/ {print $1}')
fi
[ ${#TARGETS[@]} -gt 0 ] || { echo "没有目标节点"; exit 1; }
echo "探测目标 ${#TARGETS[@]} 台: ${TARGETS[*]}"
echo

# ------------------------------------------------------------------ L1 登录网关
echo "== L1 登录网关（客户端取节点列表/凭据处）"
for host in api.ok123find.top api.sspacee.com api.ok124find.top; do
    code=$(curl -sS -m 10 -o /dev/null -w '%{http_code}' "https://${host}/vvv/api/noapp/ping.json" 2>/dev/null)
    if echo | timeout 10 openssl s_client -connect "${host}:443" -servername "$host" 2>/dev/null \
         | openssl x509 -noout -checkend 86400 >/dev/null 2>&1; then
        cert="证书剩余>24h"
    else
        cert="证书即将过期或取不到"
    fi
    [ "$code" = "200" ] && ok "$host HTTP $code，$cert" || bad "$host HTTP ${code:-无响应}，$cert"
done
echo

# ------------------------------------------------------- 每台节点 L0 / L2 / L5
for ip in "${TARGETS[@]}"; do
    echo "== $ip"
    remote=$(timeout 150 bash "$FLEET" run "$ip" "
        echo '###SVC'; systemctl is-active xray sing-box wg-quick@wg0 strongswan 2>/dev/null | tr '\n' ' '; echo
        echo '###TCP'; ss -lnt 2>/dev/null | awk 'NR>1{split(\$4,a,\":\"); print a[length(a)]}' | sort -un | tr '\n' ' '; echo
        echo '###UDP'; ss -lnu 2>/dev/null | awk 'NR>1{split(\$4,a,\":\"); print a[length(a)]}' | sort -un | tr '\n' ' '; echo
        echo '###WG';  wg show wg0 latest-handshakes 2>/dev/null | tr '\n' ' '; echo
        echo '###XCHK'; cd /root/work/myconf/shell 2>/dev/null && timeout 90 bash vpn.sh xray check 2>&1 | grep -E 'gstatic 返回|FAIL' | head -4
    " 2>&1 | tr -d '\r')

    svc=$(sed -n '/###SVC/,/###TCP/p' <<<"$remote" | sed '1d;$d' | head -1)
    tcp_ports=$(sed -n '/###TCP/,/###UDP/p' <<<"$remote" | sed '1d;$d' | tr -d '\n')
    udp_ports=$(sed -n '/###UDP/,/###WG/p' <<<"$remote" | sed '1d;$d' | tr -d '\n')
    wg_hs=$(sed -n '/###WG/,/###XCHK/p' <<<"$remote" | sed '1d;$d' | head -1)
    xchk=$(sed -n '/###XCHK/,$p' <<<"$remote" | sed '1d')

    if [ -z "$svc" ] && [ -z "$tcp_ports" ]; then
        bad "$ip 节点侧无响应（SSH 不通：host key 变更 / 超时 / 机器失联）"
        echo
        continue
    fi

    info "服务(xray sing-box wg strongswan): ${svc:-未知}"
    info "监听 tcp: ${tcp_ports:-无}"
    info "监听 udp: ${udp_ports:-无}"
    if [ -z "$wg_hs" ]; then info "wg0: 无对端握手记录"; else info "wg0 最近握手: $wg_hs"; fi

    # 只保留 VPN 协议端口，跳过网站/数据库/管理端口
    vpn_tcp=""
    for p in $tcp_ports; do
        case "$p" in
            80|443|2096|8388|8443|8880|51820) vpn_tcp="$vpn_tcp $p" ;;
        esac
    done
    printf '%s\n' "$vpn_tcp" > "$WORK/$ip.tcp"
    udp_keep=""
    for p in $udp_ports; do
        case "$p" in
            500|4500|8080|8081|51820|8444) udp_keep="$udp_keep $p" ;;
        esac
    done
    printf '%s\n' "$udp_keep" > "$WORK/$ip.udp"

    for p in $vpn_tcp; do
        if nc -z -G 6 "$ip" "$p" >/dev/null 2>&1; then
            ok "tcp/$p 从本机可握手"
        else
            bad "tcp/$p 从本机不可达"
        fi
    done

    if echo "$xchk" | grep -qE 'gstatic 返回 HTTP (204|200)'; then
        ok "Reality 就地握手成功（服务端 VLESS+Reality 端到端可用）"
    elif [ -n "$xchk" ]; then
        bad "Reality 就地握手失败"; printf '%s\n' "$xchk" | grep FAIL | head -3 | sed 's/^/       /'
    else
        info "无 Reality 就地自检输出（该节点可能不跑 xray，或缺 /root/work/myconf）"
    fi
    echo
done

# ---------------------------------------------------------- L3 Reality dest 证书
echo "== L3 Reality dest 证书透传"
for ip in "${TARGETS[@]}"; do
    for p in 443 2096; do
        grep -qw "$p" "$WORK/$ip.tcp" 2>/dev/null || continue
        cn=$(echo | timeout 10 openssl s_client -connect "${ip}:${p}" -servername www.samsung.com 2>/dev/null \
             | openssl x509 -noout -subject 2>/dev/null | sed -n 's/.*CN *= *//p')
        [ -n "$cn" ] && ok "$ip:$p 透传 dest 证书（CN=$cn）" || bad "$ip:$p 未透传 dest 证书"
    done
done
echo

# ------------------------------------------------------------------- L4 UDP 到达
if [ "$UDP_WINDOW" = "1" ]; then
    echo "== L4 UDP 到达性（本机发包 + 节点抓包）"
    caps=""
    for ip in "${TARGETS[@]}"; do
        up=$(cat "$WORK/$ip.udp" 2>/dev/null)
        [ -n "$up" ] || continue
        bpf=""
        for p in $up; do [ -n "$bpf" ] && bpf="$bpf or "; bpf="${bpf}port $p"; done
        f="$WORK/cap-$ip.txt"
        ( timeout 90 bash "$FLEET" run "$ip" "timeout 45 tcpdump -ni eth0 -c 40 -l 'udp and ($bpf)' 2>/dev/null" >"$f" 2>&1 ) &
        caps="$caps $ip:$f"
    done
    if [ -z "$caps" ]; then
        info "没有节点报告 UDP 端口，跳过"
    else
        # 抓包窗口内分批发：ssh + tcpdump 启动有快有慢，一次发完会被时序骗到
        i=0
        while [ $i -lt 5 ]; do
            sleep 5
            for ip in "${TARGETS[@]}"; do
                for p in $(cat "$WORK/$ip.udp" 2>/dev/null); do
                    printf 'probe' | nc -u -w2 "$ip" "$p" >/dev/null 2>&1
                done
            done
            i=$((i+1))
        done
        wait
        for e in $caps; do
            ip=${e%%:*}; f=${e#*:}
            n=$(grep -c '> ' "$f" 2>/dev/null)
            [ -z "$n" ] && n=0
            if [ "$n" -ge 3 ]; then
                ok "$ip 收到 $n 个本机 UDP 包"
            elif grep -q 'listening on' "$f" 2>/dev/null; then
                bad "$ip 抓包已就绪但没收到 UDP 包（上游丢弃或防火墙拦截）"
            else
                bad "$ip 抓包未就绪 / SSH 失败，无法判定"
            fi
        done
    fi
    echo
fi

# ---------------------------------------------------------------------- 汇总
echo "== 汇总: ok=$pass fail=$fail"
echo "解读:"
echo "  全绿但客户端连不上 -> 客户端/账号侧（登录态、订阅、描述文件、App 版本）"
echo "  tcp/udp 不可达     -> 该节点该协议或其上游被阻断"
echo "  节点侧无响应       -> SSH/机器问题，需看供应商控制台"
