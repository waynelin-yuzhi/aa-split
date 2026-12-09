-- 管理後台啟用碼容錯：資料庫端忽略大小寫、空白、連字號（不論 LINE 內快取到哪一版前端）。
-- 起因：前端容錯上線時 LINE 仍是舊版快取，使用者輸入含連字號的啟用碼被當成「不正確」。
create or replace function _admin_claim(p_uid text, p_code text)
returns boolean language plpgsql security definer set search_path=public, extensions as $$
declare v_hash text;
begin
  perform pg_advisory_xact_lock(7770001);
  if exists(select 1 from admin_uids) then raise exception 'already set up'; end if;
  -- 容錯：忽略大小寫、空白、連字號（不論前端版本）
  v_hash := encode(extensions.digest(upper(regexp_replace(coalesce(p_code,''), '[\s-]', '', 'g')), 'sha256'), 'hex');
  if not exists(select 1 from admin_bootstrap where code_hash = v_hash and expires_at > now()) then
    raise exception 'invalid code';
  end if;
  insert into admin_uids(uid) values (p_uid);
  delete from admin_bootstrap;
  return true;
end; $$;
revoke execute on function _admin_claim(text,text) from public, anon, authenticated;
