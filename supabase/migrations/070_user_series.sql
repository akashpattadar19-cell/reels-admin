-- 070: ইউজারের নাটক / মুভি সিরিজ — প্রতিটা পর্ব সাধারণ ভিডিও (ফিড, লাইক, আয় সব আগের মতো), শুধু একটা সিরিজ পেজের সাথে যুক্ত
create table if not exists public.user_series (
  id bigint generated always as identity primary key,
  owner_id uuid not null references public.profiles(id) on delete cascade,
  kind text not null default 'drama' check (kind in ('drama','movie')),
  title text not null check (length(btrim(title)) between 1 and 60),
  description text check (description is null or length(description) <= 500),
  cover_url text,
  is_hidden boolean not null default false,
  views bigint not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index if not exists uq_user_series_title on public.user_series (owner_id, kind, lower(btrim(title)));
alter table public.user_series enable row level security;
drop policy if exists read on public.user_series;
create policy read on public.user_series for select to authenticated using (not is_hidden or owner_id = auth.uid() or public.is_admin());

alter table public.videos add column if not exists series_id bigint references public.user_series(id) on delete set null;
alter table public.videos add column if not exists ep_no int;
create index if not exists videos_series_idx on public.videos (series_id, ep_no) where series_id is not null;

insert into public.settings(key, value) values ('series_enabled', 'true'::jsonb), ('series_max_per_user', '20'::jsonb)
on conflict (key) do nothing;

-- নিজের সিরিজ (আপলোড পেজের তালিকা)
create or replace function public.my_series(p_kind text default null)
returns table(id bigint, kind text, title text, episodes int, next_ep int)
language sql stable security definer set search_path = public as $$
  select s.id, s.kind, s.title,
         (select count(*)::int from videos v where v.series_id = s.id and v.status <> 'deleted'),
         coalesce((select max(v.ep_no) from videos v where v.series_id = s.id and v.status <> 'deleted'), 0) + 1
  from user_series s
  where s.owner_id = auth.uid() and (p_kind is null or s.kind = p_kind)
  order by s.updated_at desc;
$$;

-- নতুন সিরিজ (একই নাম থাকলে সেটাই ফেরত)
create or replace function public.create_series(p_kind text, p_title text, p_desc text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare u uuid := public._active_user(); sid bigint; t text := btrim(coalesce(p_title, ''));
begin
  if p_kind not in ('drama','movie') then raise exception 'BAD_KIND'; end if;
  if length(t) < 1 or length(t) > 60 then raise exception 'BAD_TITLE'; end if;
  if coalesce((select value #>> '{}' from settings where key = 'series_enabled'), 'true') = 'false' then raise exception 'SERIES_OFF'; end if;
  select id into sid from user_series where owner_id = u and kind = p_kind and lower(btrim(title)) = lower(t);
  if sid is not null then return sid; end if;
  if (select count(*) from user_series where owner_id = u) >= coalesce((select (value #>> '{}')::int from settings where key = 'series_max_per_user'), 20) then
    raise exception 'SERIES_LIMIT';
  end if;
  insert into user_series(owner_id, kind, title, description) values (u, p_kind, t, nullif(btrim(coalesce(p_desc, '')), '')) returning id into sid;
  return sid;
end $$;

-- নিজের ভিডিওকে সিরিজের পর্ব বানানো (p_series null = সিরিজ থেকে বাদ)
create or replace function public.set_video_series(p_video bigint, p_series bigint, p_ep int default null)
returns int language plpgsql security definer set search_path = public as $$
declare u uuid := public._active_user(); s record; e int;
begin
  if not exists (select 1 from videos where id = p_video and user_id = u) then raise exception 'NOT_FOUND'; end if;
  if p_series is null then update videos set series_id = null, ep_no = null where id = p_video; return null; end if;
  select * into s from user_series where id = p_series and owner_id = u;
  if not found then raise exception 'NOT_FOUND'; end if;
  e := coalesce(p_ep, (select coalesce(max(ep_no), 0) + 1 from videos where series_id = p_series and status <> 'deleted' and id <> p_video));
  if e < 1 or e > 999 then raise exception 'BAD_EP'; end if;
  if exists (select 1 from videos where series_id = p_series and ep_no = e and id <> p_video and status <> 'deleted') then raise exception 'EP_TAKEN'; end if;
  update videos set series_id = p_series, ep_no = e, category = case when s.kind = 'movie' then 'movie' else 'natok' end where id = p_video;
  update user_series set updated_at = now() where id = p_series;
  return e;
end $$;

-- হোম → নাটক / মুভি কার্ড (অন্তত একটা প্রকাশিত পর্ব)
create or replace function public.series_list(p_kind text default 'drama', p_limit int default 30, p_offset int default 0)
returns table(id bigint, kind text, title text, cover_url text, episodes int, views bigint, last_at timestamptz,
              owner_id uuid, username text, full_name text, avatar_url text)
language sql stable security definer set search_path = public as $$
  select s.id, s.kind, s.title,
         coalesce(s.cover_url, (select v.thumb_url from videos v where v.series_id = s.id and v.status = 'published' order by v.ep_no limit 1)),
         x.n, s.views + x.vv, x.last_at, p.id, p.username, p.full_name, p.avatar_url
  from user_series s join profiles p on p.id = s.owner_id and p.status = 'active'
  cross join lateral (select count(*)::int n, coalesce(sum(v.views_count), 0)::bigint vv, max(v.created_at) last_at
                      from videos v where v.series_id = s.id and v.status = 'published') x
  where not s.is_hidden and s.kind = p_kind and x.n > 0
    and not exists (select 1 from user_blocks b where (b.blocker = auth.uid() and b.blocked = s.owner_id) or (b.blocker = s.owner_id and b.blocked = auth.uid()))
  order by x.last_at desc
  limit least(greatest(p_limit, 1), 60) offset greatest(p_offset, 0);
$$;

-- সিরিজ পেজ
create or replace function public.series_get(p_id bigint)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare s record; mine boolean;
begin
  select ss.*, p.username, p.full_name, p.avatar_url, p.is_verified into s
  from user_series ss join profiles p on p.id = ss.owner_id where ss.id = p_id;
  if not found then raise exception 'NOT_FOUND'; end if;
  mine := s.owner_id = auth.uid();
  if s.is_hidden and not mine and not public.is_admin() then raise exception 'NOT_FOUND'; end if;
  return jsonb_build_object('id', s.id, 'kind', s.kind, 'title', s.title, 'description', s.description, 'cover_url', s.cover_url,
    'owner_id', s.owner_id, 'username', s.username, 'full_name', s.full_name, 'avatar_url', s.avatar_url, 'is_verified', s.is_verified,
    'mine', mine, 'hidden', s.is_hidden,
    'views', s.views + coalesce((select sum(views_count) from videos where series_id = s.id and status = 'published'), 0),
    'episodes', coalesce((select jsonb_agg(jsonb_build_object('id', v.id, 'ep_no', v.ep_no, 'thumb_url', v.thumb_url, 'duration', v.duration_sec,
        'views', v.views_count, 'premium', v.is_premium, 'status', v.status) order by v.ep_no, v.id)
      from videos v where v.series_id = s.id and (v.status = 'published' or (mine and v.status = 'pending'))), '[]'::jsonb));
end $$;

-- সিরিজের পর্বগুলো ফিডের মতো (পর্ব নম্বর অনুযায়ী)
create or replace function public.series_feed(p_series bigint, p_from_ep int default 1, p_limit int default 10)
returns table(id bigint, user_id uuid, username text, full_name text, avatar_url text, is_verified boolean, caption text, video_url text, thumb_url text,
  views_count bigint, likes_count integer, comments_count integer, shares_count integer, gifts_coins_total bigint, allow_comments boolean, allow_gifts boolean,
  is_featured boolean, created_at timestamptz, liked_by_me boolean, following boolean, category text, country_code text, language text, level integer,
  account_type text, is_premium boolean, premium_coins integer, locked boolean, frame text, ep_no int)
language sql stable security definer set search_path = public as $$
  select v.id, v.user_id, p.username, p.full_name, p.avatar_url, p.is_verified, v.caption,
         case when lk.locked then null else v.video_url end,
         v.thumb_url, v.views_count, v.likes_count, v.comments_count, v.shares_count, v.gifts_coins_total,
         v.allow_comments, v.allow_gifts, v.is_featured, v.created_at,
         exists (select 1 from likes l where l.video_id = v.id and l.user_id = auth.uid()),
         exists (select 1 from follows f where f.follower_id = auth.uid() and f.following_id = v.user_id),
         v.category, p.country_code, p.language, public._level(p.followers_count), p.account_type,
         v.is_premium, v.premium_coins, lk.locked, v.frame, v.ep_no
  from videos v join profiles p on p.id = v.user_id
  join user_series s on s.id = v.series_id and (not s.is_hidden or s.owner_id = auth.uid())
  cross join lateral (select v.is_premium and not public._premium_free(v.user_id)
                        and not exists (select 1 from premium_unlocks u where u.user_id = auth.uid() and u.video_id = v.id) as locked) lk
  where v.series_id = p_series and v.status = 'published' and p.status = 'active' and v.ep_no >= coalesce(p_from_ep, 1)
  order by v.ep_no, v.id
  limit least(greatest(p_limit, 1), 30);
$$;

create or replace function public.series_view(p_id bigint) returns void
language sql security definer set search_path = public as $$
  update user_series set views = views + 1 where id = p_id and auth.uid() is not null;
$$;

-- নিজের সিরিজ এডিট / ডিলিট (পর্বগুলো সাধারণ ভিডিও হয়ে থাকবে)
create or replace function public.update_series(p_id bigint, p_title text, p_desc text, p_cover text default null)
returns void language plpgsql security definer set search_path = public as $$
declare u uuid := public._active_user(); t text := btrim(coalesce(p_title, ''));
begin
  if length(t) < 1 or length(t) > 60 then raise exception 'BAD_TITLE'; end if;
  update user_series set title = t, description = nullif(btrim(coalesce(p_desc, '')), ''), cover_url = coalesce(p_cover, cover_url), updated_at = now()
  where id = p_id and owner_id = u;
  if not found then raise exception 'NOT_FOUND'; end if;
exception when unique_violation then raise exception 'SERIES_EXISTS';
end $$;

create or replace function public.delete_series(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid := public._active_user();
begin
  update videos set series_id = null, ep_no = null where series_id = p_id and user_id = u;
  delete from user_series where id = p_id and owner_id = u;
end $$;

-- এডমিন
create or replace function public.admin_user_series(p_q text default null)
returns table(id bigint, kind text, title text, owner_id uuid, user_no bigint, username text, episodes int, pending int, views bigint, is_hidden boolean, updated_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._require_admin();
  return query
  select s.id, s.kind, s.title, s.owner_id, p.user_no::bigint, p.username,
         (select count(*)::int from videos v where v.series_id = s.id and v.status = 'published'),
         (select count(*)::int from videos v where v.series_id = s.id and v.status = 'pending'),
         s.views, s.is_hidden, s.updated_at
  from user_series s join profiles p on p.id = s.owner_id
  where p_q is null or p_q = '' or s.title ilike '%' || p_q || '%' or p.username ilike '%' || p_q || '%' or p.user_no::text = p_q
  order by s.updated_at desc limit 200;
end $$;

create or replace function public.admin_series_action(p_id bigint, p_action text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public._require_admin();
  if p_action = 'hide' then update user_series set is_hidden = true where id = p_id;
  elsif p_action = 'show' then update user_series set is_hidden = false where id = p_id;
  elsif p_action = 'delete' then update videos set series_id = null, ep_no = null where series_id = p_id; delete from user_series where id = p_id;
  else raise exception 'BAD_ACTION'; end if;
end $$;

revoke execute on function public.my_series(text), public.create_series(text, text, text), public.set_video_series(bigint, bigint, int),
  public.series_list(text, int, int), public.series_get(bigint), public.series_feed(bigint, int, int), public.series_view(bigint),
  public.update_series(bigint, text, text, text), public.delete_series(bigint), public.admin_user_series(text), public.admin_series_action(bigint, text)
  from public, anon;
grant execute on function public.my_series(text), public.create_series(text, text, text), public.set_video_series(bigint, bigint, int),
  public.series_list(text, int, int), public.series_get(bigint), public.series_feed(bigint, int, int), public.series_view(bigint),
  public.update_series(bigint, text, text, text), public.delete_series(bigint), public.admin_user_series(text), public.admin_series_action(bigint, text)
  to authenticated;
