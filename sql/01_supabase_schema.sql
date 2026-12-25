-- =====================================================================
--  Social trend intelligence : Supabase schema v1
--  Run once in the Supabase SQL editor (safe to re-run: idempotent).
--  Embedding dimension assumed: 1536 (OpenAI text-embedding-3-small).
--  If you pick a different embedding model, change vector(1536) below.
-- =====================================================================

create schema if not exists extensions;
create extension if not exists vector with schema extensions;

-- ---------------------------------------------------------------------
-- 0. Housekeeping
-- ---------------------------------------------------------------------
create table if not exists ingestion_runs (
  id            bigint generated always as identity primary key,
  workflow      text        not null,
  source        text,
  started_at    timestamptz not null default now(),
  status        text        not null default 'ok',
  rows_affected jsonb,
  error         text
);

-- ---------------------------------------------------------------------
-- 1. Entities
-- ---------------------------------------------------------------------
create table if not exists channels (
  id                       bigint generated always as identity primary key,
  platform                 text not null check (platform in ('youtube','tiktok','instagram','facebook')),
  platform_channel_id      text not null,
  handle                   text,
  title                    text,
  country                  text,
  is_own                   boolean not null default false,   -- true for your own brand accounts (Metricool)
  subscriber_count         bigint,                           -- latest known (kept when hidden)
  hidden_subscriber_count  boolean not null default false,
  video_count              bigint,
  total_view_count         bigint,
  first_seen_at            timestamptz not null default now(),
  updated_at               timestamptz not null default now(),
  unique (platform, platform_channel_id)
);

create table if not exists channel_snapshots (
  channel_id       bigint not null references channels(id) on delete cascade,
  captured_at      timestamptz not null,
  subscriber_count bigint,
  video_count      bigint,
  view_count       bigint,
  primary key (channel_id, captured_at)
);

create table if not exists audios (
  id                 bigint generated always as identity primary key,
  platform           text not null check (platform in ('youtube','tiktok','instagram','facebook')),
  platform_audio_id  text not null,
  title              text,
  artist             text,
  is_original_sound  boolean,
  is_commercial      boolean,
  duration_s         int,
  cover_url          text,
  url                text,
  first_seen_at      timestamptz not null default now(),
  last_seen_at       timestamptz not null default now(),
  unique (platform, platform_audio_id)
);

create table if not exists hashtags (
  id             bigint generated always as identity primary key,
  platform       text not null check (platform in ('youtube','tiktok','instagram','facebook')),
  tag            text not null,                -- lowercase, without '#'
  industry       text,
  first_seen_at  timestamptz not null default now(),
  unique (platform, tag)
);

create table if not exists videos (
  id                  bigint generated always as identity primary key,
  platform            text not null check (platform in ('youtube','tiktok','instagram','facebook')),
  platform_video_id   text not null,
  channel_id          bigint references channels(id) on delete set null,
  audio_id            bigint references audios(id)   on delete set null,
  url                 text,
  title               text,
  description         text,
  published_at        timestamptz,
  duration_s          int,
  -- YouTube Shorts can be up to 3 min; this is a heuristic, not an official flag.
  is_short_form       boolean generated always as (duration_s is not null and duration_s <= 180) stored,
  language            text,
  category_id         text,
  category_name       text,
  hashtags            text[] not null default '{}',
  tags                text[] not null default '{}',
  thumbnail_url       text,
  first_seen_region   text,
  is_own              boolean not null default false,
  -- denormalised "latest" stats, maintained by trigger on video_snapshots (keeps queries fast)
  last_view_count     bigint,
  last_like_count     bigint,
  last_comment_count  bigint,
  last_share_count    bigint,
  last_save_count     bigint,
  last_snapshot_at    timestamptz,
  first_seen_at       timestamptz not null default now(),
  last_seen_at        timestamptz not null default now(),
  extra               jsonb not null default '{}',
  unique (platform, platform_video_id)
);
create index if not exists videos_published_idx on videos (published_at desc);
create index if not exists videos_channel_idx   on videos (channel_id);
create index if not exists videos_audio_idx     on videos (audio_id);
create index if not exists videos_hashtags_gin  on videos using gin (hashtags);
create index if not exists videos_first_seen_idx on videos (first_seen_at desc);

create table if not exists search_terms (
  id               bigint generated always as identity primary key,
  term             text not null,
  normalized_term  text not null unique,
  first_seen_at    timestamptz not null default now(),
  last_seen_at     timestamptz not null default now()
);

create table if not exists ads (
  id               bigint generated always as identity primary key,
  platform         text not null default 'meta',
  platform_ad_id   text not null,
  page_id          text,
  advertiser_name  text,
  country          text,
  body             text,
  title            text,
  cta_type         text,
  link_url         text,
  media_type       text,                       -- video / image / carousel
  start_date       date,
  end_date         date,
  is_active        boolean,
  first_seen_at    timestamptz not null default now(),
  last_seen_at     timestamptz not null default now(),
  extra            jsonb not null default '{}',
  unique (platform, platform_ad_id)
);

-- ---------------------------------------------------------------------
-- 2. Time-series snapshots (one row per item per poll = growth curves)
-- ---------------------------------------------------------------------
create table if not exists video_snapshots (
  video_id          bigint not null references videos(id) on delete cascade,
  captured_at       timestamptz not null,
  source            text   not null,           -- yt_most_popular | yt_tracked | metricool | apify_tiktok ...
  region            text   not null default 'ALL',
  chart_rank        int,                       -- position in a regional chart, if any
  view_count        bigint,
  like_count        bigint,
  comment_count     bigint,
  share_count       bigint,
  save_count        bigint,
  -- richer metrics, mostly from Metricool (your own content)
  reach             bigint,
  impressions       bigint,
  avg_watch_time_s  numeric,
  avg_view_pct      numeric,                   -- average % of video watched
  completion_rate   numeric,
  follows_gained    int,
  extra             jsonb not null default '{}',
  primary key (video_id, captured_at, source, region)
);
create index if not exists video_snapshots_time_idx on video_snapshots (captured_at desc);
create index if not exists video_snapshots_region_idx on video_snapshots (region, captured_at desc);

create table if not exists audio_snapshots (
  audio_id      bigint not null references audios(id) on delete cascade,
  captured_at   timestamptz not null,
  country       text not null default 'ALL',
  period_days   int  not null default 7,       -- Creative Center windows: 7 / 30 / 120
  rank          int,
  rank_change   int,
  usage_count   bigint,                        -- number of videos using the sound
  view_count    bigint,
  extra         jsonb not null default '{}',
  primary key (audio_id, captured_at, country, period_days)
);
create index if not exists audio_snapshots_idx on audio_snapshots (country, period_days, captured_at desc);

create table if not exists hashtag_snapshots (
  hashtag_id    bigint not null references hashtags(id) on delete cascade,
  captured_at   timestamptz not null,
  country       text not null default 'ALL',
  period_days   int  not null default 7,
  rank          int,
  rank_change   int,
  post_count    bigint,
  view_count    bigint,
  extra         jsonb not null default '{}',
  primary key (hashtag_id, captured_at, country, period_days)
);
create index if not exists hashtag_snapshots_idx on hashtag_snapshots (country, period_days, captured_at desc);

create table if not exists search_term_snapshots (
  term_id              bigint not null references search_terms(id) on delete cascade,
  captured_at          timestamptz not null,
  geo                  text not null,
  source               text not null default 'google_trends_rss',
  rank                 int,                    -- position in the feed (most recent first), NOT a popularity rank
  approx_traffic_text  text,                   -- e.g. '200+', '50K+'  (a floor, not a count)
  approx_traffic       bigint,
  started_at           timestamptz,
  news                 jsonb not null default '[]',
  picture_url          text,
  primary key (term_id, captured_at, geo, source)
);
create index if not exists search_term_snapshots_idx on search_term_snapshots (geo, captured_at desc);

-- for later (SerpApi / official Trends API): interest-over-time series
create table if not exists search_interest (
  term_id   bigint not null references search_terms(id) on delete cascade,
  geo       text   not null,
  date      date   not null,
  value     numeric not null,
  source    text   not null default 'serpapi',
  primary key (term_id, geo, date, source)
);

-- ---------------------------------------------------------------------
-- 3. Creative understanding (LLM-labelled) : which approaches work?
-- ---------------------------------------------------------------------
create table if not exists creative_analysis (
  id                  bigint generated always as identity primary key,
  video_id            bigint references videos(id) on delete cascade,
  ad_id               bigint references ads(id)    on delete cascade,
  hook_text           text,
  hook_type           text,   -- question | bold_claim | story | pov | listicle | shock | tutorial | before_after | challenge | other
  format              text,   -- talking_head | skit | voiceover_broll | screen_recording | ugc_review | dance | text_only | other
  topic               text,
  tone                text,   -- funny | educational | emotional | urgent | inspirational ...
  cta_type            text,   -- follow | comment | link | buy | none ...
  pacing              text,   -- slow | medium | fast
  has_text_overlay    boolean,
  uses_trending_audio boolean,
  labels              jsonb not null default '{}',
  model               text,
  labeled_at          timestamptz not null default now(),
  check (video_id is not null or ad_id is not null)
);
create unique index if not exists creative_analysis_video_uq on creative_analysis (video_id) where video_id is not null;
create unique index if not exists creative_analysis_ad_uq    on creative_analysis (ad_id)    where ad_id    is not null;

-- ---------------------------------------------------------------------
-- 4. Unstructured text + embeddings (semantic + keyword search)
-- ---------------------------------------------------------------------
create table if not exists content_chunks (
  id               bigint generated always as identity primary key,
  source_type      text not null check (source_type in
                     ('transcript','caption','title','description','ad_copy','hook','trend','comment')),
  video_id         bigint references videos(id)       on delete cascade,
  ad_id            bigint references ads(id)          on delete cascade,
  search_term_id   bigint references search_terms(id) on delete cascade,
  chunk_index      int  not null default 0,
  text             text not null,
  language         text,
  content_hash     text not null unique,              -- dedupe: embed each distinct text once
  embedding        vector(1536),                      -- filled by a separate n8n job
  embedding_model  text,
  fts              tsvector generated always as (to_tsvector('spanish'::regconfig, text)) stored,
  created_at       timestamptz not null default now(),
  check (video_id is not null or ad_id is not null or search_term_id is not null)
);
create index if not exists content_chunks_fts_idx     on content_chunks using gin (fts);
create index if not exists content_chunks_video_idx   on content_chunks (video_id);
create index if not exists content_chunks_pending_idx on content_chunks (id) where embedding is null;
create index if not exists content_chunks_hnsw_idx    on content_chunks using hnsw (embedding vector_cosine_ops);

-- ---------------------------------------------------------------------
-- 5. Trigger: keep videos.last_* in sync with the newest snapshot
-- ---------------------------------------------------------------------
create or replace function trg_video_snapshot_latest()
returns trigger language plpgsql
set search_path = public, extensions
as $$
begin
  if new.view_count is not null then
    update videos set
      last_view_count    = new.view_count,
      last_like_count    = coalesce(new.like_count,    last_like_count),
      last_comment_count = coalesce(new.comment_count, last_comment_count),
      last_share_count   = coalesce(new.share_count,   last_share_count),
      last_save_count    = coalesce(new.save_count,    last_save_count),
      last_snapshot_at   = new.captured_at,
      last_seen_at       = now()
    where id = new.video_id
      and (last_snapshot_at is null or new.captured_at >= last_snapshot_at);
  end if;
  return null;
end $$;

drop trigger if exists video_snapshot_latest on video_snapshots;
create trigger video_snapshot_latest
  after insert on video_snapshots
  for each row execute function trg_video_snapshot_latest();

-- ---------------------------------------------------------------------
-- 6. Views (derived virality metrics)
-- ---------------------------------------------------------------------
-- views_per_sub   : "outlier ratio". >1 means the video reached more people than the channel has subscribers.
-- engagement_rate : (likes + comments + shares + saves) / views
create or replace view v_video_perf with (security_invoker = true) as
select
  v.id                                            as video_id,
  v.platform,
  v.platform_video_id,
  v.url,
  v.title,
  v.published_at,
  v.duration_s,
  v.is_short_form,
  v.language,
  v.hashtags,
  v.is_own,
  c.title                                         as channel_title,
  c.subscriber_count,
  v.last_snapshot_at,
  v.last_view_count                               as view_count,
  v.last_like_count                               as like_count,
  v.last_comment_count                            as comment_count,
  v.last_share_count                              as share_count,
  v.last_save_count                               as save_count,
  round((coalesce(v.last_like_count,0) + coalesce(v.last_comment_count,0)
       + coalesce(v.last_share_count,0) + coalesce(v.last_save_count,0))::numeric
       / nullif(v.last_view_count,0), 5)          as engagement_rate,
  round(v.last_view_count::numeric / nullif(c.subscriber_count,0), 3) as views_per_sub,
  round((extract(epoch from (v.last_snapshot_at - v.published_at)) / 3600)::numeric, 1) as age_hours,
  round((v.last_view_count / greatest(extract(epoch from (v.last_snapshot_at - v.published_at)) / 3600, 1))::numeric, 1)
                                                  as avg_views_per_hour
from videos v
left join channels c on c.id = v.channel_id
where v.last_view_count is not null;

-- How long ads have been running is the best public proxy for "this ad works".
create or replace view v_ad_longevity with (security_invoker = true) as
select
  a.id as ad_id, a.platform, a.advertiser_name, a.country, a.media_type, a.cta_type,
  a.start_date, a.end_date, a.is_active, a.link_url, left(a.body, 300) as body_excerpt,
  (coalesce(a.end_date, a.last_seen_at::date) - a.start_date) as days_running
from ads a
where a.start_date is not null;

-- ---------------------------------------------------------------------
-- 7. Analytics functions the agent can call (read-only SQL)
-- ---------------------------------------------------------------------

-- "Which videos are growing fastest right now?"
create or replace function video_velocity(
  p_window_hours int    default 24,
  p_region       text   default null,     -- e.g. 'MX' : only videos seen on that regional chart
  p_min_views    bigint default 0,
  p_limit        int    default 50
)
returns table (
  video_id bigint, platform text, title text, url text, channel_title text,
  subscriber_count bigint, published_at timestamptz, age_hours numeric,
  views_now bigint, views_before bigint, views_gained bigint, hours_elapsed numeric,
  views_per_hour numeric, growth_pct numeric, views_per_sub numeric, engagement_rate numeric
)
language sql stable
set search_path = public, extensions
as $$
  select
    v.id, v.platform, v.title, v.url, c.title, c.subscriber_count, v.published_at,
    round((extract(epoch from (v.last_snapshot_at - v.published_at)) / 3600)::numeric, 1),
    v.last_view_count, p.view_count, v.last_view_count - p.view_count,
    round((extract(epoch from (v.last_snapshot_at - p.captured_at)) / 3600)::numeric, 2),
    round(((v.last_view_count - p.view_count)
           / nullif(extract(epoch from (v.last_snapshot_at - p.captured_at)) / 3600, 0))::numeric, 1),
    round((100.0 * (v.last_view_count - p.view_count) / nullif(p.view_count, 0))::numeric, 2),
    round(v.last_view_count::numeric / nullif(c.subscriber_count, 0), 3),
    round((coalesce(v.last_like_count,0) + coalesce(v.last_comment_count,0)
         + coalesce(v.last_share_count,0) + coalesce(v.last_save_count,0))::numeric
         / nullif(v.last_view_count, 0), 5)
  from videos v
  left join channels c on c.id = v.channel_id
  join lateral (
    select s.captured_at, s.view_count
    from video_snapshots s
    where s.video_id = v.id
      and s.view_count is not null
      and s.captured_at <= v.last_snapshot_at - interval '1 hour'
    order by abs(extract(epoch from (s.captured_at - (v.last_snapshot_at - make_interval(hours => p_window_hours)))))
    limit 1
  ) p on true
  where v.last_snapshot_at >= now() - make_interval(hours => p_window_hours)
    and v.last_view_count >= p_min_views
    and (p_region is null or exists (
          select 1 from video_snapshots r
          where r.video_id = v.id and r.region = p_region
            and r.captured_at >= now() - make_interval(hours => p_window_hours * 2)))
  order by 13 desc nulls last
  limit p_limit
$$;

-- "Which recent videos massively over-performed their channel size?"
create or replace function top_outliers(
  p_days       int     default 7,
  p_platform   text    default null,
  p_min_views  bigint  default 10000,
  p_limit      int     default 30
)
returns table (
  video_id bigint, title text, url text, channel_title text, subscriber_count bigint,
  view_count bigint, views_per_sub numeric, engagement_rate numeric, age_hours numeric,
  duration_s int, hashtags text[]
)
language sql stable
set search_path = public, extensions
as $$
  select pf.video_id, pf.title, pf.url, pf.channel_title, pf.subscriber_count,
         pf.view_count, pf.views_per_sub, pf.engagement_rate, pf.age_hours,
         pf.duration_s, pf.hashtags
  from v_video_perf pf
  where pf.published_at >= now() - make_interval(days => p_days)
    and pf.views_per_sub is not null
    and pf.view_count >= p_min_views
    and (p_platform is null or pf.platform = p_platform)
  order by pf.views_per_sub desc
  limit p_limit
$$;

-- "What audio grew fastest in <country> over the last N hours?"
create or replace function audio_momentum(
  p_country      text default 'MX',
  p_period_days  int  default 7,
  p_window_hours int  default 48,
  p_limit        int  default 25
)
returns table (
  audio_id bigint, title text, artist text, is_original_sound boolean,
  rank_now int, rank_before int, rank_change int,
  usage_now bigint, usage_before bigint, usage_growth_pct numeric,
  first_seen_at timestamptz, hours_elapsed numeric
)
language sql stable
set search_path = public, extensions
as $$
  with latest as (
    select distinct on (s.audio_id) s.audio_id, s.captured_at, s.rank, s.usage_count
    from audio_snapshots s
    where s.country = p_country and s.period_days = p_period_days
      and s.captured_at >= now() - make_interval(hours => p_window_hours)
    order by s.audio_id, s.captured_at desc
  )
  select a.id, a.title, a.artist, a.is_original_sound,
         l.rank, p.rank, p.rank - l.rank,                 -- positive rank_change = climbed
         l.usage_count, p.usage_count,
         round((100.0 * (l.usage_count - p.usage_count) / nullif(p.usage_count, 0))::numeric, 2),
         a.first_seen_at,
         round((extract(epoch from (l.captured_at - p.captured_at)) / 3600)::numeric, 1)
  from latest l
  join audios a on a.id = l.audio_id
  left join lateral (
    select s.captured_at, s.rank, s.usage_count
    from audio_snapshots s
    where s.audio_id = l.audio_id and s.country = p_country and s.period_days = p_period_days
      and s.captured_at < l.captured_at
    order by abs(extract(epoch from (s.captured_at - (l.captured_at - make_interval(hours => p_window_hours)))))
    limit 1
  ) p on true
  order by 10 desc nulls last, 7 desc nulls last, l.rank asc
  limit p_limit
$$;

-- Same idea for hashtags.
create or replace function hashtag_momentum(
  p_country      text default 'MX',
  p_period_days  int  default 7,
  p_window_hours int  default 48,
  p_limit        int  default 25
)
returns table (
  hashtag_id bigint, tag text,
  rank_now int, rank_before int, rank_change int,
  posts_now bigint, posts_before bigint, posts_growth_pct numeric,
  views_now bigint, first_seen_at timestamptz, hours_elapsed numeric
)
language sql stable
set search_path = public, extensions
as $$
  with latest as (
    select distinct on (s.hashtag_id) s.hashtag_id, s.captured_at, s.rank, s.post_count, s.view_count
    from hashtag_snapshots s
    where s.country = p_country and s.period_days = p_period_days
      and s.captured_at >= now() - make_interval(hours => p_window_hours)
    order by s.hashtag_id, s.captured_at desc
  )
  select h.id, h.tag,
         l.rank, p.rank, p.rank - l.rank,
         l.post_count, p.post_count,
         round((100.0 * (l.post_count - p.post_count) / nullif(p.post_count, 0))::numeric, 2),
         l.view_count, h.first_seen_at,
         round((extract(epoch from (l.captured_at - p.captured_at)) / 3600)::numeric, 1)
  from latest l
  join hashtags h on h.id = l.hashtag_id
  left join lateral (
    select s.captured_at, s.rank, s.post_count
    from hashtag_snapshots s
    where s.hashtag_id = l.hashtag_id and s.country = p_country and s.period_days = p_period_days
      and s.captured_at < l.captured_at
    order by abs(extract(epoch from (s.captured_at - (l.captured_at - make_interval(hours => p_window_hours)))))
    limit 1
  ) p on true
  order by 8 desc nulls last, 5 desc nulls last, l.rank asc
  limit p_limit
$$;

-- "Which Google searches are sticking around vs. fading?"
-- NOTE: the RSS feed only lists the most recently started trends, so `rank` is feed position.
create or replace function search_trend_persistence(
  p_geo          text default 'MX',
  p_window_hours int  default 48,
  p_limit        int  default 30
)
returns table (
  term_id bigint, term text, first_seen timestamptz, last_seen timestamptz,
  polls bigint, best_rank int, latest_rank int, max_approx_traffic bigint,
  hours_on_chart numeric, still_trending boolean, started_at timestamptz, top_news_title text
)
language sql stable
set search_path = public, extensions
as $$
  with win as (
    select s.* from search_term_snapshots s
    where s.geo = p_geo and s.captured_at >= now() - make_interval(hours => p_window_hours)
  ),
  newest as (select max(w.captured_at) as ts from win w)
  select t.id, t.term,
         min(w.captured_at), max(w.captured_at),
         count(*),
         min(w.rank),
         (array_agg(w.rank order by w.captured_at desc))[1],
         max(w.approx_traffic),
         round((extract(epoch from (max(w.captured_at) - min(w.captured_at))) / 3600)::numeric, 1),
         max(w.captured_at) = (select n.ts from newest n),
         min(w.started_at),
         (array_agg(w.news->0->>'title' order by w.captured_at desc))[1]
  from win w
  join search_terms t on t.id = w.term_id
  group by t.id, t.term
  order by 10 desc, 8 desc nulls last, 5 desc
  limit p_limit
$$;

-- "Which hooks / formats / topics actually perform?"  (needs rows in creative_analysis,
--  except for duration_bucket / is_short_form which work immediately)
-- p_dimension: hook_type | format | topic | tone | cta_type | pacing | uses_trending_audio |
--              duration_bucket | is_short_form
create or replace function creative_performance(
  p_dimension      text    default 'duration_bucket',
  p_platform       text    default null,
  p_since_days     int     default 90,
  p_min_age_hours  int     default 48,      -- ignore very young videos (they haven't had time to grow)
  p_min_n          int     default 5,
  p_outlier_ratio  numeric default 2
)
returns table (
  label text, n_videos bigint,
  median_views_per_sub numeric, p75_views_per_sub numeric,
  median_engagement_rate numeric, pct_outliers numeric, median_duration_s numeric
)
language sql stable
set search_path = public, extensions
as $$
  select x.label,
         count(*),
         round((percentile_cont(0.5)  within group (order by x.vps))::numeric, 3),
         round((percentile_cont(0.75) within group (order by x.vps))::numeric, 3),
         round((percentile_cont(0.5)  within group (order by x.er))::numeric, 5),
         round(100.0 * count(*) filter (where x.vps >= p_outlier_ratio) / count(*), 1),
         round((percentile_cont(0.5)  within group (order by x.dur))::numeric, 0)
  from (
    select
      case p_dimension
        when 'hook_type'           then a.hook_type
        when 'format'              then a.format
        when 'topic'               then a.topic
        when 'tone'                then a.tone
        when 'cta_type'            then a.cta_type
        when 'pacing'              then a.pacing
        when 'uses_trending_audio' then a.uses_trending_audio::text
        when 'is_short_form'       then pf.is_short_form::text
        when 'duration_bucket'     then case
              when pf.duration_s <= 15  then '0-15s'
              when pf.duration_s <= 30  then '16-30s'
              when pf.duration_s <= 60  then '31-60s'
              when pf.duration_s <= 180 then '1-3min'
              when pf.duration_s is not null then '3min+' end
      end                       as label,
      pf.views_per_sub          as vps,
      pf.engagement_rate        as er,
      pf.duration_s             as dur
    from v_video_perf pf
    left join creative_analysis a on a.video_id = pf.video_id
    where pf.views_per_sub is not null
      and pf.age_hours >= p_min_age_hours
      and pf.published_at >= now() - make_interval(days => p_since_days)
      and (p_platform is null or pf.platform = p_platform)
  ) x
  where x.label is not null
  group by x.label
  having count(*) >= p_min_n
  order by 3 desc
$$;

-- ---------------------------------------------------------------------
-- 8. Search functions
-- ---------------------------------------------------------------------

-- Semantic search. The caller must supply the query embedding (1536 dims).
-- (Claude cannot embed text through SQL alone; we'll add an n8n webhook for text -> embedding -> this function.)
create or replace function search_content(
  p_embedding     vector(1536),
  p_match_count   int         default 10,
  p_source_types  text[]      default null,
  p_since         timestamptz default null
)
returns table (
  chunk_id bigint, source_type text, text_excerpt text, similarity numeric,
  video_id bigint, ad_id bigint, title text, url text, published_at timestamptz,
  views_per_sub numeric, engagement_rate numeric, age_hours numeric
)
language sql stable
set search_path = public, extensions
as $$
  select ck.id, ck.source_type, left(ck.text, 400),
         round((1 - (ck.embedding <=> p_embedding))::numeric, 4),
         ck.video_id, ck.ad_id,
         coalesce(pf.title, ad.advertiser_name), pf.url,
         coalesce(pf.published_at, ck.created_at),
         pf.views_per_sub, pf.engagement_rate, pf.age_hours
  from content_chunks ck
  left join v_video_perf pf on pf.video_id = ck.video_id
  left join ads ad on ad.id = ck.ad_id
  where ck.embedding is not null
    and (p_source_types is null or ck.source_type = any (p_source_types))
    and (p_since is null or coalesce(pf.published_at, ck.created_at) >= p_since)
  order by ck.embedding <=> p_embedding
  limit p_match_count
$$;

-- "Find more like this" : pure SQL, no external embedding call needed.
create or replace function similar_to_chunk(
  p_chunk_id      bigint,
  p_match_count   int    default 10,
  p_source_types  text[] default null
)
returns table (
  chunk_id bigint, source_type text, text_excerpt text, similarity numeric,
  video_id bigint, ad_id bigint, title text, url text, published_at timestamptz,
  views_per_sub numeric, engagement_rate numeric, age_hours numeric
)
language sql stable
set search_path = public, extensions
as $$
  select r.*
  from search_content(
         (select c.embedding from content_chunks c where c.id = p_chunk_id),
         p_match_count + 1, p_source_types, null) r
  where r.chunk_id <> p_chunk_id
  limit p_match_count
$$;

-- Keyword / full-text search (Spanish stemming). Works today, before any embeddings exist.
create or replace function keyword_search(
  p_query         text,
  p_match_count   int    default 20,
  p_source_types  text[] default null
)
returns table (
  chunk_id bigint, source_type text, text_excerpt text, rank real,
  video_id bigint, title text, url text, views_per_sub numeric, engagement_rate numeric
)
language sql stable
set search_path = public, extensions
as $$
  select ck.id, ck.source_type, left(ck.text, 400),
         ts_rank(ck.fts, q.tsq),
         ck.video_id, pf.title, pf.url, pf.views_per_sub, pf.engagement_rate
  from content_chunks ck
  cross join (select websearch_to_tsquery('spanish'::regconfig, p_query) as tsq) q
  left join v_video_perf pf on pf.video_id = ck.video_id
  where ck.fts @@ q.tsq
    and (p_source_types is null or ck.source_type = any (p_source_types))
  order by 4 desc
  limit p_match_count
$$;

-- ---------------------------------------------------------------------
-- 9. Ingestion RPCs (called by n8n through PostgREST: POST /rest/v1/rpc/<name>)
-- ---------------------------------------------------------------------

-- Which recently discovered videos should be re-polled to build growth curves?
create or replace function videos_to_track(p_limit int default 50, p_max_age_days int default 7)
returns table (platform_video_id text)
language sql stable
set search_path = public, extensions
as $$
  select v.platform_video_id
  from videos v
  where v.platform = 'youtube'
    and v.first_seen_at >= now() - make_interval(days => p_max_age_days)
  order by v.last_snapshot_at asc nulls first, v.first_seen_at desc
  limit p_limit
$$;

create or replace function ingest_youtube_batch(payload jsonb)
returns jsonb
language plpgsql
set search_path = public, extensions
as $$
declare
  v_captured timestamptz := coalesce((payload->>'captured_at')::timestamptz, now());
  n_ch int := 0; n_vid int := 0; n_snap int := 0; n_chunk int := 0;
begin
  -- channels (latest stats + history)
  with x as (
    select distinct on (q.platform_channel_id) q.*
    from jsonb_to_recordset(coalesce(payload->'channels', '[]'::jsonb)) as q(
      platform_channel_id text, handle text, title text, country text,
      subscriber_count bigint, hidden_subscriber_count boolean, video_count bigint, view_count bigint)
    where q.platform_channel_id is not null
  ), up as (
    insert into channels as c (platform, platform_channel_id, handle, title, country,
                               subscriber_count, hidden_subscriber_count, video_count, total_view_count, updated_at)
    select 'youtube', x.platform_channel_id, x.handle, x.title, x.country,
           x.subscriber_count, coalesce(x.hidden_subscriber_count, false), x.video_count, x.view_count, now()
    from x
    on conflict (platform, platform_channel_id) do update set
      handle           = coalesce(excluded.handle,  c.handle),
      title            = coalesce(excluded.title,   c.title),
      country          = coalesce(excluded.country, c.country),
      subscriber_count = coalesce(excluded.subscriber_count, c.subscriber_count),
      hidden_subscriber_count = excluded.hidden_subscriber_count,
      video_count      = coalesce(excluded.video_count, c.video_count),
      total_view_count = coalesce(excluded.total_view_count, c.total_view_count),
      updated_at       = now()
    returning c.id, c.platform_channel_id
  ), snap as (
    insert into channel_snapshots (channel_id, captured_at, subscriber_count, video_count, view_count)
    select up.id, v_captured, x.subscriber_count, x.video_count, x.view_count
    from up join x on x.platform_channel_id = up.platform_channel_id
    on conflict do nothing
    returning 1
  )
  select count(*) into n_ch from up;

  -- videos
  with x as (
    select distinct on (q.platform_video_id) q.*
    from jsonb_to_recordset(coalesce(payload->'videos', '[]'::jsonb)) as q(
      platform_video_id text, platform_channel_id text, url text, title text, description text,
      published_at timestamptz, duration_s int, language text, category_id text,
      hashtags jsonb, tags jsonb, thumbnail_url text, first_seen_region text)
    where q.platform_video_id is not null
  ), up as (
    insert into videos as v (platform, platform_video_id, channel_id, url, title, description, published_at,
                             duration_s, language, category_id, hashtags, tags, thumbnail_url,
                             first_seen_region, is_own, last_seen_at)
    select 'youtube', x.platform_video_id, ch.id, x.url, x.title, x.description, x.published_at,
           x.duration_s, x.language, x.category_id,
           case when jsonb_typeof(x.hashtags) = 'array' then array(select jsonb_array_elements_text(x.hashtags)) else '{}'::text[] end,
           case when jsonb_typeof(x.tags)     = 'array' then array(select jsonb_array_elements_text(x.tags))     else '{}'::text[] end,
           x.thumbnail_url, x.first_seen_region, coalesce(ch.is_own, false), now()
    from x
    left join channels ch on ch.platform = 'youtube' and ch.platform_channel_id = x.platform_channel_id
    on conflict (platform, platform_video_id) do update set
      channel_id   = coalesce(excluded.channel_id, v.channel_id),
      title        = coalesce(excluded.title, v.title),
      description  = coalesce(excluded.description, v.description),
      duration_s   = coalesce(excluded.duration_s, v.duration_s),
      hashtags     = excluded.hashtags,
      tags         = excluded.tags,
      last_seen_at = now()
    returning 1
  )
  select count(*) into n_vid from up;

  -- snapshots (the trigger refreshes videos.last_* )
  with x as (
    select distinct on (v.id, q.source, coalesce(q.region, 'ALL')) v.id as video_id, q.source,
           coalesce(q.region, 'ALL') as region, q.chart_rank, q.view_count, q.like_count, q.comment_count
    from jsonb_to_recordset(coalesce(payload->'snapshots', '[]'::jsonb)) as q(
      platform_video_id text, source text, region text, chart_rank int,
      view_count bigint, like_count bigint, comment_count bigint)
    join videos v on v.platform = 'youtube' and v.platform_video_id = q.platform_video_id
    order by v.id, q.source, coalesce(q.region, 'ALL'), q.chart_rank nulls last
  ), ins as (
    insert into video_snapshots (video_id, captured_at, source, region, chart_rank, view_count, like_count, comment_count)
    select x.video_id, v_captured, x.source, x.region, x.chart_rank, x.view_count, x.like_count, x.comment_count
    from x
    on conflict do nothing
    returning 1
  )
  select count(*) into n_snap from ins;

  -- text for semantic / keyword search (embedding filled later by a separate job)
  with src as (
    select distinct q.platform_video_id
    from jsonb_to_recordset(coalesce(payload->'videos', '[]'::jsonb)) as q(platform_video_id text)
  ), ins as (
    insert into content_chunks (source_type, video_id, text, language, content_hash)
    select t.source_type, v.id, t.txt, v.language, md5(t.source_type || ':' || v.id || ':' || t.txt)
    from src
    join videos v on v.platform = 'youtube' and v.platform_video_id = src.platform_video_id
    cross join lateral (values ('title', v.title), ('description', left(v.description, 2000))) as t(source_type, txt)
    where t.txt is not null and length(btrim(t.txt)) > 0
    on conflict (content_hash) do nothing
    returning 1
  )
  select count(*) into n_chunk from ins;

  insert into ingestion_runs (workflow, source, rows_affected)
  values ('youtube_ingest', 'youtube_data_api',
          jsonb_build_object('channels', n_ch, 'videos', n_vid, 'snapshots', n_snap, 'new_chunks', n_chunk));

  return jsonb_build_object('channels', n_ch, 'videos', n_vid, 'snapshots', n_snap, 'new_chunks', n_chunk);
end $$;

create or replace function ingest_trends_rss(payload jsonb)
returns jsonb
language plpgsql
set search_path = public, extensions
as $$
declare
  v_captured timestamptz := coalesce((payload->>'captured_at')::timestamptz, now());
  v_geo      text        := payload->>'geo';
  v_source   text        := coalesce(payload->>'source', 'google_trends_rss');
  n_terms int := 0; n_snap int := 0; n_chunk int := 0;
begin
  if v_geo is null then
    raise exception 'payload.geo is required';
  end if;

  with x as (
    select distinct on (lower(btrim(q.term))) q.term, lower(btrim(q.term)) as norm
    from jsonb_to_recordset(coalesce(payload->'items', '[]'::jsonb)) as q(term text)
    where q.term is not null and btrim(q.term) <> ''
  ), up as (
    insert into search_terms as t (term, normalized_term)
    select x.term, x.norm from x
    on conflict (normalized_term) do update set last_seen_at = now()
    returning 1
  )
  select count(*) into n_terms from up;

  with ins as (
    insert into search_term_snapshots (term_id, captured_at, geo, source, rank, approx_traffic_text,
                                       approx_traffic, started_at, news, picture_url)
    select distinct on (t.id) t.id, v_captured, v_geo, v_source, q.rank, q.approx_traffic_text,
           q.approx_traffic, q.started_at, coalesce(q.news, '[]'::jsonb), q.picture_url
    from jsonb_to_recordset(coalesce(payload->'items', '[]'::jsonb)) as q(
      term text, rank int, approx_traffic_text text, approx_traffic bigint,
      started_at timestamptz, news jsonb, picture_url text)
    join search_terms t on t.normalized_term = lower(btrim(q.term))
    order by t.id, q.rank
    on conflict do nothing
    returning term_id
  ), ch as (
    insert into content_chunks (source_type, search_term_id, text, language, content_hash)
    select 'trend', t.id,
           q.term || coalesce(' | ' || (
             select string_agg(n.value->>'title', ' | ')
             from (select value from jsonb_array_elements(coalesce(q.news, '[]'::jsonb)) limit 3) n
             where n.value->>'title' is not null), ''),
           null,
           md5('trend:' || t.id || ':' || q.term || coalesce(q.news->0->>'title', ''))
    from jsonb_to_recordset(coalesce(payload->'items', '[]'::jsonb)) as q(term text, news jsonb)
    join search_terms t on t.normalized_term = lower(btrim(q.term))
    on conflict (content_hash) do nothing
    returning 1
  )
  select (select count(*) from ins), (select count(*) from ch) into n_snap, n_chunk;

  insert into ingestion_runs (workflow, source, rows_affected)
  values ('google_trends_rss', v_geo,
          jsonb_build_object('terms', n_terms, 'snapshots', n_snap, 'new_chunks', n_chunk));

  return jsonb_build_object('terms', n_terms, 'snapshots', n_snap, 'new_chunks', n_chunk);
end $$;

-- ---------------------------------------------------------------------
-- 10. Security: RLS on everything, ingestion RPCs only for service_role
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  for t in select tablename from pg_tables where schemaname = 'public' loop
    execute format('alter table public.%I enable row level security', t);
  end loop;
end $$;

revoke all on function ingest_youtube_batch(jsonb) from public, anon, authenticated;
revoke all on function ingest_trends_rss(jsonb)    from public, anon, authenticated;
revoke all on function videos_to_track(int, int)   from public, anon, authenticated;
grant execute on function ingest_youtube_batch(jsonb) to service_role;
grant execute on function ingest_trends_rss(jsonb)    to service_role;
grant execute on function videos_to_track(int, int)   to service_role;
-- service_role bypasses RLS; anon/authenticated see nothing because no policies exist.
