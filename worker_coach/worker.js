// 對話軍師後端（2026-12-16 CWO）：眼鏡聽到的對話逐字稿 → Workers AI → 一句「對方在幹嘛」＋一句「你可以回」。
// 金鑰走 secret COACH_KEY（= app 的 RelayAuthKey），不進公開 repo。
const MODELS = ["@cf/meta/llama-4-scout-17b-16e-instruct", "@cf/mistralai/mistral-small-3.1-24b-instruct"];
const GOALS = {
  negotiate: "談判／殺價。招式：對方施壓（限時、別人要買）先別接、反問依據；別先讓步，要讓步就換條件；用沉默和具體數字錨定。",
  sales: "業務銷售。招式：嫌貴先問預算和比較對象；把價格換成每天成本或省下的錢；問出真正卡點再回應。",
  interview: "面試。招式：答案要具體、有一個數字或例子；缺點題講真的缺點＋已經在改的做法；離職題只講往前看，不批評前公司。",
  date: "約會／認識新朋友。招式：接住對方的情緒和細節，丟一個開放式問題讓對方多講，偶爾分享自己的一個小事。",
  general: "一般對話。招式：讓使用者回得得體、聰明、不失禮。",
};

function systemPrompt(goal) {
  return `你是「對話軍師」，在使用者的眼鏡上即時小聲提示，使用者會照著說出口。
情境與招式：${GOALS[goal] || GOALS.general}
輸入：最近的對話逐字稿（語音辨識，可能有錯字；[我]=使用者，[對方]=對方，[?]=分不出來，請從語意自己判斷）。
規則：
1. read：一句話點破對方的意圖或話術，14 字內，要犀利，不要只是複述。
2. say：使用者可以直接說出口的下一句，24 字內，口語、自然、有策略，要比一般人直覺的回答更高明。
3. 不要替使用者捏造事實（他的經歷、數字、行程你不知道）；需要事實時用反問或留給他填，例如「我上一份做了X年」不行，改成反問或講原則。
4. 如果最後一句是使用者自己說的、還不需要提示，say 給空字串。
5. 一律繁體中文、台灣口語，不要簡體、不要亂碼。
只輸出一行 JSON：{"read":"…","say":"…"}`;
}

// 眼鏡螢幕小：太長就在 limit 內最後一個標點切，沒標點才硬切
function clip(t, limit) {
  t = t.trim();
  if (t.length <= limit) return t;
  const head = t.slice(0, limit);
  const i = Math.max(...["，", "。", "？", "！", ",", "?", "!"].map(p => head.lastIndexOf(p)));
  return i >= limit / 2 ? head.slice(0, i + 1) : head;
}

function parse(text) {
  if (!text) return null;
  const m = text.match(/\{[\s\S]*\}/);
  if (!m) return null;
  try {
    const j = JSON.parse(m[0]);
    return { read: clip(String(j.read || ""), 18), say: clip(String(j.say || ""), 28) };
  } catch { return null; }
}

function content(r) {
  if (!r) return "";
  if (typeof r.response === "string") return r.response;
  return r.choices?.[0]?.message?.content || "";
}

export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    if (url.pathname === "/health") return Response.json({ ok: true });
    if (url.pathname !== "/coach" || req.method !== "POST") return new Response("not found", { status: 404 });
    if (!env.COACH_KEY || url.searchParams.get("k") !== env.COACH_KEY) return new Response("unauthorized", { status: 401 });
    let body;
    try { body = await req.json(); } catch { return new Response("bad json", { status: 400 }); }
    const lines = (body.history || []).slice(-12)
      .map(h => `[${h.who === "me" ? "我" : h.who === "them" ? "對方" : "?"}] ${String(h.text || "").slice(0, 200)}`)
      .join("\n");
    if (!lines) return Response.json({ read: "", say: "" });
    const msgs = [{ role: "system", content: systemPrompt(body.goal) }, { role: "user", content: lines }];
    const t = Date.now();
    const order = body.model ? [body.model] : MODELS;
    for (const model of order) {
      try {
        const r = await env.AI.run(model, { messages: msgs, max_tokens: body.model?.includes("glm") || body.model?.includes("oss") ? 800 : 120, temperature: 0.4 });
        const out = parse(content(r));
        if (out) return Response.json({ ...out, model, ms: Date.now() - t });
      } catch (e) { if (body.model) return Response.json({ read: "", say: "", err: String(e), ms: Date.now() - t }); }
    }
    return Response.json({ read: "", say: "", err: "no model answered", ms: Date.now() - t });
  },
};
