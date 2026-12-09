-- ============================================================
-- AA 分帳 — 管理後台後端（2026-12-09）
-- 目的：Wayne 在 App 內隱藏管理頁看數據、發 LINE 訊息。
-- 安全：
--   * admin_uids 白名單（LINE userId）；所有 g_admin_* 先 line_uid 驗身分再 _is_admin 驗白名單。
--   * 首位管理者用「一次性啟用碼」認領（admin_bootstrap 只存 sha256、限時、用完即刪、
--     已有管理者就不能再認領、認領有流量限制）。
--   * 回傳只有彙總數字與匿名 ref（uid 的 sha256 前 16 碼），不回傳他人 uid／名字／頭像。
--   * 邏輯放在無驗證的內部函式（_admin_*、已 revoke），外層只做驗證，方便直接測內部邏輯。
-- 發訊息走 Edge Function admin-message（token 只在 Edge Function 環境變數，不進 DB／repo）。
-- ============================================================

create table if not exists admin_uids (
  uid text primary key,
  created_at timestamptz not null default now()
);
create table if not exists admin_bootstrap (
  code_hash text primary key,
  expires_at timestamptz not null
);
create table if not exists broadcast_log (
  id uuid primary key default gen_random_uuid(),
  at timestamptz not null default now(),
  admin_uid text,
  mode text,
  recipients int,
  preview text,
  status text,
  detail text
);
alter table admin_uids enable row level security;
alter table admin_bootstrap enable row level security;
alter table broadcast_log enable row level security;
revoke all on table admin_uids, admin_bootstrap, broadcast_log from anon, authenticated;

create or replace function _is_admin(p_uid text)
returns boolean language sql stable security definer set search_path=public as $$
  select p_uid is not null and exists(select 1 from admin_uids where uid = p_uid);
$$;

create or replace function _admin_ref(p_uid text)
returns text language sql immutable set search_path=public, extensions as $$
  select substr(encode(extensions.digest(p_uid, 'sha256'), 'hex'), 1, 16);
$$;

-- ---------- 內部（無驗證）----------
create or replace function _admin_claim(p_uid text, p_code text)
returns boolean language plpgsql security definer set search_path=public, extensions as $$
declare v_hash text;
begin
  perform pg_advisory_xact_lock(7770001);
  if exists(select 1 from admin_uids) then raise exception 'already set up'; end if;
  v_hash := encode(extensions.digest(coalesce(p_code,''), 'sha256'), 'hex');
  if not exists(select 1 from admin_bootstrap where code_hash = v_hash and expires_at > now()) then
    raise exception 'invalid code';
  end if;
  insert into admin_uids(uid) values (p_uid);
  delete from admin_bootstrap;
  return true;
end; $$;

create or replace function _admin_overview()
returns jsonb language sql security definer set search_path=public, extensions as $$
  select jsonb_build_object(
    'users', jsonb_build_object(
      'total',      (select count(*) from app_users),
      'today',      (select count(*) from daily_active where day = current_date),
      'd7',         (select count(distinct uid) from daily_active where day >= current_date - 6),
      'd30',        (select count(distinct uid) from daily_active where day >= current_date - 29),
      'new7',       (select count(*) from app_users where joined_at >= now() - interval '7 days'),
      'new30',      (select count(*) from app_users where joined_at >= now() - interval '30 days'),
      'returning7', (select count(distinct d.uid) from daily_active d join app_users a on a.uid = d.uid
                      where d.day >= current_date - 6 and a.joined_at < now() - interval '7 days')
    ),
    'dau', (select coalesce(jsonb_agg(jsonb_build_object('d', to_char(x.d,'YYYY-MM-DD'), 'n', coalesce(c.n,0)) order by x.d), '[]'::jsonb)
            from (select (current_date - 29 + g.i)::date as d from generate_series(0,29) g(i)) x
            left join (select day, count(*) n from daily_active group by day) c on c.day = x.d),
    'newu', (select coalesce(jsonb_agg(jsonb_build_object('d', to_char(x.d,'YYYY-MM-DD'), 'n', coalesce(c.n,0)) order by x.d), '[]'::jsonb)
            from (select (current_date - 29 + g.i)::date as d from generate_series(0,29) g(i)) x
            left join (select (joined_at at time zone 'Asia/Taipei')::date d, count(*) n from app_users group by 1) c on c.d = x.d),
    'gatherings', (select jsonb_build_object(
        'total',       count(*),
        'created30',   count(*) filter (where created_at >= now() - interval '30 days'),
        'empty',       count(*) filter (where jsonb_array_length(items) = 0),
        'soloEmpty',   count(*) filter (where jsonb_array_length(participants) <= 1 and jsonb_array_length(items) = 0),
        'withFriends', count(*) filter (where jsonb_array_length(participants) > 1),
        'withItems',   count(*) filter (where jsonb_array_length(items) > 0),
        'both',        count(*) filter (where jsonb_array_length(participants) > 1 and jsonb_array_length(items) > 0),
        'settled',     count(*) filter (where status = 'settled'),
        'items',       coalesce(sum(jsonb_array_length(items)), 0)
      ) from gatherings),
    'storage', jsonb_build_object(
      'buckets', (select coalesce(jsonb_agg(jsonb_build_object('id', t.bucket_id, 'n', t.n, 'bytes', t.b) order by t.b desc), '[]'::jsonb)
                  from (select bucket_id, count(*) n, coalesce(sum((metadata->>'size')::bigint),0) b from storage.objects group by 1) t),
      'db', pg_database_size(current_database())),
    'reports', jsonb_build_object('total', (select count(*) from reports))
  );
$$;

create or replace function _admin_users()
returns jsonb language sql security definer set search_path=public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'ref',    _admin_ref(a.uid),
      'no',     r.no,
      'joined', to_char(a.joined_at at time zone 'Asia/Taipei', 'MM-DD'),
      'last',   (select to_char(max(d.day), 'MM-DD') from daily_active d where d.uid = a.uid),
      'days',   (select count(distinct d.day) from daily_active d where d.uid = a.uid),
      'owned',  (select count(*) from gatherings g where g.owner_id = a.uid)
    ) order by r.no), '[]'::jsonb)
  from app_users a
  join (select uid, row_number() over (order by joined_at, uid) as no from app_users) r on r.uid = a.uid;
$$;

create or replace function _admin_reports()
returns jsonb language sql security definer set search_path=public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'at',     to_char(x.created_at at time zone 'Asia/Taipei', 'MM-DD HH24:MI'),
      'reason', x.reason,
      'title',  x.title,
      'gid',    left(x.gathering_id::text, 8)
    ) order by x.created_at desc), '[]'::jsonb)
  from (select r.created_at, r.reason, r.gathering_id, g.title
        from reports r left join gatherings g on g.id = r.gathering_id
        order by r.created_at desc limit 30) x;
$$;

create or replace function _admin_log()
returns jsonb language sql security definer set search_path=public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'at',         to_char(x.at at time zone 'Asia/Taipei', 'MM-DD HH24:MI'),
      'mode',       x.mode,
      'recipients', x.recipients,
      'preview',    x.preview,
      'status',     x.status
    ) order by x.at desc), '[]'::jsonb)
  from (select * from broadcast_log order by at desc limit 20) x;
$$;

revoke execute on function _is_admin(text), _admin_ref(text), _admin_claim(text,text), _admin_overview(),
  _admin_users(), _admin_reports(), _admin_log() from public, anon, authenticated;

-- ---------- 對外（驗身分＋白名單）----------
create or replace function g_admin_status(p_access_token text)
returns jsonb language plpgsql security definer set search_path=public, extensions as $$
declare v_uid text;
begin
  v_uid := line_uid(p_access_token);
  if v_uid is null then raise exception 'unauthorized'; end if;
  return jsonb_build_object(
    'admin', _is_admin(v_uid),
    'claimable', (not exists(select 1 from admin_uids)) and exists(select 1 from admin_bootstrap where expires_at > now()));
end; $$;

create or replace function g_admin_claim(p_access_token text, p_code text)
returns boolean language plpgsql security definer set search_path=public, extensions as $$
declare v_uid text;
begin
  v_uid := line_uid(p_access_token);
  if v_uid is null then raise exception 'unauthorized'; end if;
  if not _rate_ok(v_uid, 'admin_claim', 5, 3600) then raise exception 'rate limited'; end if;
  return _admin_claim(v_uid, p_code);
end; $$;

create or replace function g_admin_overview(p_access_token text)
returns jsonb language plpgsql security definer set search_path=public, extensions as $$
begin
  if not _is_admin(line_uid(p_access_token)) then raise exception 'forbidden'; end if;
  return _admin_overview();
end; $$;

create or replace function g_admin_users(p_access_token text)
returns jsonb language plpgsql security definer set search_path=public, extensions as $$
begin
  if not _is_admin(line_uid(p_access_token)) then raise exception 'forbidden'; end if;
  return _admin_users();
end; $$;

create or replace function g_admin_reports(p_access_token text)
returns jsonb language plpgsql security definer set search_path=public, extensions as $$
begin
  if not _is_admin(line_uid(p_access_token)) then raise exception 'forbidden'; end if;
  return _admin_reports();
end; $$;

create or replace function g_admin_log(p_access_token text)
returns jsonb language plpgsql security definer set search_path=public, extensions as $$
begin
  if not _is_admin(line_uid(p_access_token)) then raise exception 'forbidden'; end if;
  return _admin_log();
end; $$;

grant execute on function g_admin_status(text), g_admin_claim(text,text), g_admin_overview(text),
  g_admin_users(text), g_admin_reports(text), g_admin_log(text) to anon, authenticated;
