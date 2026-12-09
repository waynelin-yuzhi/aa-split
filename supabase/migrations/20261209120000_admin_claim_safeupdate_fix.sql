-- 修正：認領成功時 `delete from admin_bootstrap;` 沒帶 WHERE，經 API 層（pg-safeupdate）呼叫會被擋，
-- 前端顯示 "Delete requires a where clause"，造成啟用碼正確也無法認領。
-- 直接用 SQL 編輯器測不出來（沒有 safeupdate 保護），所以先前驗證漏掉。
create or replace function _admin_claim(p_uid text, p_code text)
returns boolean language plpgsql security definer set search_path=public, extensions as $$
declare v_hash text;
begin
  perform pg_advisory_xact_lock(7770001);
  if exists(select 1 from admin_uids) then raise exception 'already set up'; end if;
  v_hash := encode(extensions.digest(upper(regexp_replace(coalesce(p_code,''), '[\s-]', '', 'g')), 'sha256'), 'hex');
  if not exists(select 1 from admin_bootstrap where code_hash = v_hash and expires_at > now()) then
    raise exception 'invalid code';
  end if;
  insert into admin_uids(uid) values (p_uid);
  -- 帶 where：API 層（pg-safeupdate）禁止無條件 DELETE
  delete from admin_bootstrap where true;
  return true;
end; $$;
revoke execute on function _admin_claim(text,text) from public, anon, authenticated;
