# 06 · LINE 官方帳號（OA）

## 現況
- OA：**「欸！算一下」**，basicId `@108yglrx`，Messaging API 已啟用（與 LIFF 同 Provider「Check please」）。chatMode = bot。
- **圖文選單已上線**（2026-06-19）：richMenuId `richmenu-4887a5f060ebbb8afefd92651ff1ea75`，3 格指向 LIFF：
  - 開始分帳 → `?go=new`、我的帳本 → `?go=list`、揪朋友 → `?go=share`
- 前端 boot 已接 `?go=new/list/share`（從選單點進來直接落到對應動作，優先於首次引導；無 gid 時才作用）。
- 底圖產生器：`_richmenu/richmenu.html`（canvas 2500×843、用 App 同款薄荷 SVG 圖示、匯出精準尺寸 PNG）。改選單文字/圖示就改它、重新產圖、重新上傳。

## 設定/更新選單的完整指令與踩雷
走全域 skill **`line-oa-richmenu`**（含 token 換視窗會掉、多行貼卡 dquote、空 POST 要 `-d ''` 補 411 等實測雷）。aa-split 的值：LIFF_ID `2010401423-LXxOHE2H`、底圖 `_richmenu/richmenu.html` 產出。
- token 是機密，放 LINE Developers Console 自取、不進 repo/聊天；跑指令時留在本機終端機。

## 還沒做（下一步 OA 方向）
- **群組綁帳本 + 群組推播**：OA 加進 LINE 群組 → 綁一本帳 → 群裡推「有人記了一筆/已結清」。需 **webhook**（收 join/message/postback 事件）→ 可用 **Supabase Edge Function**（見 `03-backend.md`）當 webhook，token/secret 放 Edge Function 環境變數（`supabase secrets set`），**不進 repo**。
- 1:1 推播提醒（結清/催款/月報）：需對方加好友 + push API，易騷擾，緩做。

## 入口行為（v1.9.0）
- `?go=new`（選單「開始分帳」）與 App 內所有「新增帳本」入口都經 `newGathering()`：**先 `uiPrompt` 確認＋命名，取消就不建立**（避免誤觸多一本空白帳本）。boot 對 `go=new` 先 `await renderList()` 再詢問，取消時停在列表。
- 從選單點進來（有 `go`）會設 `aa_hide_pin`：已會用官方帳號當入口的人不再看「置頂」提示。
- 首頁「置頂提示卡」`pinTipHTML()`：在 LINE 內、起步三步卡不顯示時出現，可關（`aa_hide_pin`）；`refreshPinTip()` 用 `liff.getFriendship()`（需 Login channel 綁官方帳號，拿不到就維持原樣）已加好友則拿掉「加入」鈕。

## 通知發送（管理後台，2026-12-09）
- 大更新（版本號中間數字變動）才通知、小更新累積；每月約 1 次、3 行內、無 emoji、附 `?go=list` 連結。後台「發訊息」分頁可「帶入最新更新」自動從 CHANGELOG[0] 組文案。
- 發送走 Edge Function `admin-message`（見 03-backend）。只有已加官方帳號好友收得到；免費方案有每月則數上限，後台可查剩餘。

## 官方帳號閘門（v1.11.0，2026-12-09，Wayne 選「B 中」）
- 規則：**接受邀請／認領名字／建立帳本（含再開一局）前**，沒加官方帳號就先擋一張「先加入官方帳號」卡；既有帳本的瀏覽與編輯**不擋**。不整個 App 硬鎖（朋友點卡片進來會流失）。
- 理由（對使用者講的話）：官方帳號＝永久入口（底部圖文選單）。沒加好友的人只有「朋友傳來的卡片／連結」一個入口，卡片被推上去就找不到。
- 實作：`ensureOaFriend(reason)`＋`#oaGate`；`liff.getFriendship()`；加完回來每 2.5 秒輪詢自動放行；「先不要」＝取消該動作。**查不到（回 null）一律放行**——前提是 LIFF 所屬 Login channel 已綁官方帳號，沒綁會整個閘門失效（只 console.warn）。
- 設定前提（LINE Developers Console）：Login channel 的「Linked LINE Official Account」選官方帳號；LIFF app 的「加好友選項」可選 On (Aggressive)（第一次授權多一個加好友畫面，可略過）。
- 驗證限制：只能在 LINE 內用「未加好友」的帳號真機測（可用已封鎖官方帳號的帳號）；localhost 只能用假的 getFriendship 測邏輯。
