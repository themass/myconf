#!/usr/bin/env bash
# 真客户端矩阵：用数据库里的 proxyLinks（客户端实际导入的链接），
# 以 xray（服务端同引擎；hysteria2 用 sing-box）从本机网络建立隧道并取外网内容。
# 凭据只写临时配置文件，不打印到终端。
#
#   bash client-matrix.sh                     默认四台（读 /tmp/links-<gw>.txt）
#   bash client-matrix.sh <gateway> [...]     指定节点
MYCONF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$MYCONF_DIR" || exit 1
command -v xray >/dev/null 2>&1 || { echo "需要 xray（brew install xray）"; exit 1; }

NODES=${*:-"103.115.18.229 182.255.89.188 38.135.52.212 38.78.147.253"}

one() {
    gw="$1"; proto="$2"; port="$3"; cell="$4"
    for engine in xray sing-box; do
        cfg=$(mktemp "${TMPDIR:-/tmp}/mx.XXXXXX.json")
        log=$(mktemp "${TMPDIR:-/tmp}/mxlog.XXXXXX")
        sp=$(python3 shell/lib/parse_link.py "$cell" "$proto" "$cfg" "$engine" 2>"$log")
        if [ -z "$sp" ]; then
            printf '  %-16s %-13s %-8s 链接不支持该内核\n' "$gw" "$proto" "$engine"
            rm -f "$cfg" "$log"; continue
        fi
        if [ "$engine" = xray ]; then
            if ! timeout 25 xray -test -config "$cfg" >/dev/null 2>&1; then
                printf '  %-16s %-13s %-8s 配置校验失败（xray 26 已移除 allowInsecure 之类）\n' "$gw" "$proto" "$engine"
                rm -f "$cfg" "$log"; continue
            fi
            timeout 55 xray -config "$cfg" >"$log" 2>&1 &
        else
            if ! timeout 20 sing-box check -c "$cfg" >/dev/null 2>&1; then
                printf '  %-16s %-13s %-8s 配置校验失败\n' "$gw" "$proto" "$engine"
                rm -f "$cfg" "$log"; continue
            fi
            timeout 55 sing-box run -c "$cfg" >"$log" 2>&1 &
        fi
        pid=$!
        sleep 3
        c1=$(curl -sS -m 15 -o /dev/null -w '%{http_code}' "http://www.gstatic.com/generate_204" --proxy "socks5h://127.0.0.1:$sp" 2>/dev/null)
        c2=$(curl -sS -m 18 -o /dev/null -w '%{http_code}' "https://api.github.com/" --proxy "socks5h://127.0.0.1:$sp" 2>/dev/null)
        kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
        if [ "${c1:-000}" = "204" ] || [ "${c2:-000}" = "200" ]; then
            printf '  %-16s %-13s %-8s OK   gstatic=%s github=%s\n' "$gw" "$proto" "$engine" "${c1:-000}" "${c2:-000}"
        else
            err=$(grep -oiE 'handshake failed|connection refused|timeout|deadline exceeded|certificate|unsupported|EOF' "$log" 2>/dev/null | sort -u | head -2 | tr '\n' ' ')
            printf '  %-16s %-13s %-8s FAIL gstatic=%s github=%s %s\n' "$gw" "$proto" "$engine" "${c1:-000}" "${c2:-000}" "$err"
        fi
        rm -f "$cfg" "$log"
    done
}

echo "== 数据库 proxyLinks 真连接（xray $(xray version 2>/dev/null | head -1 | awk '{print $2}') / sing-box $(sing-box version 2>/dev/null | awk 'NR==1{print $3}')）"
for gw in $NODES; do
    f="/tmp/links-$gw.txt"
    [ -s "$f" ] || { printf '%-16s 无链接文件（先取 %s）\n' "$gw" "$f"; continue; }
    while IFS='|' read -r proto port cell; do
        [ -n "$cell" ] || continue
        one "$gw" "$proto" "$port" "$cell"
    done < "$f"
done
echo
echo "OK = 隧道建立且取回真实外网内容（客户端可用）；FAIL = 客户端连不上。"
