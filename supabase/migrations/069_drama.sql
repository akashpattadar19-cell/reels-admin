-- 069: ড্রামা (মাইক্রো-ড্রামা সিরিজ) — প্রথম কয়েকটি পর্ব ফ্রি, বাকিগুলো কয়েনে
create table if not exists drama_series (
  id bigserial primary key,
  title text not null, title_en text, description text, description_en text,
  cover_url text, genre text default 'drama',
  free_episodes int not null default 5 check (free_episodes >= 0),
  episode_coins int not null default 10 check (episode_coins >= 0),
  is_active boolean not null default false, sort int not null default 0,
  views bigint not null default 0, created_at timestamptz not null default now()
);
create table if not exists drama_episodes (
  id bigserial primary key,
  series_id bigint not null references drama_series(id) on delete cascade,
  ep_no int not null check (ep_no >= 1),
  title text, video_url text not null, video_path text, thumb_url text, duration_sec int,
  r2_tries int not null default 0, created_at timestamptz not null default now(),
  unique (series_id, ep_no)
);
create table if not exists drama_unlocks (
  user_id uuid not null references auth.users(id) on delete cascade,
  episode_id bigint not null references drama_episodes(id) on delete cascade,
  coins int not null default 0, created_at timestamptz not null default now(),
  primary key (user_id, episode_id)
);
alter table drama_series enable row level security;
alter table drama_episodes enable row level security;
alter table drama_unlocks enable row level security;
-- সরাসরি SELECT কারো নেই (লক পর্বের লিংক গোপন রাখতে) — সব RPC দিয়ে

create or replace function public._drama_free_for(u uuid)
returns boolean language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from profiles where id = u and (role = 'admin' or is_official));
$$;

-- সিরিজের তালিকা
create or replace function public.drama_list()
returns json language sql stable security definer set search_path to 'public' as $$
  select coalesce(json_agg(x order by x.sort, x.id desc), '[]'::json) from (
    select s.id, s.title, s.title_en, s.cover_url, s.genre, s.free_episodes, s.episode_coins, s.views, s.sort,
           (select count(*) from drama_episodes e where e.series_id = s.id) as episodes
    from drama_series s where s.is_active and exists (select 1 from drama_episodes e where e.series_id = s.id)) x;
$$;

-- একটি সিরিজ + পর্বগুলো (খোলা পর্বে লিংক, লক পর্বে লিংক নেই)
create or replace function public.drama_series_get(p_id bigint)
returns json language plpgsql stable security definer set search_path to 'public' as $$
declare u uuid := auth.uid(); s record; free boolean;
begin
  select * into s from drama_series where id = p_id and (is_active or public._drama_free_for(u));
  if not found then raise exception 'NOT_FOUND'; end if;
  free := public._drama_free_for(u);
  return json_build_object('id', s.id, 'title', s.title, 'title_en', s.title_en, 'description', s.description, 'description_en', s.description_en,
    'cover_url', s.cover_url, 'free_episodes', s.free_episodes, 'episode_coins', s.episode_coins, 'views', s.views,
    'episodes', coalesce((select json_agg(json_build_object('id', e.id, 'ep_no', e.ep_no, 'title', e.title, 'thumb_url', e.thumb_url,
        'duration_sec', e.duration_sec,
        'locked', not (free or e.ep_no <= s.free_episodes or s.episode_coins = 0 or exists (select 1 from drama_unlocks d where d.user_id = u and d.episode_id = e.id)),
        'video_url', case when free or e.ep_no <= s.free_episodes or s.episode_coins = 0 or exists (select 1 from drama_unlocks d where d.user_id = u and d.episode_id = e.id)
                          then e.video_url end) order by e.ep_no) from drama_episodes e where e.series_id = s.id), '[]'::json));
end $$;

-- পর্ব খোলা (কয়েন কাটে, একবারই)
create or replace function public.drama_unlock(p_episode bigint)
returns json language plpgsql security definer set search_path to 'public' as $$
declare u uuid := public._active_user(); e record; s record; bal bigint;
begin
  select * into e from drama_episodes where id = p_episode;
  if not found then raise exception 'NOT_FOUND'; end if;
  select * into s from drama_series where id = e.series_id and is_active;
  if not found then raise exception 'NOT_FOUND'; end if;
  if public._drama_free_for(u) or e.ep_no <= s.free_episodes or s.episode_coins = 0
     or exists (select 1 from drama_unlocks where user_id = u and episode_id = e.id) then
    return json_build_object('ok', true, 'video_url', e.video_url, 'charged', 0);
  end if;
  perform 1 from wallets where user_id = u for update;
  if (select coin_balance from wallets where user_id = u) < s.episode_coins then raise exception 'INSUFFICIENT_COINS'; end if;
  bal := public._wallet_move(u, 'coin', -s.episode_coins, 'drama_unlock', 'drama_episode', e.id, s.title || ' — পর্ব ' || e.ep_no, 'drama:' || u || ':' || e.id);
  insert into drama_unlocks (user_id, episode_id, coins) values (u, e.id, s.episode_coins) on conflict do nothing;
  return json_build_object('ok', true, 'video_url', e.video_url, 'charged', s.episode_coins, 'coin_balance', bal);
end $$;

create or replace function public.drama_view(p_series bigint)
returns void language sql security definer set search_path to 'public' as $$
  update drama_series set views = views + 1 where id = p_series;
$$;

-- এডমিন
create or replace function public.admin_drama_list()
returns json language plpgsql stable security definer set search_path to 'public' as $$
begin
  perform public._require_admin();
  return coalesce((select json_agg(x order by x.sort, x.id desc) from (
    select s.*, (select count(*) from drama_episodes e where e.series_id = s.id) as episodes,
           (select count(*) from drama_unlocks d join drama_episodes e on e.id = d.episode_id where e.series_id = s.id) as unlocks,
           (select coalesce(sum(d.coins), 0) from drama_unlocks d join drama_episodes e on e.id = d.episode_id where e.series_id = s.id) as coins_earned
    from drama_series s) x), '[]'::json);
end $$;

create or replace function public.admin_drama_episodes(p_series bigint)
returns json language plpgsql stable security definer set search_path to 'public' as $$
begin
  perform public._require_admin();
  return coalesce((select json_agg(json_build_object('id', e.id, 'ep_no', e.ep_no, 'title', e.title, 'video_url', e.video_url, 'thumb_url', e.thumb_url,
     'duration_sec', e.duration_sec, 'unlocks', (select count(*) from drama_unlocks d where d.episode_id = e.id)) order by e.ep_no)
     from drama_episodes e where e.series_id = p_series), '[]'::json);
end $$;

create or replace function public.admin_drama_save_series(p jsonb)
returns bigint language plpgsql security definer set search_path to 'public' as $$
declare i bigint := nullif(p->>'id', '')::bigint;
begin
  perform public._require_admin();
  if coalesce(trim(p->>'title'), '') = '' then raise exception 'TITLE_REQUIRED'; end if;
  if i is null then
    insert into drama_series (title, title_en, description, description_en, cover_url, genre, free_episodes, episode_coins, is_active, sort)
    values (trim(p->>'title'), nullif(trim(p->>'title_en'), ''), nullif(p->>'description', ''), nullif(p->>'description_en', ''), nullif(p->>'cover_url', ''),
            coalesce(nullif(p->>'genre', ''), 'drama'), coalesce((p->>'free_episodes')::int, 5), coalesce((p->>'episode_coins')::int, 10),
            coalesce((p->>'is_active')::boolean, false), coalesce((p->>'sort')::int, 0)) returning id into i;
  else
    update drama_series set title = trim(p->>'title'), title_en = nullif(trim(p->>'title_en'), ''), description = nullif(p->>'description', ''),
      description_en = nullif(p->>'description_en', ''), cover_url = nullif(p->>'cover_url', ''), genre = coalesce(nullif(p->>'genre', ''), genre),
      free_episodes = coalesce((p->>'free_episodes')::int, free_episodes), episode_coins = coalesce((p->>'episode_coins')::int, episode_coins),
      is_active = coalesce((p->>'is_active')::boolean, is_active), sort = coalesce((p->>'sort')::int, sort) where id = i;
  end if;
  perform public._audit('drama_series_save', 'drama', i::text, p->>'title');
  return i;
end $$;

create or replace function public.admin_drama_delete_series(p_id bigint)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  perform public._require_admin();
  if exists (select 1 from drama_unlocks d join drama_episodes e on e.id = d.episode_id where e.series_id = p_id) then
    update drama_series set is_active = false where id = p_id;   -- কেউ কয়েন দিয়ে খুলেছে → শুধু লুকানো
  else delete from drama_series where id = p_id; end if;
  perform public._audit('drama_series_delete', 'drama', p_id::text, '');
end $$;

create or replace function public.admin_drama_save_episode(p jsonb)
returns bigint language plpgsql security definer set search_path to 'public' as $$
declare i bigint;
begin
  perform public._require_admin();
  if coalesce(p->>'video_url', '') = '' then raise exception 'VIDEO_REQUIRED'; end if;
  insert into drama_episodes (series_id, ep_no, title, video_url, video_path, thumb_url, duration_sec)
  values ((p->>'series_id')::bigint, (p->>'ep_no')::int, nullif(p->>'title', ''), p->>'video_url', nullif(p->>'video_path', ''), nullif(p->>'thumb_url', ''), nullif(p->>'duration_sec', '')::int)
  on conflict (series_id, ep_no) do update set title = excluded.title, video_url = excluded.video_url, video_path = excluded.video_path,
    thumb_url = coalesce(excluded.thumb_url, drama_episodes.thumb_url), duration_sec = coalesce(excluded.duration_sec, drama_episodes.duration_sec), r2_tries = 0
  returning id into i;
  return i;
end $$;

create or replace function public.admin_drama_delete_episode(p_id bigint)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  perform public._require_admin();
  if exists (select 1 from drama_unlocks where episode_id = p_id) then raise exception 'HAS_UNLOCKS'; end if;
  delete from drama_episodes where id = p_id;
end $$;

-- R2-তে সরানোর তালিকায় ড্রামা পর্বও
create or replace function public._r2_pending_count()
returns integer language sql stable security definer set search_path to 'public' as $$
  select (select count(*) from videos where video_url like '%/storage/v1/object/public/videos/%' and r2_tries < 5
            and created_at < now() - interval '1 minute')::int
       + (select count(*) from stories where kind = 'video' and media_url like '%/storage/v1/object/public/videos/%' and r2_tries < 5
            and created_at < now() - interval '1 minute')::int
       + (select count(*) from drama_episodes where video_url like '%/storage/v1/object/public/videos/%' and r2_tries < 5
            and created_at < now() - interval '1 minute')::int;
$$;

do $$ declare f text; begin
  foreach f in array array['drama_list()', 'drama_series_get(bigint)', 'drama_unlock(bigint)', 'drama_view(bigint)', 'admin_drama_list()',
    'admin_drama_episodes(bigint)', 'admin_drama_save_series(jsonb)', 'admin_drama_delete_series(bigint)', 'admin_drama_save_episode(jsonb)',
    'admin_drama_delete_episode(bigint)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
  revoke all on function public._drama_free_for(uuid) from public, anon, authenticated;
end $$;
