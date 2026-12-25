-- =====================================================================
--  08: accent-insensitive niche matching + status flags for a downstream app
--  Run after 01, 04, 06, 07 (idempotent).
-- =====================================================================

create extension if not exists unaccent with schema extensions;

-- ---------------------------------------------------------------------
-- 1. Niche matching that ignores Spanish accents ("cómo" = "como")
-- ---------------------------------------------------------------------
create or replace function refresh_niche_links(p_days int default 60)
returns jsonb
language plpgsql
set search_path = public, extensions
as $$
declare n_v int := 0; n_h int := 0;
begin
  with terms as (
    select n.id as niche_id, lower(extensions.unaccent(ltrim(btrim(t.term), '#'))) as term
    from niches n cross join lateral unnest(n.keywords || n.hashtags) as t(term)
    where n.active and length(ltrim(btrim(t.term), '#')) >= 3
  ), rx as (
    select niche_id, term,
           '(^|[^[:alnum:]])' || regexp_replace(term, '([.^$*+?(){}|\[\]\\])', '\\\1', 'g') || '($|[^[:alnum:]])' as pat
    from terms
  ), ins as (
    insert into video_niches (video_id, niche_id, matched_term, source)
    select distinct on (v.id, rx.niche_id) v.id, rx.niche_id, rx.term, 'text_match'
    from videos v
    join rx on lower(extensions.unaccent(coalesce(v.title, '') || ' ' || coalesce(v.description, ''))) ~ rx.pat
            or rx.term = any (v.hashtags)
    where v.first_seen_at >= now() - make_interval(days => p_days)
    on conflict do nothing
    returning 1
  ) select count(*) into n_v from ins;

  with terms as (
    select n.id as niche_id, lower(extensions.unaccent(ltrim(btrim(t.term), '#'))) as term
    from niches n cross join lateral unnest(n.keywords || n.hashtags) as t(term)
    where n.active and length(ltrim(btrim(t.term), '#')) >= 4
  ), m as (
    select s.hashtag_id as hid, n.id as nid, 'industry:' || (s.extra->>'list_industry') as why
    from niches n
    join hashtag_snapshots s on s.captured_at >= now() - make_interval(days => p_days)
                            and (s.extra->>'list_industry') = any (n.tiktok_industries)
    where n.active
    union all
    select h.id, t.niche_id, 'term:' || t.term
    from terms t join hashtags h on h.platform = 'tiktok' and position(t.term in lower(extensions.unaccent(h.tag))) > 0
  ), ins as (
    insert into hashtag_niches (hashtag_id, niche_id, matched_by)
    select distinct on (m.hid, m.nid) m.hid, m.nid, m.why from m
    on conflict do nothing
    returning 1
  ) select count(*) into n_h from ins;

  return jsonb_build_object('new_video_links', n_v, 'new_hashtag_links', n_h);
end $$;

-- ---------------------------------------------------------------------
-- 2. Thresholds that define "trending" and the asset workflow (tunable)
-- ---------------------------------------------------------------------
insert into settings (key, value, note) values
  ('trending_max_age_days',       '14',   'A video older than this is never "trending"'),
  ('trending_min_views',          '5000', 'Minimum views to count as trending'),
  ('trending_min_views_per_sub',  '2',    'Outlier ratio (views / channel subscribers) that qualifies a video as trending'),
  ('asset_max_attempts',          '3',    'A failed download is retried until it has been attempted this many times'),
  ('asset_claim_timeout_minutes', '120',  'A video stuck in "downloading" longer than this becomes claimable again')
on conflict (key) do nothing;

-- ---------------------------------------------------------------------
-- 3. video_assets: the ONE table a downstream app writes to (through set_asset_status / claim_assets)
-- ---------------------------------------------------------------------
create table if not exists video_assets (
  video_id    bigint primary key references videos(id) on delete cascade,
  status      text not null check (status in ('downloading','downloaded','failed','skipped')),
  local_path  text,
  file_bytes  bigint,
  error       text,
  attempts    int not null default 0,
  updated_by  text,
  claimed_at  timestamptz,
  updated_at  timestamptz not null default now()
);
create index if not exists video_assets_status_idx on video_assets (status);
alter table video_assets enable row level security;

-- ---------------------------------------------------------------------
-- 4. v_video_status: the read surface (one row per video with every flag)
-- ---------------------------------------------------------------------
create or replace view v_video_status with (security_invoker = true) as
with cfg as (
  select coalesce((select (s.value #>> '{}')::int     from settings s where s.key = 'trending_max_age_days'), 14)   as max_age,
         coalesce((select (s.value #>> '{}')::bigint  from settings s where s.key = 'trending_min_views'), 5000)    as min_views,
         coalesce((select (s.value #>> '{}')::numeric from settings s where s.key = 'trending_min_views_per_sub'), 2) as min_vps,
         coalesce((select (s.value #>> '{}')::int     from settings s where s.key = 'asset_max_attempts'), 3)       as max_attempts,
         coalesce((select (s.value #>> '{}')::int     from settings s where s.key = 'asset_claim_timeout_minutes'), 120) as claim_minutes
), base as (
  select pf.video_id, pf.platform, pf.platform_video_id, pf.url, pf.title, pf.published_at, pf.duration_s,
         pf.is_short_form, pf.language, pf.hashtags, pf.is_own, pf.channel_title, pf.subscriber_count,
         pf.view_count, pf.like_count, pf.comment_count, pf.share_count, pf.save_count,
         pf.engagement_rate, pf.views_per_sub, pf.age_hours, pf.last_snapshot_at,
         coalesce((select array_agg(distinct n.slug order by n.slug)
                   from video_niches vn join niches n on n.id = vn.niche_id where vn.video_id = pf.video_id), '{}'::text[]) as niche_slugs,
         (a.video_id is not null) as is_labeled,
         a.hook_type, a.hook_text, a.format, a.topic, a.tone, a.cta_type,
         v.extra->>'transcript_status' as transcript_status,
         exists (select 1 from content_chunks c where c.video_id = pf.video_id and c.embedding is not null) as is_embedded,
         (pf.published_at >= now() - make_interval(days => cfg.max_age)
          and pf.view_count >= cfg.min_views
          and (pf.views_per_sub >= cfg.min_vps
               or exists (select 1 from video_snapshots s
                          where s.video_id = pf.video_id and s.source = 'yt_most_popular'
                            and s.captured_at >= now() - interval '36 hours'))) as is_trending,
         coalesce(x.status, 'none') as asset_status,
         x.local_path as asset_local_path, x.attempts as asset_attempts, x.updated_at as asset_updated_at,
         (x.video_id is null
          or (x.status = 'failed' and x.attempts < cfg.max_attempts)
          or (x.status = 'downloading' and x.claimed_at < now() - make_interval(mins => cfg.claim_minutes)
              and x.attempts < cfg.max_attempts)) as asset_claimable
  from v_video_perf pf
  cross join cfg
  join videos v on v.id = pf.video_id
  left join creative_analysis a on a.video_id = pf.video_id
  left join video_assets x on x.video_id = pf.video_id
)
select b.*,
       (b.is_trending and b.is_labeled and cardinality(b.niche_slugs) > 0 and not b.is_own and b.url is not null and b.asset_claimable) as ready_to_download
from base b;

-- ---------------------------------------------------------------------
-- 5. RPCs for the downstream app
-- ---------------------------------------------------------------------
-- Atomically picks up to p_limit videos that are ready_to_download and marks them 'downloading'.
create or replace function claim_assets(
  p_limit int default 5, p_worker text default 'downstream', p_niche text default null, p_platform text default null
)
returns table (video_id bigint, platform text, platform_video_id text, url text, title text,
               niche_slugs text[], views_per_sub numeric, view_count bigint, hook_type text, hook_text text, asset_attempts int)
language plpgsql
set search_path = public, extensions
as $$
#variable_conflict use_column
begin
  return query
  with pick as (
    select s.video_id from v_video_status s
    where s.ready_to_download
      and (p_niche is null or p_niche = any (s.niche_slugs))
      and (p_platform is null or s.platform = p_platform)
    order by s.views_per_sub desc nulls last, s.view_count desc
    limit p_limit
  ), claimed as (
    insert into video_assets as va (video_id, status, attempts, updated_by, claimed_at, updated_at)
    select pick.video_id, 'downloading', 1, p_worker, now(), now() from pick
    on conflict (video_id) do update set
      status = 'downloading', attempts = va.attempts + 1, updated_by = excluded.updated_by,
      claimed_at = now(), updated_at = now(), error = null
      where va.status in ('failed', 'downloading')
    returning va.video_id, va.attempts
  )
  select s.video_id, s.platform, s.platform_video_id, s.url, s.title, s.niche_slugs,
         s.views_per_sub, s.view_count, s.hook_type, s.hook_text, c.attempts
  from v_video_status s join claimed c on c.video_id = s.video_id;
end $$;

-- Records the outcome of a download (or any asset decision).
create or replace function set_asset_status(
  p_video_id bigint, p_status text, p_local_path text default null, p_file_bytes bigint default null,
  p_error text default null, p_worker text default null
)
returns jsonb
language plpgsql
set search_path = public, extensions
as $$
begin
  if p_status not in ('downloading', 'downloaded', 'failed', 'skipped') then
    raise exception 'invalid status %, allowed: downloading, downloaded, failed, skipped', p_status;
  end if;
  if not exists (select 1 from videos where id = p_video_id) then
    raise exception 'unknown video_id %', p_video_id;
  end if;
  insert into video_assets as va (video_id, status, local_path, file_bytes, error, attempts, updated_by, claimed_at, updated_at)
  values (p_video_id, p_status, p_local_path, p_file_bytes, case when p_status = 'failed' then p_error end,
          case when p_status = 'downloading' then 1 else 0 end, p_worker,
          case when p_status = 'downloading' then now() end, now())
  on conflict (video_id) do update set
    status     = excluded.status,
    local_path = coalesce(excluded.local_path, va.local_path),
    file_bytes = coalesce(excluded.file_bytes, va.file_bytes),
    error      = case when excluded.status = 'failed' then excluded.error else null end,
    updated_by = coalesce(excluded.updated_by, va.updated_by),
    updated_at = now();
  return jsonb_build_object('video_id', p_video_id, 'status', p_status);
end $$;

-- ---------------------------------------------------------------------
-- 6. Security
-- ---------------------------------------------------------------------
do $$
declare f regprocedure;
begin
  for f in
    select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = any (array['claim_assets', 'set_asset_status', 'refresh_niche_links'])
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;
