#!/usr/bin/env python3
"""把数据库 proxyLinks 单元格解析成可运行的 xray/sing-box 客户端配置。
凭据只写临时配置文件，不打印。用法: parse.py <cell> <proto> <out.json> <engine>
成功时 stdout 打印 SOCKS 端口。"""
import sys, json, base64, socket

cell, proto, out, engine = sys.argv[1:5]

KEYS = {"vmess": ["vmess"], "vless-reality": ["vless-reality", "vless"],
        "trojan": ["trojan"], "shadowsocks": ["ss", "shadowsocks"],
        "hysteria2": ["hysteria2", "hy2"]}

raw = cell.strip()
link = raw
if raw.startswith("{"):
    d = json.loads(raw)
    for k in KEYS.get(proto, [proto]):
        if k in d and d[k]:
            link = d[k]
            break
    else:
        print("NOKEY", list(d), file=sys.stderr); sys.exit(3)
link = link.split("#", 1)[0]   # 去掉链接尾部备注（JSON 内不能先剥）

if not link.startswith(("vmess://", "vless://", "trojan://", "ss://", "hysteria2://")):
    print("NOLINK", link[:12], file=sys.stderr); sys.exit(3)

import urllib.parse as u
s = socket.socket(); s.bind(("127.0.0.1", 0)); sp = s.getsockname()[1]; s.close()

sch, rest = link.split("://", 1)
q = {}
if "?" in rest:
    rest2, qs = rest.split("?", 1)
    q = dict(kv.split("=", 1) for kv in qs.split("&") if "=" in kv)
else:
    rest2 = rest
host = port = None
userinfo = rest2
if "@" in rest2:
    userinfo, hp = rest2.rsplit("@", 1)
    host, _, p = hp.partition(":")
    port = int(p) if p else None
userinfo = u.unquote(userinfo)

if engine == "xray":
    if sch == "vless":
        stream = {"network": q.get("type", "tcp"),
                  "security": "reality" if q.get("pbk") else ("tls" if q.get("security") == "tls" else "none")}
        if q.get("type") == "ws":
            stream["wsSettings"] = {"path": q.get("path", "/") or "/"}
        if q.get("pbk"):
            stream["realitySettings"] = {"serverName": q.get("sni", ""),
                                          "fingerprint": q.get("fp", "chrome"),
                                          "publicKey": q["pbk"], "shortId": q.get("sid", "")}
        elif stream["security"] == "tls":
            stream["tlsSettings"] = {"serverName": q.get("sni", host),
                                      "allowInsecure": q.get("insecure") == "1"}
        ob = {"tag": "proxy", "protocol": "vless",
              "settings": {"vnext": [{"address": host, "port": port,
                                       "users": [{"id": userinfo, "encryption": q.get("encryption", "auto"),
                                                  "flow": q.get("flow", "")}]}]},
              "streamSettings": stream}
    elif sch == "trojan":
        stream = {"network": q.get("type", "tcp"), "security": "tls",
                  "tlsSettings": {"serverName": q.get("sni", host),
                                   "allowInsecure": q.get("insecure") == "1"}}
        if q.get("type") == "ws":
            stream["wsSettings"] = {"path": q.get("path", "/") or "/"}
        ob = {"tag": "proxy", "protocol": "trojan",
              "settings": {"servers": [{"address": host, "port": port, "password": userinfo}]},
              "streamSettings": stream}
    elif sch == "ss":
        b = userinfo
        if ":" not in b:      # 链接里 method:password 整体 base64
            b = base64.b64decode(b + "=" * (-len(b) % 4)).decode("utf-8", "replace")
        m = b.split(":", 1)
        ob = {"tag": "proxy", "protocol": "shadowsocks",
              "settings": {"servers": [{"address": host, "port": port,
                                         "method": m[0], "password": m[1] if len(m) > 1 else ""}]},
              "streamSettings": {"network": "tcp"}}
    elif sch == "vmess":
        b = u.unquote(userinfo)
        j = json.loads(base64.b64decode(b + "=" * (-len(b) % 4)).decode("utf-8", "replace"))
        stream = {"network": j.get("net", "tcp"), "security": "tls" if j.get("tls") else "none"}
        if j.get("net") == "ws":
            ws = {"path": j.get("path", "/") or "/"}
            if j.get("host"): ws["headers"] = {"Host": j["host"]}
            stream["wsSettings"] = ws
        ob = {"tag": "proxy", "protocol": "vmess",
              "settings": {"vnext": [{"address": j.get("add", host), "port": int(j.get("port", port or 443)),
                                       "users": [{"id": j.get("id", ""), "alterId": int(j.get("aid", 0))}]}]},
              "streamSettings": stream}
    else:
        print("ENGINE_NO_SUPPORT", sch, file=sys.stderr); sys.exit(4)
    cfg = {"log": {"loglevel": "error"},
           "inbounds": [{"tag": "in", "port": sp, "protocol": "socks",
                         "settings": {"auth": "noauth", "udp": True}}],
           "outbounds": [ob, {"tag": "direct", "protocol": "direct"}]}
else:  # sing-box
    if sch == "hysteria2":
        ob = {"type": "hysteria2", "server": host, "server_port": port, "password": userinfo,
              "tls": {"enabled": True, "server_name": q.get("sni", ""),
                      "insecure": q.get("insecure") == "1"}}
    elif sch == "trojan":
        ob = {"type": "trojan", "server": host, "server_port": port, "password": userinfo,
              "tls": {"enabled": True, "server_name": q.get("sni", host),
                      "insecure": q.get("insecure") == "1"}}
        if q.get("type") == "ws": ob["transport"] = {"type": "ws", "path": q.get("path", "/") or "/"}
    elif sch == "ss":
        b = userinfo
        if ":" not in b:
            b = base64.b64decode(b + "=" * (-len(b) % 4)).decode("utf-8", "replace")
        m = b.split(":", 1)
        ob = {"type": "shadowsocks", "server": host, "server_port": port,
              "method": m[0], "password": m[1] if len(m) > 1 else ""}
    elif sch == "vmess":
        b = u.unquote(userinfo)
        j = json.loads(base64.b64decode(b + "=" * (-len(b) % 4)).decode("utf-8", "replace"))
        ob = {"type": "vmess", "server": j.get("add", host),
              "server_port": int(j.get("port", port or 443)), "uuid": j.get("id", ""),
              "tls": {"enabled": bool(j.get("tls"))}}
        if j.get("net") == "ws":
            t = {"type": "ws", "path": j.get("path", "/") or "/"}
            if j.get("host"): t["headers"] = {"Host": j["host"]}
            ob["transport"] = t
    elif sch == "vless":
        tls = {"enabled": True, "server_name": q.get("sni", "")}
        if q.get("pbk"):
            tls["reality"] = {"public_key": q["pbk"], "short_id": q.get("sid", "")}
            tls["utls"] = {"enabled": True, "fingerprint": q.get("fp", "chrome")}
        else:
            tls["server_name"] = q.get("sni", host); tls["insecure"] = True
        ob = {"type": "vless", "server": host, "server_port": port, "uuid": userinfo,
              "packet_encoding": "xudp", "tls": tls}
        if q.get("flow"): ob["flow"] = q["flow"]
        if q.get("type") == "ws": ob["transport"] = {"type": "ws", "path": q.get("path", "/") or "/"}
    else:
        print("ENGINE_NO_SUPPORT", sch, file=sys.stderr); sys.exit(4)
    cfg = {"log": {"level": "error"},
           "inbounds": [{"type": "socks", "listen": "127.0.0.1", "listen_port": sp}],
           "outbounds": [dict(tag="out", **ob)], "route": {"final": "out"}}

open(out, "w").write(json.dumps(cfg))
print(sp)
