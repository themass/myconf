#!/usr/bin/env bash
# 逐协议模拟客户端：从本机网络经 sing-box 连该节点的每种协议，报告能否取回外网内容。
# 凭据只经管道与临时文件，不打印到终端。
#   bash client-sim-proto.sh <ip>
MYCONF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$MYCONF_DIR" || exit 1
ip="${1:?用法: client-sim-proto.sh <ip>}"
command -v sing-box >/dev/null 2>&1 || { echo "需要 sing-box"; exit 1; }

LINKS="$(mktemp "${TMPDIR:-/tmp}/links.XXXXXX")"
timeout 150 bash shell/fleet.sh run "$ip" \
    "cd /root/work/myconf/shell && bash vpn.sh links 2>/dev/null" 2>/dev/null | tr -d '\r' \
    | grep -E '^(vless|trojan|vmess|ss|hysteria2)://' > "$LINKS"
n=$(wc -l < "$LINKS" | tr -d ' ')
echo "== $ip 取到 $n 条协议链接"
i=0
while IFS= read -r link; do
    i=$((i+1))
    cfg=$(mktemp "${TMPDIR:-/tmp}/p.XXXXXX.json"); log=$(mktemp "${TMPDIR:-/tmp}/plog.XXXXXX")
    kind=$(printf '%s' "$link" | sed 's|://.*||')
    python3 - "$link" "$cfg" <<'PY'
import sys,json,base64,socket,urllib.parse as u
link,out=sys.argv[1:3]
s=socket.socket(); s.bind(('127.0.0.1',0)); sp=s.getsockname()[1]; s.close()
def ob(**kw): return kw
try:
    fr=u.urlparse(link); q=dict(kv.split('=',1) for kv in fr.query.split('&') if '=' in kv)
    host=fr.hostname; port=int(fr.port or 443)
    if fr.scheme=='trojan':
        o={"type":"trojan","server":host,"server_port":port,"password":u.unquote(fr.username or ""),
           "tls":{"enabled":True,"server_name":q.get("sni",host),"insecure":True}}
    elif fr.scheme=='ss':
        method=u.unquote(fr.username or "")
        o={"type":"shadowsocks","server":host,"server_port":port,
           "method":method.split(":")[0],"password":method.split(":",1)[1] if ":" in method else ""}
        if q.get("plugin"): o["plugin"]=q["plugin"]; o["plugin_opts"]=q.get("plugin-opts","")
    elif fr.scheme=='hysteria2':
        o={"type":"hysteria2","server":host,"server_port":port,"password":u.unquote(fr.username or ""),
           "tls":{"enabled":True,"server_name":q.get("sni",host),"insecure":True}}
    elif fr.scheme=='vless':
        tls={"enabled":True,"server_name":q.get("sni",""),"reality":{"public_key":q.get("pbk",""),"short_id":q.get("sid","")},
             "utls":{"enabled":True,"fingerprint":"chrome"}} if q.get("pbk") else \
            {"enabled":True,"server_name":q.get("sni",host),"insecure":True}
        o={"type":"vless","server":host,"server_port":port,"uuid":fr.username,
           "packet_encoding":"xudp","flow":"xtls-rprx-vision","tls":tls}
        if q.get("type")=="ws": o["transport"]={"type":"ws","path":q.get("path","/")}
    elif fr.scheme=='vmess':
        j=json.loads(base64.b64decode(u.unquote(fr.username or "")+"=="))
        tls={"enabled":bool(j.get("tls"))}
        if j.get("host") or j.get("path"):
            t={"type":"ws","path":j.get("path","/") or "/"}
            if j.get("host"): t["headers"]={"Host":j["host"]}
            o={"type":"vmess","server":j["add"],"server_port":int(j["port"]),"uuid":j["id"],"tls":tls,"transport":t}
        else:
            o={"type":"vmess","server":j["add"],"server_port":int(j["port"]),"uuid":j["id"],"tls":tls}
    else:
        sys.exit(2)
except SystemExit: raise
except Exception as e:
    print("PARSE_FAIL",e); sys.exit(2)
cfg={"log":{"level":"error"},"inbounds":[{"type":"socks","listen":"127.0.0.1","listen_port":sp}],
     "outbounds":[dict(tag="out",**o)],"route":{"final":"out"}}
open(out,'w').write(json.dumps(cfg)); print(sp)
PY
    sp=$(python3 -c "import json;print(json.load(open('$cfg'))['inbounds'][0]['listen_port'])" 2>/dev/null)
    if [ -z "$sp" ]; then printf '  %-12s 链接无法解析\n' "$kind"; rm -f "$cfg" "$log"; continue; fi
    timeout 20 sing-box check -c "$cfg" >/dev/null 2>&1 || { printf '  %-12s 配置校验失败\n' "$kind"; rm -f "$cfg" "$log"; continue; }
    timeout 50 sing-box run -c "$cfg" >"$log" 2>&1 &
    pid=$!; sleep 3
    code=$(curl -sS -m 15 --http0.9 -x "socks5h://127.0.0.1:$sp" -o /dev/null -w '%{http_code}' http://www.gstatic.com/generate_204 2>/dev/null)
    hcode=$(curl -sS -m 18 -x "socks5h://127.0.0.1:$sp" -o /dev/null -w '%{http_code}' https://api.github.com/ 2>/dev/null)
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    err=$(grep -oiE 'handshake|refused|timeout|i/o deadline|bad request|unsupported|certificate' "$log" 2>/dev/null | sort -u | tr '\n' ',' )
    printf '  %-12s 明文=%s  HTTPS=%s  %s\n' "$kind" "${code:-000}" "${hcode:-000}" "${err}"
    rm -f "$cfg" "$log"
done < "$LINKS"
rm -f "$LINKS"
