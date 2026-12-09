// 管理後台發 LINE 訊息：驗 LINE token → 查管理者白名單（service role）→ 才呼叫 LINE Messaging API。
// 官方帳號 channel access token 只放在環境變數 LINE_CHANNEL_TOKEN（supabase secrets set），不進 repo／DB。
// action: quota（查本月則數）｜reach（官方帳號好友數＋App 使用者誰已加好友，唯讀）｜send（broadcast 全部好友／multicast 指定使用者；dryRun 只預演）
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (obj: unknown, status = 200) =>
  new Response(JSON.stringify(obj), { status, headers: { ...cors, "Content-Type": "application/json" } });

const LINE = "https://api.line.me/v2/bot";
const MAX_TEXT = 1000;          // 單則文字上限（LINE 本身 5000，這裡收緊避免誤貼）
const MAX_MULTICAST = 100;      // 指定對象一次最多
const DAILY_SEND_CAP = 5;       // 24 小時內最多成功發送次數（防手滑連發）

async function sha16(s: string) {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return Array.from(new Uint8Array(d)).map((b) => b.toString(16).padStart(2, "0")).join("").slice(0, 16);
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const { accessToken, action, mode, refs, text, confirm, dryRun } = await req.json();
    if (!accessToken) return json({ error: "no token" }, 401);

    // 1) 驗 LINE access token → 已驗證 userId
    const r = await fetch("https://api.line.me/oauth2/v2.1/userinfo", {
      headers: { Authorization: `Bearer ${accessToken}` },
    });
    if (!r.ok) return json({ error: "invalid token" }, 401);
    const uid = (await r.json())?.sub;
    if (!uid) return json({ error: "invalid token" }, 401);

    // 2) 必須在管理者白名單
    const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
    const { data: adm } = await admin.from("admin_uids").select("uid").eq("uid", uid).maybeSingle();
    if (!adm) return json({ error: "forbidden" }, 403);

    // 3) 官方帳號 token（環境變數）
    const botToken = Deno.env.get("LINE_CHANNEL_TOKEN");
    if (!botToken) return json({ error: "尚未設定 LINE_CHANNEL_TOKEN" }, 503);
    const H = { Authorization: `Bearer ${botToken}` };

    if (action === "quota") {
      const [q, c] = await Promise.all([
        fetch(`${LINE}/message/quota`, { headers: H }).then((x) => x.json()),
        fetch(`${LINE}/message/quota/consumption`, { headers: H }).then((x) => x.json()),
      ]);
      return json({ quota: q, used: c });
    }

    if (action === "reach") {
      // 官方帳號好友總數（Insight；LINE 以日本時間算日，取昨天，資料可能尚未產生 → null）
      let followers: number | null = null;
      let insightStatus = "";
      try {
        const jst = new Date(Date.now() + 9 * 3600 * 1000 - 24 * 3600 * 1000);
        const ymd = jst.toISOString().slice(0, 10).replace(/-/g, "");
        const ij = await fetch(`${LINE}/insight/followers?date=${ymd}`, { headers: H }).then((x) => x.json());
        insightStatus = ij?.status ?? "";
        if (ij?.status === "ready" && typeof ij.followers === "number") followers = ij.followers;
      } catch { /* 查不到就留 null */ }

      // App 使用者誰已加好友：profile 回 200＝好友且未封鎖、404＝不是。只回匿名 ref 的布林，不回 uid
      const { data: users } = await admin.from("app_users").select("uid").limit(300);
      const list = users ?? [];
      const byRef: Record<string, boolean> = {};
      let unknown = 0, i = 0;
      await Promise.all(Array.from({ length: 8 }, async () => {
        while (i < list.length) {
          const u = list[i++];
          try {
            const pr = await fetch(`${LINE}/profile/${u.uid}`, { headers: H });
            await pr.arrayBuffer();
            if (pr.status === 200) byRef[await sha16(u.uid)] = true;
            else if (pr.status === 404) byRef[await sha16(u.uid)] = false;
            else unknown++;
          } catch { unknown++; }
        }
      }));
      return json({
        followers, insightStatus, appUsers: list.length,
        friends: Object.values(byRef).filter(Boolean).length, unknown, byRef,
      });
    }

    if (action === "send") {
      const body = typeof text === "string" ? text.trim() : "";
      if (!body || body.length > MAX_TEXT) return json({ error: `訊息需為 1～${MAX_TEXT} 字` }, 400);
      if (mode !== "broadcast" && mode !== "multicast") return json({ error: "bad mode" }, 400);

      const since = new Date(Date.now() - 24 * 3600 * 1000).toISOString();
      const { count } = await admin.from("broadcast_log").select("id", { count: "exact", head: true })
        .eq("status", "sent").gte("at", since);
      if ((count ?? 0) >= DAILY_SEND_CAP) return json({ error: `24 小時內最多發送 ${DAILY_SEND_CAP} 次` }, 429);

      let to: string[] = [];
      if (mode === "multicast") {
        if (!Array.isArray(refs) || !refs.length || refs.length > MAX_MULTICAST) {
          return json({ error: `指定對象需 1～${MAX_MULTICAST} 位` }, 400);
        }
        const want = new Set(refs.map(String));
        const { data: users } = await admin.from("app_users").select("uid").limit(5000);
        for (const u of users ?? []) { if (want.has(await sha16(u.uid))) to.push(u.uid); }
        if (!to.length) return json({ error: "找不到指定對象" }, 400);
      }

      if (dryRun) return json({ ok: true, dryRun: true, mode, recipients: mode === "broadcast" ? "all" : to.length });
      if (confirm !== true) return json({ error: "需要 confirm" }, 400);

      const payload = mode === "broadcast"
        ? { messages: [{ type: "text", text: body }] }
        : { to, messages: [{ type: "text", text: body }] };
      const res = await fetch(`${LINE}/message/${mode}`, {
        method: "POST",
        headers: { ...H, "Content-Type": "application/json", "X-Line-Retry-Key": crypto.randomUUID() },
        body: JSON.stringify(payload),
      });
      const detail = (await res.text()).slice(0, 300);
      await admin.from("broadcast_log").insert({
        admin_uid: uid, mode, recipients: mode === "broadcast" ? null : to.length,
        preview: body.slice(0, 200), status: res.ok ? "sent" : "failed", detail,
      });
      if (!res.ok) return json({ error: `LINE 回應 ${res.status}`, detail }, 502);
      return json({ ok: true });
    }

    return json({ error: "unknown action" }, 400);
  } catch (e) {
    return json({ error: String(e) }, 500);
  }
});
