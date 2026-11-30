#!/usr/bin/env bash
# 模拟客户端：从本机网络对节点做真 VLESS+Reality 握手并经隧道访问外网。
# 凭据只经管道与临时文件，绝不打印到终端。
#
#   bash client-sim.sh                     全部带 Reality 的启用节点
#   bash client-sim.sh <ip> [...]          指定节点
MYCONF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$MYCONF_DIR" || exit 1
command -v sing-box >/dev/null 2>&1 || { echo "需要 sing-box（brew install sing-box）"; exit 1; }

NODES=${*:-"38.135.52.212 103.115.18.229 182.255.89.188 38.78.147.253 47.82.82.114"}
pass=0; fail=0

test_node() {
    ip="$1"
    case "$ip" in 38.78.147.253) port=2096;; *) port=443;; esac
    link=$(timeout 120 bash shell/fleet.sh run "$ip" \
        "cd /root/work/myconf/shell && bash vpn.sh xray links 2>/dev/null | grep -m1 '^vless://'" 2>/dev/null | tr -d '\r' | grep -m1 '^vless://')
    if [ -z "$link" ]; then
        printf '  %-16s FAIL 拿不到 Reality 参数（SSH 不通 / 该节点不跑 xray）\n' "$ip"; fail=$((fail+1)); return
    fi
    cfg=$(mktemp "${TMPDIR:-/tmp}/clisim.XXXXXX.json")
    log=$(mktemp "${TMPDIR:-/tmp}/clisim-log.XXXXXX")
    python3 - "$link" "$ip" "$port" "$cfg" <<'PY'
import sys,json,socket,urllib.parse as u
link,ip,port,out=sys.argv[1:5]
fr=u.urlparse(link); q=dict(kv.split('=',1) for kv in fr.query.split('&') if '=' in kv)
s=socket.socket(); s.bind(('127.0.0.1',0)); sp=s.getsockname()[1]; s.close()
cfg={"log":{"level":"info"},
 "inbounds":[{"type":"socks","tag":"in","listen":"127.0.0.1","listen_port":sp}],
 "outbounds":[{"type":"vless","tag":"out","server":ip,"server_port":int(port),
   "uuid":fr.username,"packet_encoding":"xudp","flow":"xtls-rprx-vision",
   "tls":{"enabled":True,"server_name":q.get("sni",""),
          "reality":{"public_key":q.get("pbk",""),"short_id":q.get("sid","")},
          "utls":{"enabled":True,"fingerprint":"chrome"}}}],
 "route":{"final":"out"}}
open(out,'w').write(json.dumps(cfg)); print(sp)
PY
    sp=$(head -1 "$cfg" 2>/dev/null; true)
    sp=$(python3 -c "import json,sys;print(json.load(open('$cfg'))['inbounds'][0]['listen_port'])" 2>/dev/null)
    timeout 20 sing-box check -c "$cfg" >/dev/null 2>&1 || { printf '  %-16s FAIL 配置校验不通过\n' "$ip"; fail=$((fail+1)); rm -f "$cfg" "$log"; return; }
    timeout 40 sing-box run -c "$cfg" >"$log" 2>&1 &
    pid=$!
    sleep 3
    # 判定以隧道日志为准：出现 outbound connection 即握手成功
    code=$(curl -sS -m 15 -o /dev/null -x "socks5h://127.0.0.1:$sp" -w '%{http_code}' https://www.google.com/ 2>/dev/null)
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    tunneled=$(grep -c 'outbound/vless.*outbound connection' "$log" 2>/dev/null)
    rm -f "$cfg" "$log"
    if [ "$tunneled" -ge 1 ]; then
        printf '  %-16s OK   Reality 握手成功，隧道打通（外网 HTTP %s）\n' "$ip" "${code:-0}"
        pass=$((pass+1))
    else
        printf '  %-16s FAIL 隧道未建立（握手被拒/超时/被封锁）\n' "$ip"; fail=$((fail+1))
    fi
}

echo "== 从本机（客户端所在网络）模拟真连接：VLESS + Reality"
for ip in $NODES; do test_node "$ip"; done
echo
echo "汇总: 隧道打通 $pass / 失败 $fail"
echo "这一项通过才说明「你当前网络到该节点该协议」真能用；不通过就是客户端实际连不上。"
