-- =====================================================================
--  TikTok migration (run AFTER 01_supabase_schema.sql; idempotent)
--  Source: Apify actor automation-lab/tiktok-trends-scraper
--
--  What TikTok actually exposes (verified in the actor's docs):
--   * Hashtags  : Creative Center, country + 7/30/90-day window, includes post/view counts,
--                 daily popularity curve and trend stage.  Covers MX.
--   * Videos    : Creative Center top videos exist only for US/JP/VN/TH/ID.  For Mexico we use
--                 "Explore" videos (full engagement counts, sound info) - a location-based feed
--                 sample, NOT a formal ranking.
--   * Sounds    : TikTok removed public sound rankings.  We derive sound momentum from the
--                 videos we collect (see audio_sample_momentum).  It is sample-based: treat it
--                 as a signal, not a census.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Helper: normalised rows of a TikTok video payload
-- ---------------------------------------------------------------------
create or replace function tk_video_rows(p jsonb)
returns table (
  video_id text, url text, caption text, published_at timestamptz, duration_s int,
  hashtags jsonb, cover_url text, author_handle text, author_key text, author_name text,
  author_followers bigint, sound_id text, sound_name text, sound_author text,
  views bigint, likes bigint, comments bigint, shares bigint, saves bigint,
  is_ad boolean, source_order int
)
language sql immutable
set search_path = public, extensions
as $$
  select distinct on (q.video_id)
         q.video_id, q.url, q.caption, q.published_at, q.duration_s,
         q.hashtags, q.cover_url, q.author_handle,
         lower(ltrim(q.author_handle, '@')), q.author_name,
         q.author_followers, q.sound_id, q.sound_name, q.sound_author,
         q.views, q.likes, q.comments, q.shares, q.saves,
         coalesce(q.is_ad, false), q.source_order
  from jsonb_to_recordset(coalesce(p->'items', '[]'::jsonb)) as q(
    video_id text, url text, caption text, published_at timestamptz, duration_s int,
    hashtags jsonb, cover_url text, author_handle text, author_name text,
    author_followers bigint, sound_id text, sound_name text, sound_author text,
    views bigint, likes bigint, comments bigint, shares bigint, saves bigint,
    is_ad boolean, source_order int)
  where q.video_id is not null
  order by q.video_id, q.source_order nulls last
$$;

-- ---------------------------------------------------------------------
-- Ingest: Creative Center hashtags
-- payload = {captured_at, country, period_days, items:[{tag, rank, post_count, view_count, industry, extra}], error?}
-- `rank` is only filled when TikTok's own overall rank is known (merged-list rows get null).
-- ---------------------------------------------------------------------
create or replace function ingest_tiktok_hashtags(payload jsonb)
returns jsonb
language plpgsql
set search_path = public, extensions
as $$
declare
  v_captured timestamptz := coalesce((payload->>'captured_at')::timestamptz, now());
  v_country  text := coalesce(payload->>'country', 'ALL');
  v_period   int  := coalesce((payload->>'period_days')::int, 7);
  n_tags int := 0; n_snap int := 0;
begin
  if nullif(payload->>'error', '') is not null then
    insert into ingestion_runs (workflow, source, status, error)
    values ('tiktok_hashtags', v_country || '/' || v_period, 'error', payload->>'error');
    return jsonb_build_object('error', payload->>'error');
  end if;

  with x as (
    select distinct on (lower(ltrim(q.tag, '#')))
           lower(ltrim(q.tag, '#')) as norm, q.rank, q.post_count, q.view_count, q.industry, q.extra
    from jsonb_to_recordset(coalesce(payload->'items', '[]'::jsonb)) as q(
      tag text, rank int, post_count bigint, view_count bigint, industry text, extra jsonb)
    where q.tag is not null and btrim(q.tag) <> ''
  ), up as (
    insert into hashtags as h (platform, tag, industry)
    select 'tiktok', x.norm, x.industry from x
    on conflict (platform, tag) do update set industry = coalesce(excluded.industry, h.industry)
    returning h.id, h.tag
  ), ins as (
    insert into hashtag_snapshots (hashtag_id, captured_at, country, period_days, rank, post_count, view_count, extra)
    select up.id, v_captured, v_country, v_period, x.rank, x.post_count, x.view_count, coalesce(x.extra, '{}'::jsonb)
    from up join x on x.norm = up.tag
    on conflict do nothing
    returning 1
  )
  select (select count(*) from up), (select count(*) from ins) into n_tags, n_snap;

  insert into ingestion_runs (workflow, source, rows_affected)
  values ('tiktok_hashtags', v_country || '/' || v_period,
          jsonb_build_object('hashtags', n_tags, 'snapshots', n_snap));
  return jsonb_build_object('hashtags', n_tags, 'snapshots', n_snap);
end $$;

-- ---------------------------------------------------------------------
-- Ingest: TikTok videos (Explore feed, location-based sample)
-- payload = {captured_at, country, source, items:[...see tk_video_rows...], error?}
-- ---------------------------------------------------------------------
create or replace function ingest_tiktok_videos(payload jsonb)
returns jsonb
language plpgsql
set search_path = public, extensions
as $$
declare
  v_captured timestamptz := coalesce((payload->>'captured_at')::timestamptz, now());
  v_country  text := coalesce(payload->>'country', 'ALL');
  v_source   text := coalesce(payload->>'source', 'tiktok_explore');
  n_ch int := 0; n_aud int := 0; n_vid int := 0; n_snap int := 0; n_chunk int := 0;
begin
  if nullif(payload->>'error', '') is not null then
    insert into ingestion_runs (workflow, source, status, error)
    values ('tiktok_videos', v_country, 'error', payload->>'error');
    return jsonb_build_object('error', payload->>'error');
  end if;

  -- creators (TikTok handle is the stable key available in these rows)
  with x as (
    select distinct on (r.author_key) r.* from tk_video_rows(payload) r where r.author_key is not null and r.author_key <> ''
  ), up as (
    insert into channels as c (platform, platform_channel_id, handle, title, subscriber_count, updated_at)
    select 'tiktok', x.author_key, x.author_handle, x.author_name, x.author_followers, now()
    from x
    on conflict (platform, platform_channel_id) do update set
      handle = coalesce(excluded.handle, c.handle),
      title  = coalesce(excluded.title,  c.title),
      subscriber_count = coalesce(excluded.subscriber_count, c.subscriber_count),
      updated_at = now()
    returning c.id, c.platform_channel_id, c.subscriber_count
  ), snap as (
    insert into channel_snapshots (channel_id, captured_at, subscriber_count)
    select up.id, v_captured, up.subscriber_count from up
    on conflict do nothing
    returning 1
  )
  select count(*) into n_ch from up;

  -- sounds
  with x as (
    select distinct on (r.sound_id) r.sound_id, r.sound_name, r.sound_author
    from tk_video_rows(payload) r where r.sound_id is not null and r.sound_id <> ''
  ), up as (
    insert into audios as a (platform, platform_audio_id, title, artist)
    select 'tiktok', x.sound_id, x.sound_name, x.sound_author from x
    on conflict (platform, platform_audio_id) do update set
      title = coalesce(excluded.title, a.title),
      artist = coalesce(excluded.artist, a.artist),
      last_seen_at = now()
    returning 1
  )
  select count(*) into n_aud from up;

  -- videos
  with up as (
    insert into videos as v (platform, platform_video_id, channel_id, audio_id, url, title, description,
                             published_at, duration_s, hashtags, thumbnail_url, first_seen_region, extra, last_seen_at)
    select 'tiktok', r.video_id, ch.id, au.id, r.url, left(nullif(btrim(r.caption), ''), 100), r.caption,
           r.published_at, r.duration_s,
           case when jsonb_typeof(r.hashtags) = 'array'
                then array(select lower(ltrim(h, '#')) from jsonb_array_elements_text(r.hashtags) h)
                else '{}'::text[] end,
           r.cover_url, v_country, jsonb_build_object('is_ad', r.is_ad), now()
    from tk_video_rows(payload) r
    left join channels ch on ch.platform = 'tiktok' and ch.platform_channel_id = r.author_key
    left join audios   au on au.platform = 'tiktok' and au.platform_audio_id  = r.sound_id
    on conflict (platform, platform_video_id) do update set
      channel_id  = coalesce(excluded.channel_id, v.channel_id),
      audio_id    = coalesce(excluded.audio_id,   v.audio_id),
      description = coalesce(excluded.description, v.description),
      hashtags    = excluded.hashtags,
      extra       = v.extra || excluded.extra,
      last_seen_at = now()
    returning 1
  )
  select count(*) into n_vid from up;

  -- engagement snapshot (trigger refreshes videos.last_*)
  with ins as (
    insert into video_snapshots (video_id, captured_at, source, region, view_count, like_count,
                                 comment_count, share_count, save_count, extra)
    select v.id, v_captured, v_source, v_country, r.views, r.likes, r.comments, r.shares, r.saves,
           jsonb_build_object('source_order', r.source_order)
    from tk_video_rows(payload) r
    join videos v on v.platform = 'tiktok' and v.platform_video_id = r.video_id
    on conflict do nothing
    returning 1
  )
  select count(*) into n_snap from ins;

  -- captions for semantic / keyword search
  with ins as (
    insert into content_chunks (source_type, video_id, text, content_hash)
    select 'caption', v.id, left(r.caption, 2000), md5('caption:' || v.id || ':' || left(r.caption, 2000))
    from tk_video_rows(payload) r
    join videos v on v.platform = 'tiktok' and v.platform_video_id = r.video_id
    where r.caption is not null and length(btrim(r.caption)) > 0
    on conflict (content_hash) do nothing
    returning 1
  )
  select count(*) into n_chunk from ins;

  insert into ingestion_runs (workflow, source, rows_affected)
  values ('tiktok_videos', v_country,
          jsonb_build_object('creators', n_ch, 'sounds', n_aud, 'videos', n_vid, 'snapshots', n_snap, 'new_chunks', n_chunk));
  return jsonb_build_object('creators', n_ch, 'sounds', n_aud, 'videos', n_vid, 'snapshots', n_snap, 'new_chunks', n_chunk);
end $$;

-- ---------------------------------------------------------------------
-- Analytics
-- ---------------------------------------------------------------------

-- "Which hashtags are rising in Mexico right now?"  (TikTok's own trend stage + momentum)
create or replace function hashtags_rising(
  p_country       text   default 'MX',
  p_period_days   int    default 7,
  p_stages        text[] default array['rising','peaking'],
  p_max_age_hours int    default 36,
  p_limit         int    default 25
)
returns table (
  hashtag_id bigint, tag text, trend_stage text, momentum_pct numeric, peak_date text,
  post_count bigint, view_count bigint, industries jsonb, captured_at timestamptz
)
language sql stable
set search_path = public, extensions
as $$
  select h.id, h.tag,
         l.extra->>'trend_stage',
         (l.extra->>'momentum_pct')::numeric,
         l.extra->>'peak_date',
         l.post_count, l.view_count,
         l.extra->'industries',
         l.captured_at
  from (
    select distinct on (s.hashtag_id) s.*
    from hashtag_snapshots s
    where s.country = p_country and s.period_days = p_period_days
      and s.captured_at >= now() - make_interval(hours => p_max_age_hours)
    order by s.hashtag_id, s.captured_at desc
  ) l
  join hashtags h on h.id = l.hashtag_id
  where l.extra->>'trend_stage' = any (p_stages)
  order by (l.extra->>'momentum_pct')::numeric desc nulls last, l.post_count desc nulls last
  limit p_limit
$$;

-- "Which sounds are showing up more in the Mexican TikTok feed sample?"
-- Compares the last N hours with the N hours before, counting distinct videos per sound.
-- SAMPLE-BASED: Explore returns a limited, session-dependent slice of TikTok.  Use p_min_videos >= 2
-- and read growth_pct together with total_views_now.
create or replace function audio_sample_momentum(
  p_region       text default 'MX',
  p_window_hours int  default 48,
  p_min_videos   int  default 2,
  p_limit        int  default 25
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
    where v.platform = 'tiktok' and v.audio_id is not null
      and s.source = 'tiktok_explore' and s.region = p_region
      and s.captured_at >= now() - make_interval(hours => 2 * p_window_hours)
  ), agg as (
    select o.audio_id,
           count(*) filter (where o.is_now)       as vn,
           count(*) filter (where not o.is_now)   as vp,
           sum(pf.view_count) filter (where o.is_now) as views_now,
           avg(pf.engagement_rate) filter (where o.is_now) as er
    from obs o
    left join v_video_perf pf on pf.video_id = o.video_id
    group by o.audio_id
  )
  select a.id, a.title, a.artist, g.vn, g.vp, g.vn - g.vp,
         round((100.0 * (g.vn - g.vp) / nullif(g.vp, 0))::numeric, 1),
         g.views_now::bigint, round(g.er::numeric, 5)
  from agg g
  join audios a on a.id = g.audio_id
  where g.vn >= p_min_videos
  order by 6 desc, 4 desc, 8 desc nulls last
  limit p_limit
$$;

-- ---------------------------------------------------------------------
-- Security
-- ---------------------------------------------------------------------
revoke all on function ingest_tiktok_hashtags(jsonb) from public, anon, authenticated;
revoke all on function ingest_tiktok_videos(jsonb)   from public, anon, authenticated;
revoke all on function tk_video_rows(jsonb)          from public, anon, authenticated;
grant execute on function ingest_tiktok_hashtags(jsonb) to service_role;
grant execute on function ingest_tiktok_videos(jsonb)   to service_role;
grant execute on function tk_video_rows(jsonb)          to service_role;
