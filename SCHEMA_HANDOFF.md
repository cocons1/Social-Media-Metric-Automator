# SCHEMA_HANDOFF: short-form trend database (Supabase)

For a downstream app/agent that must **read** this data and **update** only the asset-status workflow.
Read `PROJECT_OVERVIEW.md` first for architecture, schedules, limitations and open gaps. Everything below was verified against a live Supabase deployment (Postgres 17).

## 1. What this system is
A scheduled pipeline (GitHub Actions) collects YouTube, Google Trends, TikTok, Instagram and Facebook data for the regions you enable, tags it to **niches**,
labels each video's hook with Gemini, and stores everything in Supabase. It stores **metadata only: it never downloads media**.
All times are UTC (`timestamptz`). Region codes are ISO-3166 alpha-2 (`MX`, `US`, ...). Platforms: `youtube`, `tiktok`, `instagram`, `facebook`.

## 2. Connection (exact `.env` names)
```
SUPABASE_URL=https://<your-project-ref>.supabase.co
SUPABASE_SERVICE_KEY=<secret key; starts with sb_secret_>      # same names the pipeline uses
GEMINI_API_KEY=<optional: only if the app embeds search queries>
```
Pipeline-only secrets (GitHub Actions; **do not give to the downstream app**): `YOUTUBE_API_KEY`, `APIFY_TOKEN`, `GEMINI_API_KEY`.

REST (PostgREST): headers `apikey: $SUPABASE_SERVICE_KEY` and `Content-Type: application/json`.
Add `Authorization: Bearer <key>` **only** if the key is a legacy JWT (starts `eyJ`); `sb_secret_` keys use `apikey` alone.
```
GET  $SUPABASE_URL/rest/v1/v_video_status?ready_to_download=eq.true&niche_slugs=cs.{<niche-slug>}&order=views_per_sub.desc&limit=20
POST $SUPABASE_URL/rest/v1/rpc/claim_assets       {"p_limit":5,"p_worker":"my-app","p_niche":"<niche-slug>","p_platform":"youtube"}
POST $SUPABASE_URL/rest/v1/rpc/set_asset_status   {"p_video_id":123,"p_status":"downloaded","p_local_path":"/data/x.mp4","p_file_bytes":1234,"p_worker":"my-app"}
```
- The secret key bypasses RLS and has **full database access**. Server-side only; never in a browser/mobile app; never commit it.
- RLS is on for every table with no policies, so `anon`/`authenticated` keys can read nothing. Do not use them.
- PostgREST returns max 1000 rows per request: paginate with `limit`/`offset`.

## 3. Read surface (use these; do not reconstruct from raw tables)
| Object | Use |
|---|---|
| **`v_video_status`** (view) | One row per video with metrics, niches, labels and all status flags (section 4). Start here. |
| `top_outliers(p_days,p_platform,p_min_views,p_limit)` | Recent videos with the highest views-per-subscriber |
| `video_velocity(p_window_hours,p_region,p_min_views,p_limit)` | Fastest-growing videos (needs >= 2 snapshots >= 1 h apart) |
| `hashtags_rising(p_country,p_period_days,p_stages,p_max_age_hours,p_limit)` | TikTok hashtags by trend stage and momentum |
| `search_trend_persistence(p_geo,p_window_hours,p_limit)` | Google "trending now" terms: persistence and news |
| `audio_sample_momentum(p_region,p_window_hours,p_min_videos,p_limit)` | Sounds appearing more often in collected TikTok videos (sample-based) |
| `niche_creative_performance(p_niche_id,p_dimension,...)` / `creative_performance(p_dimension,...)` | Which hook types/tones/formats/durations perform |
| `brief_evidence(p_niche_id,p_region,p_days)` -> jsonb; table `briefs` | Evidence pack; weekly Gemini-written brief (`body_md`) |
| `keyword_search(p_query,...)`, `similar_to_chunk(p_chunk_id,...)`, `search_content(p_embedding,...)` | Text search over titles/captions/hooks/trends |
| `get_tracking_config()`, `tiktok_cost_forecast()`, table `ingestion_runs` | Config, budget, pipeline health |

Raw tables (read-only for you): `videos`, `video_snapshots` (time series), `channels`, `channel_snapshots`, `audios`, `hashtags`,
`hashtag_snapshots`, `search_terms`, `search_term_snapshots`, `content_chunks`, `creative_analysis`, `video_niches`, `hashtag_niches`.

## 4. Status flags (the contract)
All live as columns of `v_video_status`. Thresholds are rows in `settings` (editable).

| Flag | Exact meaning |
|---|---|
| `is_trending` | published within `trending_max_age_days` (14) **and** `view_count >= trending_min_views` (5000) **and** one of: `views_per_sub >= trending_min_views_per_sub` (2); on a YouTube `yt_most_popular` chart in the last 36 h; or **fast mover**: younger than `trending_fast_window_days` (3) with average views/hour >= `trending_min_views_per_hour` (2000) (the only path available to Instagram/Facebook, which have no follower counts). Chart membership alone qualifies, so many are music: always also filter by niche. |
| `is_labeled` | a `creative_analysis` row exists (hook_type, hook_text, format, topic, tone, cta_type filled) |
| `niche_slugs` (`text[]`) | niches the video matched. Empty array = no niche |
| `transcript_status` | `NULL` = never tried, `ok`, `unavailable` (YouTube only; runs on the owner's computer) |
| `is_embedded` | at least one text chunk has a vector |
| `is_visual_analyzed` | a `visual_analysis` row with `status = 'ok'` exists; companions `visual_format`, `visual_pacing`, `visual_has_text_overlay`, `visual_hook` (see section 11) |
| `asset_status` | `none` (default) / `downloading` / `downloaded` / `failed` / `skipped` |
| `asset_claimable` | no asset row, or `failed` with attempts < `asset_max_attempts` (3), or `downloading` stuck > `asset_claim_timeout_minutes` (120) |
| **`ready_to_download`** | `is_trending AND is_labeled AND cardinality(niche_slugs) > 0 AND NOT is_own AND url IS NOT NULL AND asset_claimable` |
| `is_own` | the owner's own post (synced from Metricool; none yet) |

**Asset lifecycle (the only thing a downstream app writes):**
`none` -> `claim_assets()` -> `downloading` -> `set_asset_status(...,'downloaded')` (terminal) | `'failed'` (retried until 3 attempts) | `'skipped'` (terminal).
`downloaded` and `skipped` rows are never claimable again. `claim_assets` is atomic: two workers cannot get the same video.

## 5. Write surface
| Allowed | How |
|---|---|
| Asset status | RPC `claim_assets(p_limit,p_worker,p_niche,p_platform)` and `set_asset_status(p_video_id,p_status,p_local_path,p_file_bytes,p_error,p_worker)`. `video_id` is the internal bigint `videos.id`. Invalid status or unknown id raises an error. |
| Configuration | Tables `niches`, `regions`, `settings` (insert/update). Effective on the next scheduled run. After adding a niche call RPC `refresh_niche_links({"p_days":60})` to tag existing data. |
| **Forbidden** | Everything else (`videos`, snapshots, labels, chunks, briefs, ...) is owned by the pipeline and is rewritten on each run. |

`niches` columns: `slug` (unique), `name`, `active`, `languages text[]`, `regions text[]` (null = all), `keywords text[]` (YouTube search AND text matching; accent-insensitive),
`hashtags text[]` (no `#`), `tiktok_industries text[]`, `youtube_duration` (`short|medium|long|any`). Niches are rows you create (see `sql/seed_example_niches.sql`).
`regions` columns: `code`, `active`, `youtube`, `trends`, `tiktok` (opt-in: costs money), `tiktok_hashtags_every_days`, `tiktok_videos_every_days`.

## 6. Data semantics and traps
- **Snapshots:** `video_snapshots` = one row per video per poll (`source`: `yt_most_popular`, `yt_tracked`, `yt_search`, `tiktok_explore`; `region`: `ALL` for tracked). `videos.last_*` and `v_video_status` hold the latest values.
- `views_per_sub` = views / channel's **current** subscribers (NULL when hidden). >1 means it travelled beyond the channel's audience. `engagement_rate` = (likes+comments+shares+saves)/views; YouTube has no shares/saves, so **not comparable across platforms**.
- `hashtags` are lowercase without `#`. TikTok creator key = lowercase handle without `@`. `is_short_form` = duration <= 180 s (heuristic).
- TikTok videos come from the Explore feed (a location-based **sample**, not a ranking) and are seen only when Explore returns them, so they have no growth curves. Creative Center gives only 3 hashtags per industry and no Mexico top-videos list.
- Labels come from **text only** (title, caption, opening words); the video is never analysed. `format` is a text-inferred content type. Vocabularies:
  `hook_type`: question, bold_claim, story, pov, listicle, curiosity_gap, tutorial_promise, before_after, challenge, relatable, direct_address, news_update, none_or_music, other.
  `format`: tutorial, list_tips, story_time, review_recommendation, comedy_skit, reaction_commentary, vlog_day_in_life, news_info, music_lyrics, trailer_clip, product_demo, challenge_trend, other.
  `tone`: funny, educational, emotional, inspirational, urgent, informative, provocative, relaxed, other. `cta_type`: follow, comment, link_or_buy, share_save, watch_next, none.
- Embeddings: `gemini-embedding-001`, **768 dims**, cosine. Embed queries with `taskType=RETRIEVAL_QUERY`, `outputDimensionality=768`. `search_content` takes the vector as an argument
  (passing it as a `"[0.1,...]"` string over REST is untested). `keyword_search` (Spanish full-text) and `similar_to_chunk` need no embedding call.
- New data needs time: velocity needs 2+ polls; `what works` statistics need >= 3 labelled videos per label. Small samples are anecdotal.

## 7. Download protocol and niche traps (generic)
**Find trending videos in a niche (read-only; `ov` = overlaps, `cs` = contains):**
```
GET $SUPABASE_URL/rest/v1/v_video_status?niche_slugs=cs.{<niche-slug>}&is_trending=eq.true&order=views_per_sub.desc.nullslast&limit=20
     &select=video_id,platform,url,title,channel_title,view_count,views_per_sub,engagement_rate,duration_s,published_at,asset_status
```
**Download protocol (only when the user explicitly asks):**
1. Query candidates read-only and show them (title, channel, platform, url, views). Do not claim anything yet.
2. After an explicit request, call `claim_assets` with `p_niche` = the niche slug and `p_limit` = the number requested. It returns `url`, `platform`, `video_id`.
3. Download from `url` with your own tool (this project provides **no downloader**). Read `channel_title` from `v_video_status` by `video_id` and keep it with the file.
4. Report the outcome with `set_asset_status`: `downloaded` (+ `p_local_path`, `p_file_bytes`), `failed` (+ `p_error`), or `skipped` if the user rejects it.
5. A video must be **labeled** to be `ready_to_download`. To record a download of any other known `video_id`, call `set_asset_status` directly.

**Traps:**
- A video is tagged to a niche two ways: `video_niches.source = 'youtube_search'` (returned by a niche keyword search: reliable) or `'text_match'` (keyword found in title/description: noisy). Prefer `youtube_search` when precision matters.
- TikTok rows are an Explore **sample**, not niche-targeted. Both platforms provide `url`.
- Viral clips often come from large channels, so `views_per_sub` may stay below the threshold of 2. If too few rows are `is_trending`, sort by `view_count` / `video_velocity` within the niche or lower `settings.trending_min_views_per_sub`.
- Labels have a fixed vocabulary; select by `niche_slugs`, not by `format`.
- Data appears only after the YouTube niche searches have run. Check `search_log` and `ingestion_runs`.
- **Rights:** videos are other people's creations. Downloading for private reference or analysis is the limit of what this project supports. Reposting or compiling them without the owner's permission or a licence infringes copyright and breaches platform policies. Credit alone is not permission.

## 8. Freshness (UTC) and limits
YouTube every 6 h (charts for MX/US/ES/AR/CO + 12 niche searches/run + re-poll of videos first seen < 7 days ago) · Google Trends every 3 h · TikTok hashtags daily, videos every 3 days (MX only) ·
embeddings and labels every 6 h · weekly briefs on Mondays. GitHub schedules can run late. **Check `ingestion_runs` (`status='error'`) before trusting freshness.**
Budgets: YouTube quota 10,000 units/day (a niche search = 100); Apify `settings.apify_monthly_budget_usd` = 4.8 (the planner refuses runs beyond it); Gemini free tier rate limits.

## 9. Compliance
Platforms' terms and copyright apply to any download. Use downloaded media for private analysis/reference only and never republish it.

## 10. Rebuild order (fresh project)
`01_supabase_schema.sql`, `04_supabase_tiktok_migration.sql`, `06_supabase_embeddings_transcripts.sql`, `07_regions_niches_labels_briefs.sql`,
`08_status_flags_and_downstream.sql`, `09_grants_service_role.sql`, then `10_social_coverage_and_visual.sql`. Seed niches with an `insert into niches ...`.

## 11. Instagram, Facebook, growth tracking, visual analysis (migration 10)
**Coverage.** `videos.platform` is now `youtube | tiktok | instagram | facebook`. Instagram/Facebook rows come from Apify actors reading **public** content only (no logins). Snapshot `source` values:
`yt_most_popular, yt_tracked, yt_search, tiktok_explore, tiktok_search, tiktok_tracked, instagram_search, instagram_tracked, facebook_search, facebook_tracked`.

**Niche discovery per platform** is driven by `niches` plus the watch-list table `niche_sources(niche_id, platform, kind, value, active)`:
| Platform | Where seeds come from | Notes |
|---|---|---|
| Instagram | `niches.hashtags` (2 least-recently-used per run) + `niche_sources` kind `hashtag` / `account` (username) | `insert into niche_sources (niche_id,platform,kind,value) values (<id>,'instagram','account','username');` |
| Facebook | **only** `niche_sources` kind `page` (full Page URL) | Facebook has no public hashtag search: a niche has Facebook data only if Pages are added |
| TikTok | same as Instagram, plus kind `keyword` | niche discovery is **off by default** (`settings.social_discovery_platforms` = instagram, facebook) because it is the costly part (about $1.7 per 1,000 videos) |

**Planner and cost.** `plan_social_jobs(p_force, p_ignore_budget)` returns the jobs that are due and affordable. It shares `settings.apify_monthly_budget_usd` (4.8) with the Creative Center jobs through the `apify_usage` ledger;
`social_cost_forecast()` and `tiktok_cost_forecast()` estimate monthly spend. Actors are `settings.actor_*` **lists tried in order** (cheap community actor first, official actor as fallback when the first errors or returns nothing); spend is
estimated per actor from `settings.apify_actor_price_per_1000`. The lean profile in force: MX Creative Center hashtags every 2 days and videos every 7 days (`regions.tiktok_*_every_days`).

**Growth tracking.** `social_videos_to_track(platform, limit)` selects niche videos younger than `social_track_max_age_days` (7) whose last poll is older than `social_track_min_hours_between` (TikTok 10 h, Instagram/Facebook 24 h);
they are re-polled by URL and stored as `*_tracked` snapshots, so `video_velocity()` works on every platform. Re-polling also refreshes `videos.extra->>'media_url'` (scraper media links expire). YouTube growth uses `yt_tracked`.

**Visual analysis.** Table `visual_analysis` (one row per video): `status` (`ok|failed`), `input_mode`, and features `format, hook_visual, first_3s_has_face, first_3s_text_overlay, pacing, shot_count, avg_shot_seconds, has_text_overlay,
has_burned_in_captions, people_on_screen, setting, audio_style, speech_present, music_present, spoken_language, production_quality, visual_cta, main_subjects[], summary, confidence`.
- `input_mode`: `youtube_url` (Gemini watched the video by URL), `file` (downloaded from the scraper's media link), `cover_image` (video unavailable: a **single frame** was analysed; pacing, audio and shot fields are NULL, confidence is low).
- Vocabularies. `format`: talking_head, voiceover_broll, screen_recording, skit_acted, tutorial_demo, text_on_screen, compilation, animation, product_showcase, pov, interview, reaction, dance_trend, slideshow, other.
  `pacing`: slow, medium, fast, very_fast. `people_on_screen`: none, one, two_plus, crowd. `setting`: home_indoors, kitchen, outdoors, studio, car, workplace, gym, nature, abstract_graphic, other.
  `audio_style`: original_speech, trending_music, voiceover_with_music, sound_effects_only, silence, other. `production_quality`: low_fi_ugc, polished_ugc, professional.
- Selection (`videos_needing_visual`): niche videos with >= `visual_min_views` (5000), duration <= `visual_max_duration_s` (180), on YouTube or with a media/cover link; trending first; `failed` rows retried (max 3) after 6 h; 8 videos per run.
- Read with `niche_visual_performance(p_niche_id, p_dimension)` (dimensions: format, pacing, people_on_screen, setting, audio_style, production_quality, has_text_overlay, first_3s_has_face) and the `visual_what_works` key of `brief_evidence`.

**Traps specific to these platforms**
- Instagram/Facebook rows have **no follower counts**, so `views_per_sub` is NULL; judge them by `view_count`, `avg_views_per_hour`, `video_velocity()` and the fast-mover trending path.
- Instagram hidden like counts are stored as NULL (never -1). Facebook reactions are stored in `like_count`; Facebook ids are taken from the reel/video URL. Metrics are best-effort mappings of each actor's fields and actors change their output.
- Media links often expire or are blocked from cloud servers (**not validated live**): expect `cover_image` fallbacks and some `failed` rows. YouTube visual analysis is the most reliable path (free tier: about 8 h of YouTube video per day).
- A failed actor shows up as `ingestion_runs.status = 'error'` with workflow `social_<platform>`.

**Rights and terms.** Meta's terms restrict automated collection and third-party scraping of public content is legally contested. Collect only public data, never log in or touch private accounts, do not build profiles of private individuals, honour takedown requests, and treat downloads as private reference. The owner of the deployment is responsible for compliance.
