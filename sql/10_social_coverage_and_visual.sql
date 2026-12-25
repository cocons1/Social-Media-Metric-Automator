-- =====================================================================
--  10: Instagram + Facebook + niche-targeted TikTok + TikTok growth tracking + visual analysis
--  Run after 01, 04, 06, 07, 08, 09 (idempotent).
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Settings
-- ---------------------------------------------------------------------
insert into settings (key, value, note) values
  ('social_discovery_platforms',  '["instagram","facebook"]', 'Platforms whose NICHE DISCOVERY runs (add "tiktok" to also search TikTok by hashtag: about $1.7 per 1,000 videos)'),
  ('social_tracking_platforms',   '["tiktok","instagram","facebook"]', 'Platforms whose known videos are re-polled by URL to build growth curves'),
  ('social_terms_per_niche',      '2',   'Hashtags per niche and platform per discovery run (least recently used first)'),
  ('social_results_per_term',     '15',  'Videos requested per hashtag / account / page per run'),
  ('social_discovery_every_days', '3',   'How often each niche is re-discovered on each platform'),
  ('social_track_per_run',        '{"tiktok":30,"instagram":10,"facebook":10}', 'Videos re-polled per tracking run, per platform'),
  ('social_track_min_hours_between', '{"tiktok":10,"instagram":24,"facebook":24}', 'Minimum hours between two polls of the same video, per platform'),
  ('social_track_max_age_days',   '7',   'A video is re-polled until it is this many days old'),
  ('apify_actor_price_per_1000',  '{"clockworks/tiktok-scraper":1.7,"rowfinch/instagram-hashtag-scraper":0.30,"apify/instagram-hashtag-scraper":2.30,"apify/instagram-scraper":2.30,"dami_studio/facebook-reels-scraper":0.35,"apify/facebook-reels-scraper":3.0}', 'USD per 1,000 results per actor, used to ESTIMATE spend (check each actor''s pricing tab; the Apify facebook figure is an assumption)'),
  ('actor_tiktok',                '["clockworks/tiktok-scraper"]', 'Apify actors for TikTok search + tracking (tried in order)'),
  ('actor_instagram_hashtag',     '["rowfinch/instagram-hashtag-scraper","apify/instagram-hashtag-scraper"]', 'Instagram hashtags: cheap community actor first, official as fallback'),
  ('actor_instagram_account',     '["apify/instagram-scraper"]',   'Instagram accounts and post-URL tracking'),
  ('actor_facebook',              '["dami_studio/facebook-reels-scraper","apify/facebook-reels-scraper"]', 'Facebook Page reels and reel-URL tracking: cheap first, official as fallback'),
  ('trending_min_views_per_hour', '2000','Alternative trending test for platforms without follower counts: average views per hour...'),
  ('trending_fast_window_days',   '3',   '...for videos younger than this many days'),
  ('visual_max_per_run',          '8',   'Videos analysed visually per job run'),
  ('visual_max_duration_s',       '180', 'Longer videos are not analysed (cost control)'),
  ('visual_min_views',            '5000','Only videos with at least this many views get a visual analysis'),
  ('visual_max_file_mb',          '14',  'Largest downloaded file sent inline to Gemini')
on conflict (key) do nothing;

-- ---------------------------------------------------------------------
-- 2. Generalise the Apify ledger; per-niche watch lists
-- ---------------------------------------------------------------------
alter table apify_usage drop constraint if exists apify_usage_kind_check;
alter table apify_usage add column if not exists platform text;
alter table apify_usage add column if not exists actor    text;
alter table apify_usage add column if not exists niche_id bigint;
create index if not exists apify_usage_lookup_idx on apify_usage (platform, kind, niche_id, ran_at desc);

create table if not exists niche_sources (
  id        bigint generated always as identity primary key,
  niche_id  bigint not null references niches(id) on delete cascade,
  platform  text not null check (platform in ('tiktok','instagram','facebook')),
  kind      text not null check (kind in ('hashtag','keyword','account','page')),
  value     text not null,       -- hashtag/keyword text; Instagram username; Facebook Page URL
  active    boolean not null default true,
  added_at  timestamptz not null default now(),
  unique (niche_id, platform, kind, value),
  check ((platform = 'tiktok'    and kind in ('hashtag','keyword'))
      or (platform = 'instagram' and kind in ('hashtag','account'))
      or (platform = 'facebook'  and kind = 'page'))
);
alter table niche_sources enable row level security;

-- ---------------------------------------------------------------------
-- 3. Visual analysis table
-- ---------------------------------------------------------------------
create table if not exists visual_analysis (
  video_id               bigint primary key references videos(id) on delete cascade,
  status                 text not null check (status in ('ok','failed')),
  error                  text,
  attempts               int not null default 0,
  model                  text,
  input_mode             text,           -- youtube_url | file
  analyzed_at            timestamptz not null default now(),
  format                 text,
  hook_visual            text,
  first_3s_has_face      boolean,
  first_3s_text_overlay  boolean,
  pacing                 text,
  shot_count             int,
  avg_shot_seconds       numeric,
  has_text_overlay       boolean,
  has_burned_in_captions boolean,
  people_on_screen       text,
  setting                text,
  audio_style            text,
  speech_present         boolean,
  music_present          boolean,
  spoken_language        text,
  production_quality     text,
  visual_cta             text,
  main_subjects          text[],
  summary                text,
  confidence             numeric
);
create index if not exists visual_analysis_status_idx on visual_analysis (status);
alter table visual_analysis enable row level security;

-- ---------------------------------------------------------------------
-- 4. Usage logging (also remembers which hashtags were used, for rotation)
-- ---------------------------------------------------------------------
create or replace function log_social_usage(
  p_platform text, p_kind text, p_rows int, p_niche_id bigint default null,
  p_actor text default null, p_terms text[] default null
)
returns numeric
language plpgsql
set search_path = public, extensions
as $$
declare price numeric; cost numeric;
begin
  price := coalesce((select (s.value ->> p_actor)::numeric from settings s where s.key = 'apify_actor_price_per_1000'), 3.0);
  cost  := coalesce(p_rows, 0) * price / 1000 + 0.001;
  insert into apify_usage (region, kind, rows, est_cost_usd, platform, actor, niche_id)
  values (null, p_kind, p_rows, cost, p_platform, p_actor, p_niche_id);
  if p_terms is not null and p_niche_id is not null then
    insert into search_log (kind, niche_id, keyword, region, last_run_at, results)
    select p_platform || '_term', p_niche_id, t, 'ALL', now(), p_rows from unnest(p_terms) t
    on conflict (kind, niche_id, keyword, region) do update set last_run_at = now(), results = excluded.results;
  end if;
  return cost;
end $$;

-- ---------------------------------------------------------------------
-- 5. TikTok growth tracking: which known videos to re-poll
-- ---------------------------------------------------------------------
create or replace function social_videos_to_track(p_platform text default 'tiktok', p_limit int default 40)
returns table (video_id bigint, platform_video_id text, url text, snapshots bigint)
language sql stable
set search_path = public, extensions
as $$
  with cfg as (
    select coalesce((select (s.value #>> '{}')::int from settings s where s.key = 'social_track_max_age_days'), 7)  as max_age,
           coalesce((select (s.value ->> p_platform)::int from settings s where s.key = 'social_track_min_hours_between'), 10) as gap
  ), cand as (
    select v.id as vid, v.platform_video_id as pvid, v.url as vurl, v.last_view_count as lv,
           (select count(*) from video_snapshots s where s.video_id = v.id) as nsnap
    from videos v cross join cfg
    where v.platform = p_platform and v.url is not null and not v.is_own
      and v.first_seen_at >= now() - make_interval(days => cfg.max_age)
      and (v.last_snapshot_at is null or v.last_snapshot_at <= now() - make_interval(hours => cfg.gap))
      and exists (select 1 from video_niches vn where vn.video_id = v.id)      -- only niche-relevant videos cost money
  )
  select c.vid, c.pvid, c.vurl, c.nsnap from cand c
  order by (c.nsnap < 3) desc, c.lv desc nulls last
  limit p_limit
$$;

-- ---------------------------------------------------------------------
-- 6. The social planner: which jobs are due AND affordable (shares the monthly Apify budget)
-- ---------------------------------------------------------------------
create or replace function plan_social_jobs(p_force boolean default false, p_ignore_budget boolean default false)
returns table (job_key text, platform text, kind text, niche_id bigint, niche_slug text, region text,
               hashtags text[], queries text[], urls text[], results_limit int, est_cost numeric, actor text)
language sql stable
set search_path = public, extensions
as $$
  with cfg as (
    select coalesce((select (s.value #>> '{}')::numeric from settings s where s.key = 'apify_monthly_budget_usd'), 4.8) as budget,
           coalesce((select (s.value #>> '{}')::int from settings s where s.key = 'social_results_per_term'), 15)    as per_term,
           coalesce((select (s.value #>> '{}')::int from settings s where s.key = 'social_terms_per_niche'), 2)      as n_terms,
           coalesce((select (s.value #>> '{}')::int from settings s where s.key = 'social_discovery_every_days'), 3) as every_days,
           coalesce((select s.value from settings s where s.key = 'social_track_per_run'), '{}'::jsonb)          as track_n,
           coalesce((select s.value from settings s where s.key = 'social_track_min_hours_between'), '{}'::jsonb) as track_gap,
           coalesce((select s.value from settings s where s.key = 'apify_actor_price_per_1000'), '{}'::jsonb)    as aprices,
           coalesce((select array(select jsonb_array_elements_text(s.value)) from settings s where s.key = 'social_discovery_platforms'),
                    array['instagram','facebook']) as disc_platforms,
           coalesce((select array(select jsonb_array_elements_text(s.value)) from settings s where s.key = 'social_tracking_platforms'),
                    array['tiktok','instagram','facebook']) as track_platforms,
           coalesce((select case jsonb_typeof(s.value) when 'array' then s.value->>0 else s.value #>> '{}' end from settings s where s.key = 'actor_tiktok'), 'clockworks/tiktok-scraper') as a_tt,
           coalesce((select case jsonb_typeof(s.value) when 'array' then s.value->>0 else s.value #>> '{}' end from settings s where s.key = 'actor_instagram_hashtag'), 'rowfinch/instagram-hashtag-scraper') as a_igh,
           coalesce((select case jsonb_typeof(s.value) when 'array' then s.value->>0 else s.value #>> '{}' end from settings s where s.key = 'actor_instagram_account'), 'apify/instagram-scraper') as a_iga,
           coalesce((select case jsonb_typeof(s.value) when 'array' then s.value->>0 else s.value #>> '{}' end from settings s where s.key = 'actor_facebook'), 'dami_studio/facebook-reels-scraper') as a_fb
  ), spent as (
    select coalesce(sum(u.est_cost_usd), 0) as amt from apify_usage u where u.ran_at >= date_trunc('month', now())
  ), tags as (   -- hashtag terms per niche and platform, least recently used first
    select n.id as nid, p.plat, t.term,
           row_number() over (partition by n.id, p.plat order by l.last_run_at asc nulls first, t.term) as rn
    from niches n
    cross join (values ('tiktok'), ('instagram')) as p(plat)
    cross join lateral (
      select lower(ltrim(btrim(h), '#')) as term from unnest(n.hashtags) h
      union
      select lower(ltrim(btrim(ns.value), '#')) from niche_sources ns
      where ns.niche_id = n.id and ns.platform = p.plat and ns.kind = 'hashtag' and ns.active
    ) t
    left join search_log l on l.kind = p.plat || '_term' and l.niche_id = n.id and l.keyword = t.term and l.region = 'ALL'
    where n.active and length(t.term) >= 3
  ), raw as (
    select 'disc:' || t.plat || ':' || t.nid as jkey, t.plat as plat, 'discovery'::text as jkind, t.nid as nid, n.slug as slug,
           coalesce(n.regions[1], 'MX') as reg,
           array_agg(t.term order by t.rn) as tg,
           case when t.plat = 'tiktok'
                then coalesce((select array_agg(ns.value) from niche_sources ns
                               where ns.niche_id = t.nid and ns.platform = 'tiktok' and ns.kind = 'keyword' and ns.active), '{}'::text[])
                else '{}'::text[] end as qs,
           '{}'::text[] as us
    from tags t join niches n on n.id = t.nid cross join cfg
    where t.rn <= cfg.n_terms
    group by t.plat, t.nid, n.slug, n.regions
    union all
    select 'acct:instagram:' || ns.niche_id, 'instagram', 'account', ns.niche_id, n.slug, coalesce(n.regions[1], 'MX'),
           '{}'::text[], '{}'::text[],
           (array_agg('https://www.instagram.com/' || ltrim(ns.value, '@') || '/' order by ns.id))[1:5]
    from niche_sources ns join niches n on n.id = ns.niche_id
    where ns.platform = 'instagram' and ns.kind = 'account' and ns.active and n.active
    group by ns.niche_id, n.slug, n.regions
    union all
    select 'page:facebook:' || ns.niche_id, 'facebook', 'page', ns.niche_id, n.slug, coalesce(n.regions[1], 'MX'),
           '{}'::text[], '{}'::text[], (array_agg(ns.value order by ns.id))[1:5]
    from niche_sources ns join niches n on n.id = ns.niche_id
    where ns.platform = 'facebook' and ns.kind = 'page' and ns.active and n.active
    group by ns.niche_id, n.slug, n.regions
    union all
    select 'track:' || p.plat, p.plat, 'track', null::bigint, null::text, 'ALL', '{}'::text[], '{}'::text[],
           (select array_agg(x.url) from social_videos_to_track(p.plat, coalesce((cfg.track_n ->> p.plat)::int, 10)) x)
    from (values ('tiktok'), ('instagram'), ('facebook')) p(plat) cross join cfg
  ), sized as (
    select r.*,
           case when r.plat = 'tiktok' then cfg.a_tt
                when r.plat = 'facebook' then cfg.a_fb
                when r.jkind in ('account', 'track') then cfg.a_iga
                else cfg.a_igh end as jactor,
           (select max(u.ran_at) from apify_usage u
            where u.platform = r.plat and u.kind = r.jkind and u.niche_id is not distinct from r.nid) as last_run,
           case r.jkind
             when 'discovery' then greatest(1, cardinality(r.tg) + cardinality(r.qs)) * cfg.per_term
             when 'track'     then coalesce(cardinality(r.us), 0)
             else coalesce(cardinality(r.us), 0) * cfg.per_term end as rows_est
    from raw r cross join cfg
    where (r.jkind = 'track' and r.plat = any (cfg.track_platforms))
       or (r.jkind <> 'track' and r.plat = any (cfg.disc_platforms))
  ), due as (
    select s.*, (s.rows_est * coalesce((cfg.aprices ->> s.jactor)::numeric, 3.0) / 1000 + 0.001)::numeric as cost,
           case s.jkind when 'track' then 0 else 1 end as prio
    from sized s cross join cfg
    where s.rows_est > 0
      and (p_force
           or s.last_run is null
           or s.last_run <= now() - make_interval(hours =>
                case s.jkind when 'track' then coalesce((cfg.track_gap ->> s.plat)::int, 10) - 1
                             else cfg.every_days * 24 - 3 end))
  ), ranked as (
    select d.*, sum(d.cost) over (order by d.prio, d.last_run asc nulls first, d.plat, d.nid) as cum from due d
  )
  select k.jkey, k.plat, k.jkind, k.nid, k.slug, k.reg, k.tg, k.qs, k.us,
         case k.jkind when 'track' then 1 else c.per_term end, round(k.cost, 4), k.jactor
  from ranked k cross join spent sp cross join cfg c
  where p_ignore_budget or k.cum + sp.amt <= c.budget
  order by k.prio, k.last_run asc nulls first, k.plat, k.nid
$$;

-- Upper-bound monthly estimate per platform (assumes every job runs at full size on schedule)
create or replace function social_cost_forecast()
returns table (platform text, kind text, jobs_per_cycle bigint, est_usd_per_month numeric)
language sql stable
set search_path = public, extensions
as $$
  with f as (select * from plan_social_jobs(true, true))
  select f.platform, f.kind, count(*),
         round(sum(f.est_cost * case f.kind
                 when 'track' then 720.0 / greatest(coalesce((select (s.value ->> f.platform)::numeric from settings s where s.key = 'social_track_min_hours_between'), 12), 1)
                 else 30.0 / greatest(coalesce((select (s.value #>> '{}')::numeric from settings s where s.key = 'social_discovery_every_days'), 3), 1) end), 2)
  from f group by f.platform, f.kind order by 1, 2
$$;

-- ---------------------------------------------------------------------
-- 7. Ingest for TikTok search/tracking, Instagram and Facebook results
-- payload = {captured_at, platform, source, country, niche_id?, term?, items:[...], error?}
-- ---------------------------------------------------------------------
create or replace function social_video_rows(p jsonb)
returns table (
  video_id text, url text, caption text, published_at timestamptz, duration_s int, hashtags jsonb,
  cover_url text, media_url text, media_type text, author_handle text, author_key text, author_name text,
  author_followers bigint, sound_id text, sound_name text, sound_author text,
  views bigint, likes bigint, comments bigint, shares bigint, saves bigint, is_ad boolean, source_order int
)
language sql immutable
set search_path = public, extensions
as $$
  select distinct on (q.video_id)
         q.video_id, q.url, q.caption, q.published_at, q.duration_s, q.hashtags, q.cover_url, q.media_url, q.media_type,
         q.author_handle, lower(ltrim(q.author_handle, '@')), q.author_name, q.author_followers,
         q.sound_id, q.sound_name, q.sound_author, q.views, q.likes, q.comments, q.shares, q.saves,
         coalesce(q.is_ad, false), q.source_order
  from jsonb_to_recordset(coalesce(p->'items', '[]'::jsonb)) as q(
    video_id text, url text, caption text, published_at timestamptz, duration_s int, hashtags jsonb,
    cover_url text, media_url text, media_type text, author_handle text, author_name text, author_followers bigint,
    sound_id text, sound_name text, sound_author text,
    views bigint, likes bigint, comments bigint, shares bigint, saves bigint, is_ad boolean, source_order int)
  where q.video_id is not null
  order by q.video_id, q.source_order nulls last
$$;

create or replace function ingest_social_videos(payload jsonb)
returns jsonb
language plpgsql
set search_path = public, extensions
as $$
declare
  v_platform text := payload->>'platform';
  v_captured timestamptz := coalesce((payload->>'captured_at')::timestamptz, now());
  v_source   text := coalesce(payload->>'source', v_platform || '_search');
  v_country  text := coalesce(payload->>'country', 'ALL');
  v_niche    bigint := nullif(payload->>'niche_id', '')::bigint;
  n_ch int := 0; n_aud int := 0; n_vid int := 0; n_snap int := 0; n_chunk int := 0; n_link int := 0;
begin
  if v_platform is null or v_platform not in ('tiktok', 'instagram', 'facebook') then
    raise exception 'payload.platform must be tiktok, instagram or facebook';
  end if;
  if nullif(payload->>'error', '') is not null then
    insert into ingestion_runs (workflow, source, status, error)
    values ('social_' || v_platform, v_source, 'error', payload->>'error');
    return jsonb_build_object('error', payload->>'error');
  end if;

  with x as (
    select distinct on (r.author_key) r.* from social_video_rows(payload) r where r.author_key is not null and r.author_key <> ''
  ), up as (
    insert into channels as c (platform, platform_channel_id, handle, title, subscriber_count, updated_at)
    select v_platform, x.author_key, x.author_handle, x.author_name, x.author_followers, now() from x
    on conflict (platform, platform_channel_id) do update set
      handle = coalesce(excluded.handle, c.handle), title = coalesce(excluded.title, c.title),
      subscriber_count = coalesce(excluded.subscriber_count, c.subscriber_count), updated_at = now()
    returning c.id, c.subscriber_count
  ), snap as (
    insert into channel_snapshots (channel_id, captured_at, subscriber_count)
    select up.id, v_captured, up.subscriber_count from up where up.subscriber_count is not null
    on conflict do nothing returning 1
  ) select count(*) into n_ch from up;

  with x as (
    select distinct on (r.sound_id) r.sound_id, r.sound_name, r.sound_author
    from social_video_rows(payload) r where r.sound_id is not null and r.sound_id <> ''
  ), up as (
    insert into audios as a (platform, platform_audio_id, title, artist)
    select v_platform, x.sound_id, x.sound_name, x.sound_author from x
    on conflict (platform, platform_audio_id) do update set
      title = coalesce(excluded.title, a.title), artist = coalesce(excluded.artist, a.artist), last_seen_at = now()
    returning 1
  ) select count(*) into n_aud from up;

  with up as (
    insert into videos as v (platform, platform_video_id, channel_id, audio_id, url, title, description, published_at,
                             duration_s, hashtags, thumbnail_url, first_seen_region, extra, last_seen_at)
    select v_platform, r.video_id, ch.id, au.id, r.url, left(nullif(btrim(r.caption), ''), 100), r.caption, r.published_at,
           r.duration_s,
           case when jsonb_typeof(r.hashtags) = 'array'
                then array(select lower(ltrim(h, '#')) from jsonb_array_elements_text(r.hashtags) h) else '{}'::text[] end,
           r.cover_url, v_country,
           jsonb_strip_nulls(jsonb_build_object('is_ad', r.is_ad, 'media_url', r.media_url, 'media_type', r.media_type,
                                                'media_url_at', case when r.media_url is not null then now() end)),
           now()
    from social_video_rows(payload) r
    left join channels ch on ch.platform = v_platform and ch.platform_channel_id = r.author_key
    left join audios   au on au.platform = v_platform and au.platform_audio_id = r.sound_id
    on conflict (platform, platform_video_id) do update set
      channel_id = coalesce(excluded.channel_id, v.channel_id), audio_id = coalesce(excluded.audio_id, v.audio_id),
      description = coalesce(excluded.description, v.description), hashtags = excluded.hashtags,
      duration_s = coalesce(excluded.duration_s, v.duration_s),
      extra = v.extra || excluded.extra, last_seen_at = now()
    returning 1
  ) select count(*) into n_vid from up;

  with ins as (
    insert into video_snapshots (video_id, captured_at, source, region, view_count, like_count, comment_count,
                                 share_count, save_count, extra)
    select v.id, v_captured, v_source, v_country, r.views, r.likes, r.comments, r.shares, r.saves,
           jsonb_build_object('source_order', r.source_order)
    from social_video_rows(payload) r
    join videos v on v.platform = v_platform and v.platform_video_id = r.video_id
    on conflict do nothing returning 1
  ) select count(*) into n_snap from ins;

  with ins as (
    insert into content_chunks (source_type, video_id, text, content_hash)
    select 'caption', v.id, left(r.caption, 2000), md5('caption:' || v.id || ':' || left(r.caption, 2000))
    from social_video_rows(payload) r
    join videos v on v.platform = v_platform and v.platform_video_id = r.video_id
    where r.caption is not null and length(btrim(r.caption)) > 0
    on conflict (content_hash) do nothing returning 1
  ) select count(*) into n_chunk from ins;

  if v_niche is not null then
    with ins as (
      insert into video_niches (video_id, niche_id, matched_term, source)
      select v.id, v_niche, left(coalesce(payload->>'term', v_source), 80), 'social_search'
      from social_video_rows(payload) r
      join videos v on v.platform = v_platform and v.platform_video_id = r.video_id
      on conflict do nothing returning 1
    ) select count(*) into n_link from ins;
  end if;

  insert into ingestion_runs (workflow, source, rows_affected)
  values ('social_' || v_platform, v_source,
          jsonb_build_object('creators', n_ch, 'sounds', n_aud, 'videos', n_vid, 'snapshots', n_snap, 'new_chunks', n_chunk, 'niche_links', n_link));
  return jsonb_build_object('creators', n_ch, 'sounds', n_aud, 'videos', n_vid, 'snapshots', n_snap, 'new_chunks', n_chunk, 'niche_links', n_link);
end $$;

-- sounds seen in niche searches are more informative than the Explore sample: include them
create or replace function audio_sample_momentum(
  p_region text default 'MX', p_window_hours int default 48, p_min_videos int default 2, p_limit int default 25
)
returns table (
  audio_id bigint, title text, artist text,
  videos_now bigint, videos_prev bigint, delta bigint, growth_pct numeric,
  total_views_now bigint, avg_engagement_rate numeric
)
language sql stable
set search_path = public, extensions
as $$
  with obs as (
    select distinct v.id as video_id, v.audio_id,
           (s.captured_at >= now() - make_interval(hours => p_window_hours)) as is_now
    from video_snapshots s
    join videos v on v.id = s.video_id
    where v.platform in ('tiktok', 'instagram') and v.audio_id is not null
      and s.source in ('tiktok_explore', 'tiktok_search', 'tiktok_tracked', 'instagram_search') and s.region = p_region
      and s.captured_at >= now() - make_interval(hours => 2 * p_window_hours)
  ), agg as (
    select o.audio_id,
           count(*) filter (where o.is_now)       as vn,
           count(*) filter (where not o.is_now)   as vp,
           sum(pf.view_count) filter (where o.is_now) as views_now,
           avg(pf.engagement_rate) filter (where o.is_now) as er
    from obs o left join v_video_perf pf on pf.video_id = o.video_id
    group by o.audio_id
  )
  select a.id, a.title, a.artist, g.vn, g.vp, g.vn - g.vp,
         round((100.0 * (g.vn - g.vp) / nullif(g.vp, 0))::numeric, 1),
         g.views_now::bigint, round(g.er::numeric, 5)
  from agg g join audios a on a.id = g.audio_id
  where g.vn >= p_min_videos
  order by 6 desc, 4 desc, 8 desc nulls last
  limit p_limit
$$;

-- ---------------------------------------------------------------------
-- 8. Visual analysis: selection, storage, performance by visual feature
-- ---------------------------------------------------------------------
-- (defined after the view below, because it reads v_video_status)

-- ---------------------------------------------------------------------
-- 9. v_video_status: adds visual columns and a follower-independent "fast mover" trending path
--    (Instagram/Facebook rows have no follower counts, so views-per-subscriber is NULL for them)
-- ---------------------------------------------------------------------
drop view if exists v_video_status;
create view v_video_status with (security_invoker = true) as
with cfg as (
  select coalesce((select (s.value #>> '{}')::int     from settings s where s.key = 'trending_max_age_days'), 14)   as max_age,
         coalesce((select (s.value #>> '{}')::bigint  from settings s where s.key = 'trending_min_views'), 5000)    as min_views,
         coalesce((select (s.value #>> '{}')::numeric from settings s where s.key = 'trending_min_views_per_sub'), 2) as min_vps,
         coalesce((select (s.value #>> '{}')::numeric from settings s where s.key = 'trending_min_views_per_hour'), 2000) as min_vph,
         coalesce((select (s.value #>> '{}')::int     from settings s where s.key = 'trending_fast_window_days'), 3) as fast_days,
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
         (va.status = 'ok') as is_visual_analyzed,
         case when va.status = 'ok' then va.format end as visual_format,
         case when va.status = 'ok' then va.pacing end as visual_pacing,
         case when va.status = 'ok' then va.has_text_overlay end as visual_has_text_overlay,
         case when va.status = 'ok' then va.hook_visual end as visual_hook,
         (pf.published_at >= now() - make_interval(days => cfg.max_age)
          and pf.view_count >= cfg.min_views
          and (pf.views_per_sub >= cfg.min_vps
               or exists (select 1 from video_snapshots s
                          where s.video_id = pf.video_id and s.source = 'yt_most_popular'
                            and s.captured_at >= now() - interval '36 hours')
               or (pf.age_hours <= cfg.fast_days * 24 and pf.avg_views_per_hour >= cfg.min_vph))) as is_trending,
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
  left join visual_analysis va on va.video_id = pf.video_id
  left join video_assets x on x.video_id = pf.video_id
)
select b.*,
       (b.is_trending and b.is_labeled and cardinality(b.niche_slugs) > 0 and not b.is_own and b.url is not null and b.asset_claimable) as ready_to_download
from base b;

create or replace function videos_needing_visual(p_limit int default 8)
returns table (video_id bigint, platform text, platform_video_id text, url text, media_url text, cover_url text, duration_s int, title text)
language sql stable
set search_path = public, extensions
as $$
  with cfg as (
    select coalesce((select (s.value #>> '{}')::int    from settings s where s.key = 'visual_max_duration_s'), 180) as maxd,
           coalesce((select (s.value #>> '{}')::bigint from settings s where s.key = 'visual_min_views'), 5000)    as minv
  )
  select s.video_id, s.platform, s.platform_video_id, s.url, v.extra->>'media_url', v.thumbnail_url, s.duration_s, s.title
  from v_video_status s
  join videos v on v.id = s.video_id
  cross join cfg
  left join visual_analysis va on va.video_id = s.video_id
  where (va.video_id is null or (va.status = 'failed' and va.attempts < 3 and va.analyzed_at < now() - interval '6 hours'))
    and s.duration_s is not null and s.duration_s <= cfg.maxd
    and s.view_count >= cfg.minv
    and cardinality(s.niche_slugs) > 0
    and (s.platform = 'youtube' or (v.extra->>'media_url') is not null or v.thumbnail_url is not null)
  order by s.is_trending desc, s.views_per_sub desc nulls last, s.view_count desc
  limit p_limit
$$;

create or replace function ingest_visual_analysis(payload jsonb)
returns jsonb
language plpgsql
set search_path = public, extensions
as $$
declare n_ok int := 0; n_fail int := 0;
begin
  with x as (
    select * from jsonb_to_recordset(coalesce(payload->'items', '[]'::jsonb)) as q(
      video_id bigint, status text, error text, model text, input_mode text, format text, hook_visual text,
      first_3s_has_face boolean, first_3s_text_overlay boolean, pacing text, shot_count int, avg_shot_seconds numeric,
      has_text_overlay boolean, has_burned_in_captions boolean, people_on_screen text, setting text, audio_style text,
      speech_present boolean, music_present boolean, spoken_language text, production_quality text,
      visual_cta text, main_subjects jsonb, summary text, confidence numeric)
  ), ins as (
    insert into visual_analysis as va (video_id, status, error, attempts, model, input_mode, analyzed_at, format, hook_visual,
        first_3s_has_face, first_3s_text_overlay, pacing, shot_count, avg_shot_seconds, has_text_overlay, has_burned_in_captions,
        people_on_screen, setting, audio_style, speech_present, music_present, spoken_language, production_quality,
        visual_cta, main_subjects, summary, confidence)
    select x.video_id, case when x.status = 'ok' then 'ok' else 'failed' end, left(x.error, 300),
           case when x.status = 'ok' then 0 else 1 end, coalesce(x.model, payload->>'model'), x.input_mode, now(),
           case when x.format = any (array['talking_head','voiceover_broll','screen_recording','skit_acted','tutorial_demo','text_on_screen',
                'compilation','animation','product_showcase','pov','interview','reaction','dance_trend','slideshow']) then x.format else 'other' end,
           left(x.hook_visual, 300), x.first_3s_has_face, x.first_3s_text_overlay,
           case when x.pacing = any (array['slow','medium','fast','very_fast']) then x.pacing end,
           x.shot_count, x.avg_shot_seconds, x.has_text_overlay, x.has_burned_in_captions,
           case when x.people_on_screen = any (array['none','one','two_plus','crowd']) then x.people_on_screen end,
           case when x.setting = any (array['home_indoors','kitchen','outdoors','studio','car','workplace','gym','nature','abstract_graphic']) then x.setting else 'other' end,
           case when x.audio_style = any (array['original_speech','trending_music','voiceover_with_music','sound_effects_only','silence']) then x.audio_style else 'other' end,
           x.speech_present, x.music_present, left(x.spoken_language, 20),
           case when x.production_quality = any (array['low_fi_ugc','polished_ugc','professional']) then x.production_quality end,
           left(x.visual_cta, 200),
           case when jsonb_typeof(x.main_subjects) = 'array' then array(select lower(left(e, 40)) from jsonb_array_elements_text(x.main_subjects) e limit 6) end,
           left(x.summary, 300), x.confidence
    from x join videos v on v.id = x.video_id
    on conflict (video_id) do update set
      status = excluded.status, error = excluded.error,
      attempts = case when excluded.status = 'ok' then 0 else va.attempts + 1 end,
      model = excluded.model, input_mode = excluded.input_mode, analyzed_at = now(),
      format = excluded.format, hook_visual = excluded.hook_visual, first_3s_has_face = excluded.first_3s_has_face,
      first_3s_text_overlay = excluded.first_3s_text_overlay, pacing = excluded.pacing, shot_count = excluded.shot_count,
      avg_shot_seconds = excluded.avg_shot_seconds, has_text_overlay = excluded.has_text_overlay,
      has_burned_in_captions = excluded.has_burned_in_captions, people_on_screen = excluded.people_on_screen,
      setting = excluded.setting, audio_style = excluded.audio_style, speech_present = excluded.speech_present,
      music_present = excluded.music_present, spoken_language = excluded.spoken_language,
      production_quality = excluded.production_quality, visual_cta = excluded.visual_cta,
      main_subjects = excluded.main_subjects, summary = excluded.summary, confidence = excluded.confidence
    returning va.status
  ) select count(*) filter (where status = 'ok'), count(*) filter (where status = 'failed') into n_ok, n_fail from ins;

  insert into ingestion_runs (workflow, source, rows_affected)
  values ('visual_analysis', payload->>'model', jsonb_build_object('analysed', n_ok, 'failed', n_fail));
  return jsonb_build_object('analysed', n_ok, 'failed', n_fail);
end $$;

-- Which visual features work in a niche?  dimension: format | pacing | people_on_screen | setting | audio_style |
--   production_quality | has_text_overlay | first_3s_has_face
create or replace function niche_visual_performance(
  p_niche_id bigint, p_dimension text default 'format', p_since_days int default 60,
  p_min_n int default 3, p_outlier_ratio numeric default 2
)
returns table (label text, n_videos bigint, median_views_per_hour numeric, median_views_per_sub numeric, pct_outliers numeric)
language sql stable
set search_path = public, extensions
as $$
  select x.label, count(*),
         round((percentile_cont(0.5) within group (order by x.vph))::numeric, 1),
         round((percentile_cont(0.5) within group (order by x.vps))::numeric, 3),
         round(100.0 * count(*) filter (where x.vps >= p_outlier_ratio) / nullif(count(*) filter (where x.vps is not null), 0), 1)
  from (
    select case p_dimension when 'format' then va.format when 'pacing' then va.pacing when 'people_on_screen' then va.people_on_screen
                            when 'setting' then va.setting when 'audio_style' then va.audio_style
                            when 'production_quality' then va.production_quality
                            when 'has_text_overlay' then va.has_text_overlay::text
                            when 'first_3s_has_face' then va.first_3s_has_face::text end as label,
           pf.avg_views_per_hour as vph, pf.views_per_sub as vps
    from visual_analysis va
    join v_video_perf pf on pf.video_id = va.video_id
    where va.status = 'ok' and pf.avg_views_per_hour is not null and pf.age_hours >= 24
      and pf.published_at >= now() - make_interval(days => p_since_days)
      and (p_niche_id is null or exists (select 1 from video_niches vn where vn.video_id = va.video_id and vn.niche_id = p_niche_id))
  ) x
  where x.label is not null
  group by x.label
  having count(*) >= p_min_n
  order by 3 desc
$$;

-- brief evidence now includes visual findings
create or replace function brief_evidence(p_niche_id bigint default null, p_region text default 'MX', p_days int default 7)
returns jsonb
language sql stable
set search_path = public, extensions
as $$
  with scope as (
    select v.id from videos v
    where p_niche_id is null
       or exists (select 1 from video_niches vn where vn.video_id = v.id and vn.niche_id = p_niche_id)
  )
  select jsonb_build_object(
    'niche', (select to_jsonb(n) - 'created_at' from niches n where n.id = p_niche_id),
    'region', p_region, 'window_days', p_days, 'generated_at', now(),
    'sample', jsonb_build_object(
        'videos_in_scope_last_14d', (select count(*) from scope s join videos v on v.id = s.id where v.first_seen_at >= now() - interval '14 days'),
        'labelled_videos',          (select count(*) from creative_analysis a join scope s on s.id = a.video_id)),
    'niche_hashtags', coalesce((select jsonb_agg(to_jsonb(t)) from (
        select h.tag, l.extra->>'trend_stage' as stage, (l.extra->>'momentum_pct')::numeric as momentum_pct, l.post_count, l.view_count
        from (select distinct on (s.hashtag_id) s.* from hashtag_snapshots s
              where s.country = p_region and s.period_days = 7 and s.captured_at >= now() - make_interval(days => p_days)
              order by s.hashtag_id, s.captured_at desc) l
        join hashtags h on h.id = l.hashtag_id
        where p_niche_id is not null and exists (select 1 from hashtag_niches hn where hn.hashtag_id = h.id and hn.niche_id = p_niche_id)
        order by (l.extra->>'momentum_pct')::numeric desc nulls last limit 10) t), '[]'::jsonb),
    'market_hashtags', coalesce((select jsonb_agg(to_jsonb(t)) from (
        select tag, trend_stage as stage, momentum_pct, post_count
        from hashtags_rising(p_region, 7, array['rising','peaking'], p_days * 24, 10)) t), '[]'::jsonb),
    'search_trends', coalesce((select jsonb_agg(to_jsonb(t)) from (
        select term, polls, hours_on_chart, max_approx_traffic, still_trending, top_news_title
        from search_trend_persistence(p_region, p_days * 24, 10)) t), '[]'::jsonb),
    'sounds_in_sample', coalesce((select jsonb_agg(to_jsonb(t)) from (
        select title, artist, videos_now, videos_prev, total_views_now
        from audio_sample_momentum(p_region, p_days * 12, 2, 8)) t), '[]'::jsonb),
    'outliers', coalesce((select jsonb_agg(to_jsonb(t)) from (
        select pf.platform, pf.title, pf.url, pf.view_count, pf.subscriber_count, pf.views_per_sub, pf.engagement_rate,
               pf.age_hours, pf.duration_s, a.hook_text, a.hook_type, a.format, a.topic, a.tone
        from v_video_perf pf join scope s on s.id = pf.video_id
        left join creative_analysis a on a.video_id = pf.video_id
        where pf.published_at >= now() - make_interval(days => p_days * 2)
          and pf.views_per_sub is not null and pf.view_count >= 1000 and not pf.is_own
        order by pf.views_per_sub desc limit 10) t), '[]'::jsonb),
    'fast_movers_48h', coalesce((select jsonb_agg(to_jsonb(t)) from (
        select vv.title, vv.url, vv.views_per_hour, vv.growth_pct, vv.views_now, vv.views_per_sub
        from video_velocity(48, null, 1000, 60) vv join scope s on s.id = vv.video_id
        order by vv.views_per_hour desc nulls last limit 8) t), '[]'::jsonb),
    'what_works', jsonb_build_object(
        'hook_type', coalesce((select jsonb_agg(to_jsonb(t)) from niche_creative_performance(p_niche_id, 'hook_type') t), '[]'::jsonb),
        'tone',      coalesce((select jsonb_agg(to_jsonb(t)) from niche_creative_performance(p_niche_id, 'tone') t), '[]'::jsonb),
        'format',    coalesce((select jsonb_agg(to_jsonb(t)) from niche_creative_performance(p_niche_id, 'format') t), '[]'::jsonb),
        'duration',  coalesce((select jsonb_agg(to_jsonb(t)) from creative_performance('duration_bucket', null, 60, 24, 3, 2) t), '[]'::jsonb)),
    'visual_what_works', jsonb_build_object(
        'format',       coalesce((select jsonb_agg(to_jsonb(t)) from niche_visual_performance(p_niche_id, 'format') t), '[]'::jsonb),
        'pacing',       coalesce((select jsonb_agg(to_jsonb(t)) from niche_visual_performance(p_niche_id, 'pacing') t), '[]'::jsonb),
        'text_overlay', coalesce((select jsonb_agg(to_jsonb(t)) from niche_visual_performance(p_niche_id, 'has_text_overlay') t), '[]'::jsonb),
        'audio_style',  coalesce((select jsonb_agg(to_jsonb(t)) from niche_visual_performance(p_niche_id, 'audio_style') t), '[]'::jsonb)),
    'own_results', coalesce((select jsonb_agg(to_jsonb(t)) from (
        select pf.platform, pf.title, pf.view_count, pf.engagement_rate, pf.views_per_sub, pf.age_hours, a.hook_type, a.topic
        from v_video_perf pf left join creative_analysis a on a.video_id = pf.video_id
        where pf.is_own and pf.published_at >= now() - interval '30 days'
        order by pf.published_at desc limit 10) t), '[]'::jsonb)
  )
$$;

-- ---------------------------------------------------------------------
-- 10. Security
-- ---------------------------------------------------------------------
do $$
declare f regprocedure;
begin
  for f in
    select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = any (array[
      'log_social_usage','social_videos_to_track','plan_social_jobs','social_cost_forecast','social_video_rows',
      'ingest_social_videos','videos_needing_visual','ingest_visual_analysis','niche_visual_performance'])
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
  -- default privileges cover new tables; grant explicitly in case this runs on a project without them
  execute 'grant select, insert, update, delete on public.niche_sources, public.visual_analysis to service_role';
  execute 'grant select on public.v_video_status to service_role';
end $$;
