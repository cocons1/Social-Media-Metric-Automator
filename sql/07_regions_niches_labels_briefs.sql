-- =====================================================================
--  07: regions, dynamic niches, budget guards, creative labels, weekly briefs
--  Run after 01, 04, 06 (idempotent).
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Settings (tunable without touching code)
-- ---------------------------------------------------------------------
create table if not exists settings (
  key        text primary key,
  value      jsonb not null,
  note       text,
  updated_at timestamptz not null default now()
);
insert into settings (key, value, note) values
  ('apify_monthly_budget_usd',   '4.8', 'No Apify run is started if the estimated monthly spend would exceed this (Apify free plan = $5)'),
  ('tiktok_video_max_results',   '25',  'Explore videos fetched per TikTok video run'),
  ('tiktok_hashtag_period_days', '7',   'Creative Center window: 7, 30 or 90'),
  ('youtube_searches_per_run',   '12',  'Each niche keyword search costs 100 YouTube quota units; the job runs 4x/day (free quota 10,000/day)'),
  ('youtube_search_window_days', '7',   'Niche searches only look at videos published within this many days'),
  ('label_batch_size',           '10',  'Videos labelled per Gemini request'),
  ('label_max_per_run',          '150', 'Max videos labelled per job run')
on conflict (key) do nothing;

-- ---------------------------------------------------------------------
-- 2. Regions: which countries each source covers (add rows to broaden)
-- ---------------------------------------------------------------------
create table if not exists regions (
  code                       text primary key,          -- ISO 3166-1 alpha-2, e.g. 'MX'
  name                       text,
  active                     boolean not null default true,
  youtube                    boolean not null default true,    -- YouTube most-popular chart + niche searches
  trends                     boolean not null default true,    -- Google Trends "trending now" (free)
  tiktok                     boolean not null default false,   -- costs Apify credit, so opt-in
  tiktok_hashtags_every_days int not null default 1,
  tiktok_videos_every_days   int not null default 3,
  added_at                   timestamptz not null default now()
);
insert into regions (code, name, active, youtube, trends, tiktok) values
  ('MX', 'Mexico',        true, true, true, true),
  ('US', 'United States', true, true, true, false),
  ('ES', 'Spain',         true, true, true, false),
  ('AR', 'Argentina',     true, true, true, false),
  ('CO', 'Colombia',      true, true, true, false)
on conflict (code) do nothing;

-- ---------------------------------------------------------------------
-- 3. Niches: add/edit rows any time; everything adapts on the next run
-- ---------------------------------------------------------------------
create table if not exists niches (
  id                bigint generated always as identity primary key,
  slug              text not null unique,
  name              text not null,
  description       text,
  active            boolean not null default true,
  languages         text[] not null default '{es}',    -- first one is used for search + hook language
  regions           text[],                            -- null = every active YouTube region
  keywords          text[] not null default '{}',      -- YouTube search terms AND text matching
  hashtags          text[] not null default '{}',      -- extra tags to match (without #)
  tiktok_industries text[] not null default '{}',      -- Creative Center industry names, e.g. 'Beauty & Personal Care'
  youtube_duration  text not null default 'short' check (youtube_duration in ('short','medium','long','any')),
  created_at        timestamptz not null default now()
);

create table if not exists video_niches (
  video_id     bigint not null references videos(id) on delete cascade,
  niche_id     bigint not null references niches(id) on delete cascade,
  matched_term text,
  source       text,
  primary key (video_id, niche_id)
);
create index if not exists video_niches_niche_idx on video_niches (niche_id);

create table if not exists hashtag_niches (
  hashtag_id bigint not null references hashtags(id) on delete cascade,
  niche_id   bigint not null references niches(id) on delete cascade,
  matched_by text,
  primary key (hashtag_id, niche_id)
);

create table if not exists search_log (
  kind        text not null,
  niche_id    bigint not null references niches(id) on delete cascade,
  keyword     text not null,
  region      text not null,
  last_run_at timestamptz not null default now(),
  results     int,
  primary key (kind, niche_id, keyword, region)
);

create table if not exists apify_usage (
  id           bigint generated always as identity primary key,
  ran_at       timestamptz not null default now(),
  region       text,
  kind         text not null check (kind in ('hashtag','video')),
  rows         int,
  est_cost_usd numeric(8,4)
);

create table if not exists briefs (
  id           bigint generated always as identity primary key,
  niche_id     bigint references niches(id) on delete set null,
  region       text,
  period_start date,
  period_end   date,
  model        text,
  body_md      text not null,
  evidence     jsonb,
  created_at   timestamptz not null default now()
);
create index if not exists briefs_created_idx on briefs (created_at desc);

-- ---------------------------------------------------------------------
-- 4. Config + planning (called by the scheduled jobs)
-- ---------------------------------------------------------------------
create or replace function get_tracking_config()
returns jsonb
language sql stable
set search_path = public, extensions
as $$
  select jsonb_build_object(
    'regions',  coalesce((select jsonb_agg(to_jsonb(r) order by r.code) from regions r where r.active), '[]'::jsonb),
    'niches',   coalesce((select jsonb_agg(to_jsonb(n) order by n.id)   from niches  n where n.active), '[]'::jsonb),
    'settings', coalesce((select jsonb_object_agg(s.key, s.value) from settings s), '{}'::jsonb))
$$;

-- Least-recently-searched niche keyword/region combinations first, so every combo gets refreshed in rotation.
create or replace function plan_youtube_searches(p_limit int default 12)
returns table (niche_id bigint, niche_slug text, keyword text, region text, duration text, language text, window_days int)
language sql stable
set search_path = public, extensions
as $$
  select c.nid, c.slug, c.kw, c.rcode, c.dur, c.lang,
         coalesce((select (s.value #>> '{}')::int from settings s where s.key = 'youtube_search_window_days'), 7)
  from (
    select n.id as nid, n.slug, k.kw, r.code as rcode, n.youtube_duration as dur,
           coalesce(n.languages[1], 'es') as lang
    from niches n
    cross join lateral unnest(n.keywords) as k(kw)
    join regions r on r.active and r.youtube and (n.regions is null or r.code = any (n.regions))
    where n.active and length(btrim(k.kw)) > 0
  ) c
  left join search_log l
         on l.kind = 'youtube' and l.niche_id = c.nid and l.keyword = c.kw and l.region = c.rcode
  order by l.last_run_at asc nulls first, c.nid, c.kw, c.rcode
  limit p_limit
$$;

create or replace function record_youtube_searches(payload jsonb)
returns jsonb
language plpgsql
set search_path = public, extensions
as $$
declare n_s int := 0; n_l int := 0;
begin
  with ins as (
    insert into search_log (kind, niche_id, keyword, region, last_run_at, results)
    select 'youtube', q.niche_id, q.keyword, q.region, now(), q.results
    from jsonb_to_recordset(coalesce(payload->'searches', '[]'::jsonb)) as q(niche_id bigint, keyword text, region text, results int)
    on conflict (kind, niche_id, keyword, region) do update set last_run_at = now(), results = excluded.results
    returning 1
  ) select count(*) into n_s from ins;

  with ins as (
    insert into video_niches (video_id, niche_id, matched_term, source)
    select distinct on (v.id, q.niche_id) v.id, q.niche_id, q.term, 'youtube_search'
    from jsonb_to_recordset(coalesce(payload->'links', '[]'::jsonb)) as q(platform_video_id text, niche_id bigint, term text)
    join videos v on v.platform = 'youtube' and v.platform_video_id = q.platform_video_id
    on conflict do nothing
    returning 1
  ) select count(*) into n_l from ins;

  return jsonb_build_object('searches_logged', n_s, 'video_links', n_l);
end $$;

-- Estimated Apify cost per run, logged so the budget guard can add it up.
create or replace function log_apify_usage(p_region text, p_kind text, p_rows int)
returns numeric
language plpgsql
set search_path = public, extensions
as $$
declare c numeric;
begin
  c := case p_kind when 'hashtag' then 0.002 * coalesce(p_rows, 0)
                   else 0.05 + 0.0062 * coalesce(p_rows, 0) end;
  insert into apify_usage (region, kind, rows, est_cost_usd) values (p_region, p_kind, p_rows, c);
  return c;
end $$;

-- Which TikTok jobs are due AND affordable this month?  p_force ignores the cadence (never the budget).
create or replace function plan_tiktok_jobs(p_force boolean default false)
returns table (region text, kind text, est_cost numeric, max_results int, period_days int)
language sql stable
set search_path = public, extensions
as $$
  with cfg as (
    select coalesce((select (s.value #>> '{}')::numeric from settings s where s.key = 'apify_monthly_budget_usd'), 4.8) as budget,
           coalesce((select (s.value #>> '{}')::int     from settings s where s.key = 'tiktok_video_max_results'), 25) as vmax,
           coalesce((select (s.value #>> '{}')::int     from settings s where s.key = 'tiktok_hashtag_period_days'), 7) as per
  ), spent as (
    select coalesce(sum(u.est_cost_usd), 0) as amt from apify_usage u where u.ran_at >= date_trunc('month', now())
  ), cand as (
    select r.code as rcode, 'hashtag'::text as rkind, (0.002 * 45)::numeric as cost, 100 as mr, 0 as prio,
           (select max(u.ran_at) from apify_usage u where u.region = r.code and u.kind = 'hashtag') as last_run,
           r.tiktok_hashtags_every_days as every
    from regions r where r.active and r.tiktok
    union all
    select r.code, 'video', (0.05 + 0.0062 * c.vmax)::numeric, c.vmax, 1,
           (select max(u.ran_at) from apify_usage u where u.region = r.code and u.kind = 'video'),
           r.tiktok_videos_every_days
    from regions r cross join cfg c where r.active and r.tiktok
  ), due as (
    select * from cand
    where p_force or last_run is null or last_run <= now() - make_interval(hours => every * 24 - 3)
  ), ranked as (
    select d.*, sum(d.cost) over (order by d.prio, d.last_run nulls first, d.rcode) as cum from due d
  )
  select k.rcode, k.rkind, k.cost, k.mr, (select per from cfg)
  from ranked k cross join spent s cross join cfg c
  where k.cum + s.amt <= c.budget
  order by k.prio, k.last_run nulls first, k.rcode
$$;

-- "What will this cost per month?" - ask this before adding TikTok regions.
create or replace function tiktok_cost_forecast()
returns table (tiktok_regions int, est_monthly_usd numeric, budget_usd numeric, spent_this_month_usd numeric)
language sql stable
set search_path = public, extensions
as $$
  select count(*)::int,
         round(coalesce(sum( (30.0 / r.tiktok_hashtags_every_days) * 0.09
                           + (30.0 / r.tiktok_videos_every_days) * (0.05 + 0.0062 *
                               coalesce((select (s.value #>> '{}')::int from settings s where s.key = 'tiktok_video_max_results'), 25)) ), 0), 2),
         coalesce((select (s.value #>> '{}')::numeric from settings s where s.key = 'apify_monthly_budget_usd'), 4.8),
         coalesce((select round(sum(u.est_cost_usd), 2) from apify_usage u where u.ran_at >= date_trunc('month', now())), 0)
  from regions r where r.active and r.tiktok
$$;

-- ---------------------------------------------------------------------
-- 5. Niche tagging (retroactive: adding a niche tags old data too)
-- ---------------------------------------------------------------------
create or replace function refresh_niche_links(p_days int default 60)
returns jsonb
language plpgsql
set search_path = public, extensions
as $$
declare n_v int := 0; n_h int := 0;
begin
  with terms as (
    select n.id as niche_id, lower(ltrim(btrim(t.term), '#')) as term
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
    join rx on lower(coalesce(v.title, '') || ' ' || coalesce(v.description, '')) ~ rx.pat
            or rx.term = any (v.hashtags)
    where v.first_seen_at >= now() - make_interval(days => p_days)
    on conflict do nothing
    returning 1
  ) select count(*) into n_v from ins;

  with terms as (
    select n.id as niche_id, lower(ltrim(btrim(t.term), '#')) as term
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
    from terms t join hashtags h on h.platform = 'tiktok' and position(t.term in h.tag) > 0
  ), ins as (
    insert into hashtag_niches (hashtag_id, niche_id, matched_by)
    select distinct on (m.hid, m.nid) m.hid, m.nid, m.why from m
    on conflict do nothing
    returning 1
  ) select count(*) into n_h from ins;

  return jsonb_build_object('new_video_links', n_v, 'new_hashtag_links', n_h);
end $$;

-- ---------------------------------------------------------------------
-- 6. Creative labels (written by the Gemini labelling job)
-- ---------------------------------------------------------------------
create or replace function videos_needing_labels(p_limit int default 150)
returns table (video_id bigint, platform text, title text, caption text, hook text,
               duration_s int, hashtags text[], view_count bigint, views_per_sub numeric)
language sql stable
set search_path = public, extensions
as $$
  select v.id, v.platform, v.title, left(v.description, 300),
         (select c.text from content_chunks c where c.video_id = v.id and c.source_type = 'hook' order by c.id limit 1),
         v.duration_s, v.hashtags[1:8], v.last_view_count, pf.views_per_sub
  from videos v
  left join v_video_perf pf on pf.video_id = v.id
  where v.title is not null
    and not exists (select 1 from creative_analysis a where a.video_id = v.id)
  order by exists (select 1 from video_niches vn where vn.video_id = v.id) desc, v.first_seen_at desc
  limit p_limit
$$;

create or replace function ingest_creative_labels(payload jsonb)
returns jsonb
language plpgsql
set search_path = public, extensions
as $$
declare n int := 0;
begin
  with x as (
    select * from jsonb_to_recordset(coalesce(payload->'items', '[]'::jsonb)) as q(
      video_id bigint, hook_text text, hook_type text, format text, topic text, tone text,
      cta_type text, language text, confidence numeric)
  ), ins as (
    insert into creative_analysis (video_id, hook_text, hook_type, format, topic, tone, cta_type, labels, model, labeled_at)
    select x.video_id,
           left(x.hook_text, 300),
           case when x.hook_type = any (array['question','bold_claim','story','pov','listicle','curiosity_gap','tutorial_promise',
                  'before_after','challenge','relatable','direct_address','news_update','none_or_music']) then x.hook_type else 'other' end,
           case when x.format = any (array['tutorial','list_tips','story_time','review_recommendation','comedy_skit',
                  'reaction_commentary','vlog_day_in_life','news_info','music_lyrics','trailer_clip','product_demo','challenge_trend']) then x.format else 'other' end,
           left(lower(x.topic), 80),
           case when x.tone = any (array['funny','educational','emotional','inspirational','urgent','informative','provocative','relaxed']) then x.tone else 'other' end,
           case when x.cta_type = any (array['follow','comment','link_or_buy','share_save','watch_next','none']) then x.cta_type else 'none' end,
           jsonb_build_object('language', x.language, 'confidence', x.confidence, 'basis', 'text_metadata'),
           coalesce(payload->>'model', 'gemini'),
           now()
    from x join videos v on v.id = x.video_id
    on conflict (video_id) where video_id is not null do update set
      hook_text = excluded.hook_text, hook_type = excluded.hook_type, format = excluded.format,
      topic = excluded.topic, tone = excluded.tone, cta_type = excluded.cta_type,
      labels = excluded.labels, model = excluded.model, labeled_at = now()
    returning 1
  ) select count(*) into n from ins;

  insert into ingestion_runs (workflow, source, rows_affected)
  values ('creative_labels', payload->>'model', jsonb_build_object('labelled', n));
  return jsonb_build_object('labelled', n);
end $$;

-- Which hooks / tones / formats work inside ONE niche?  (dimension: hook_type | tone | format | topic | cta_type)
create or replace function niche_creative_performance(
  p_niche_id bigint, p_dimension text default 'hook_type',
  p_since_days int default 60, p_min_n int default 3, p_outlier_ratio numeric default 2
)
returns table (label text, n_videos bigint, median_views_per_sub numeric, median_engagement_rate numeric, pct_outliers numeric)
language sql stable
set search_path = public, extensions
as $$
  select x.label, count(*),
         round((percentile_cont(0.5) within group (order by x.vps))::numeric, 3),
         round((percentile_cont(0.5) within group (order by x.er))::numeric, 5),
         round(100.0 * count(*) filter (where x.vps >= p_outlier_ratio) / count(*), 1)
  from (
    select case p_dimension when 'hook_type' then a.hook_type when 'tone' then a.tone when 'format' then a.format
                            when 'topic' then a.topic when 'cta_type' then a.cta_type end as label,
           pf.views_per_sub as vps, pf.engagement_rate as er
    from creative_analysis a
    join v_video_perf pf on pf.video_id = a.video_id
    where pf.views_per_sub is not null and pf.age_hours >= 24
      and pf.published_at >= now() - make_interval(days => p_since_days)
      and (p_niche_id is null or exists (select 1 from video_niches vn where vn.video_id = a.video_id and vn.niche_id = p_niche_id))
  ) x
  where x.label is not null
  group by x.label
  having count(*) >= p_min_n
  order by 3 desc
$$;

-- ---------------------------------------------------------------------
-- 7. Weekly brief: evidence pack + storage
-- ---------------------------------------------------------------------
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
    'own_results', coalesce((select jsonb_agg(to_jsonb(t)) from (
        select pf.platform, pf.title, pf.view_count, pf.engagement_rate, pf.views_per_sub, pf.age_hours, a.hook_type, a.topic
        from v_video_perf pf left join creative_analysis a on a.video_id = pf.video_id
        where pf.is_own and pf.published_at >= now() - interval '30 days'
        order by pf.published_at desc limit 10) t), '[]'::jsonb)
  )
$$;

create or replace function save_brief(p_niche_id bigint, p_region text, p_model text, p_body text, p_evidence jsonb)
returns bigint
language plpgsql
set search_path = public, extensions
as $$
declare new_id bigint;
begin
  insert into briefs (niche_id, region, period_start, period_end, model, body_md, evidence)
  values (p_niche_id, p_region, current_date - 7, current_date, p_model, p_body, p_evidence)
  returning id into new_id;
  return new_id;
end $$;

-- Niches (or one general brief when no niche exists yet) that have no brief in the last p_days days.
create or replace function niches_needing_brief(p_days int default 6)
returns table (niche_id bigint, slug text, name text, region text, language text)
language sql stable
set search_path = public, extensions
as $$
  select n.id, n.slug, n.name,
         coalesce(n.regions[1], (select r.code from regions r where r.active order by (r.code = 'MX') desc, r.code limit 1), 'MX'),
         coalesce(n.languages[1], 'es')
  from niches n
  where n.active
    and not exists (select 1 from briefs b where b.niche_id = n.id and b.created_at >= now() - make_interval(days => p_days))
  union all
  select null::bigint, 'general', 'General market',
         coalesce((select r.code from regions r where r.active order by (r.code = 'MX') desc, r.code limit 1), 'MX'), 'es'
  where not exists (select 1 from niches where active)
    and not exists (select 1 from briefs b where b.niche_id is null and b.created_at >= now() - make_interval(days => p_days))
$$;

-- ---------------------------------------------------------------------
-- 8. Security
-- ---------------------------------------------------------------------
do $$
declare t text; f regprocedure;
begin
  for t in select unnest(array['settings','regions','niches','video_niches','hashtag_niches','search_log','apify_usage','briefs']) loop
    execute format('alter table public.%I enable row level security', t);
  end loop;
  for f in
    select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = any (array[
      'get_tracking_config','plan_youtube_searches','record_youtube_searches','log_apify_usage','plan_tiktok_jobs',
      'tiktok_cost_forecast','refresh_niche_links','videos_needing_labels','ingest_creative_labels',
      'niche_creative_performance','brief_evidence','save_brief','niches_needing_brief'])
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;
