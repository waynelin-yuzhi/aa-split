-- ============================================================
-- AA 分帳 — 輕量活躍統計（2026-07-06）
-- daily_active(uid, day)：每人每天最多一筆，_touch_user（boot 的 g_my_badges 內）順手記。
-- 隱私最小化：只記「這天有開」，不記任何行為；RLS 全鎖、僅供 Wayne 後台 SQL 查
--   （DAU：select day, count(*) from daily_active group by day order by day desc;）。
-- g_delete_account 同步清掉本人列（右刪除權完整性）。
-- ============================================================

create table if not exists daily_active (
  uid text not null,
  day date not null default current_date,
  primary key (uid, day)
);
alter table daily_active enable row level security;
revoke all on table daily_active from anon, authenticated;

create or replace function _touch_user(p_uid text)
returns void language sql security definer set search_path=public, extensions as $$
  insert into app_users(uid) values(p_uid) on conflict (uid) do nothing;
  insert into daily_active(uid, day) values(p_uid, current_date) on conflict (uid, day) do nothing;
$$;

create or replace function g_delete_account(p_access_token text)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare v_uid text;
begin
  v_uid := line_uid(p_access_token);
  if v_uid is null then raise exception 'unauthorized'; end if;

  update gatherings g set
    owner_id = case when g.owner_id = v_uid then null else g.owner_id end,
    participants = coalesce((
      select jsonb_agg(
        case when e->>'uid' = v_uid
          then (e - 'uid' - 'pic' - 'payInfo') || jsonb_build_object('name','已刪除的成員')
          else e end)
      from jsonb_array_elements(g.participants) e), '[]'::jsonb)
  where g.owner_id = v_uid
     or g.participants @> jsonb_build_array(jsonb_build_object('uid', v_uid));

  delete from referrals where invitee_uid = v_uid or inviter_uid = v_uid;
  delete from user_prefs where uid = v_uid;
  delete from daily_active where uid = v_uid;
  delete from app_users where uid = v_uid;

  begin
    delete from storage.objects where bucket_id = 'covers' and name like 'avatars/' || v_uid || '/%';
  exception when others then null;
  end;
end; $$;
