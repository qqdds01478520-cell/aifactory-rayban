#!/usr/bin/env python3
"""F 段（2026-12-16 CWO）：對話軍師端到端。app 帶 -coachDemo 啟動（模擬眼鏡餵兩句殺價台詞）→
真的打 convo-coach 雲端 AI → 提示上鏡片。這裡用官方 MockDevice MCP 讀鏡片，必須讀到「💡 …」。
用法：python3 mcp_coach.py <mcp_server.py> <bundle_id> <udid> <out_dir>
"""
import json, subprocess, sys, time

SERVER, BUNDLE, UDID, OUT = sys.argv[1:5]
proc = subprocess.Popen(["python3", SERVER, "--platform", "ios"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                        text=True, encoding="utf-8")
_id = 0


def rpc(method, params=None):
    global _id
    _id += 1
    proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": _id, "method": method, "params": params or {}}) + "\n")
    proc.stdin.flush()
    while True:
        line = proc.stdout.readline()
        if not line:
            raise RuntimeError("MCP 伺服器關掉了")
        msg = json.loads(line)
        if msg.get("id") == _id:
            return msg


def tool(name, **args):
    res = rpc("tools/call", {"name": name, "arguments": args}).get("result", {})
    text = "".join(c.get("text", "") for c in res.get("content", []) if c.get("type") == "text")
    try:
        return json.loads(text)
    except ValueError:
        return {"_text": text}


def strings(node, out):
    if isinstance(node, dict):
        for v in node.values():
            if isinstance(v, str):
                out.append(v)
            strings(v, out)
    elif isinstance(node, list):
        for v in node:
            strings(v, out)
    return out


rpc("initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "cwo-ci", "version": "1"}})
c = tool("mock_connect", bundle_id=BUNDLE, udid=UDID, timeout_s=40)
print("connect", c.get("status"), flush=True)
seen, tip = [], None
end = time.time() + 60
while time.time() < end:
    s = strings(tool("mock_display_content").get("tree"), [])
    joined = " | ".join(x for x in s if any(ch > "\u2e80" for ch in x))
    if joined and joined not in seen:
        seen.append(joined)
        print("鏡片：", joined, flush=True)
    hit = [x for x in s if x.startswith("💡 ") and len(x) > 3]
    if hit:
        tip = hit[0]
        break
    time.sleep(0.5)
proc.stdin.close()
try:
    proc.wait(timeout=5)
except subprocess.TimeoutExpired:
    proc.terminate()
ok = bool(tip)
json.dump({"ok": ok, "tip": tip, "lens_history": seen}, open(f"{OUT}/F_coach_result.json", "w", encoding="utf-8"),
          ensure_ascii=False, indent=1)
print(("✅ 軍師提示上鏡片：" + tip) if ok else "❌ 60 秒內鏡片沒出現 💡 提示", flush=True)
sys.exit(0 if ok else 1)
