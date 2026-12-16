#!/usr/bin/env python3
"""E 段（2026-12-16 CWO）：用 Meta 官方 MockDevice MCP 伺服器自動驗模擬眼鏡。

官方 MCP 是給 AI 助手互動用的（stdio JSON-RPC）；Codemagic 是批次跑，所以這支腳本自己當
MCP 用戶端，照 AI 會做的順序呼叫官方工具，每一步都「讀回來判對錯」，不靠人看截圖：

  1. mock_connect          接上 app 內的官方測試伺服器
  2. mock_display_content  鏡片上真的出現「確認」鈕
  3. mock_display_click    點按鈕 → 鏡片改成「按鈕已按」
  4. mock_speech_*         設 zh_TW、塞一句中文辨識結果 → 鏡片顯示那句中文
  5. mock_input_* / 電量 / 過熱   硬體狀態注入不出錯

用法：python3 mcp_drive.py <mcp_server.py> <bundle_id> <udid> <out_dir>
結果寫 <out_dir>/E_mcp_result.json；任何一步 FAIL，exit 1。
"""
import json
import subprocess
import sys
import time

SERVER, BUNDLE, UDID, OUT = sys.argv[1:5]
SPOKEN = "台北今天天氣怎麼樣"

proc = subprocess.Popen(
    ["python3", SERVER, "--platform", "ios"],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8",
)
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
    msg = rpc("tools/call", {"name": name, "arguments": args})
    if "error" in msg:
        return {"_error": msg["error"]}
    res = msg.get("result", {})
    text = "".join(c.get("text", "") for c in res.get("content", []) if c.get("type") == "text")
    try:
        data = json.loads(text)
    except ValueError:
        data = {"_text": text}
    if res.get("isError"):
        data["_error"] = True
    return data


def walk(node, out):
    """把鏡片內容樹攤平：收所有字串、所有像點擊 id 的欄位"""
    if isinstance(node, dict):
        for k, v in node.items():
            if isinstance(v, str):
                out["strings"].append(v)
                if "click" in k.lower() or k.lower() in ("identifier", "id", "onclick"):
                    out["ids"].append((k, v, node))
            walk(v, out)
    elif isinstance(node, list):
        for v in node:
            walk(v, out)
    return out


def lens(after=None):
    args = {} if after is None else {"after_revision": after}
    return tool("mock_display_content", **args)


def wait_lens(pred, timeout=25):
    """輪詢鏡片內容直到 pred(全部字串) 成立"""
    end = time.time() + timeout
    last = None
    while time.time() < end:
        last = lens()
        flat = walk(last.get("tree"), {"strings": [], "ids": []})
        if pred(" ".join(flat["strings"])):
            return last, flat
        time.sleep(0.3)
    return last, walk((last or {}).get("tree"), {"strings": [], "ids": []})


results = []


def check(name, ok, detail):
    results.append({"step": name, "ok": bool(ok), "detail": detail})
    print(("✅" if ok else "❌"), name, "—", json.dumps(detail, ensure_ascii=False)[:600], flush=True)


init = rpc("initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
                          "clientInfo": {"name": "cwo-ci", "version": "1"}})
rpc_tools = rpc("tools/list").get("result", {}).get("tools", [])
check("官方 MCP 啟動", bool(rpc_tools), {"tools": len(rpc_tools)})

c = tool("mock_connect", bundle_id=BUNDLE, udid=UDID, timeout_s=40)
check("mock_connect 接上 app 測試伺服器", c.get("status") == "ok", c)

st = tool("mock_device_state")
check("已配對模擬眼鏡", bool(st.get("pairedDevices")), st)

# ② 鏡片上有「確認」鈕
snap, flat = wait_lens(lambda s: "確認" in s and "CWO 眼鏡測試" in s, 30)
check("鏡片顯示按鈕畫面", "確認" in " ".join(flat["strings"]), {"strings": flat["strings"][:20]})
with open(f"{OUT}/E_lens_button.json", "w", encoding="utf-8") as f:
    json.dump(snap, f, ensure_ascii=False, indent=1)

# ③ 點按鈕：從樹裡找「確認」那顆的 click id（官方說 id 每次重畫都會變，要現拿）
click_id = None
for k, v, node in flat["ids"]:
    if "確認" in json.dumps(node, ensure_ascii=False):
        click_id = v
        break
if not click_id and flat["ids"]:
    click_id = flat["ids"][-1][1]
rev0 = (snap or {}).get("revision")
clk = tool("mock_display_click", identifier=click_id or "")
_, flat2 = wait_lens(lambda s: "按鈕已按" in s, 15)  # app 停 2 秒；輪詢改 0.3 秒
check("點鏡片按鈕 → 鏡片變「按鈕已按」", "按鈕已按" in " ".join(flat2["strings"]),
      {"click_id": click_id, "click": clk, "rev_before": rev0, "strings": flat2["strings"][:10]})

# ④ 官方語音：等 app 的 Speech 開始聽 → 設中文 → 塞一句中文辨識結果 → 鏡片要顯示
listening = {}
for _ in range(30):
    listening = tool("mock_speech_is_listening")
    if listening.get("isListening") or listening.get("listening"):
        break
    time.sleep(1)
check("app 官方 Speech 在聽", listening.get("isListening") or listening.get("listening"), listening)
loc = tool("mock_speech_set_locale", locale="zh_TW")
check("設語言 zh_TW", not loc.get("_error"), loc)
tool("mock_speech_transcribe", text="台北", is_final=False, confidence=0.5)
tr = tool("mock_speech_transcribe", text=SPOKEN, is_final=True, confidence=0.9)
_, flat3 = wait_lens(lambda s: SPOKEN in s, 15)
check("中文辨識結果上鏡片", SPOKEN in " ".join(flat3["strings"]), {"transcribe": tr, "strings": flat3["strings"][:10]})

# ⑤ 硬體狀態注入（app 不該因此崩）
for name, args in [("mock_set_battery_level", {"level": 12}),
                   ("mock_set_thermal_level", {"level": "severe"}),
                   ("mock_captouch_tap", {})]:
    r = tool(name, **args)
    check(f"{name} 注入", not r.get("_error"), r)
alive = tool("mock_status")
check("注入後 app 測試伺服器仍活著", alive.get("connected"), alive)

proc.stdin.close()
try:
    proc.wait(timeout=5)
except subprocess.TimeoutExpired:
    proc.terminate()
ok = all(r["ok"] for r in results)
with open(f"{OUT}/E_mcp_result.json", "w", encoding="utf-8") as f:
    json.dump({"ok": ok, "results": results}, f, ensure_ascii=False, indent=1)
print(f"===== E 段：{sum(r['ok'] for r in results)}/{len(results)} 通過 =====")
sys.exit(0 if ok else 1)
