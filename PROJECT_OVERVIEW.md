# PROJECT_OVERVIEW: short-form trend intelligence (Supabase + GitHub Actions)

Companion to `SCHEMA_HANDOFF.md` (the read/write contract). This file explains **what exists, how fresh it is, how it is fed, and what it cannot tell you.**

## 1. Purpose
Continuously collect what is trending on YouTube, Google Search and TikTok for chosen countries and **niches**, measure which videos over-perform, label *how* they hook viewers,
and expose it all in one Postgres database so an agent can answer: *what is working, what is not, and what should be made next.*

## 2. Architecture
```
 YouTube Data API ─┐
 Google Trends RSS ─┼─> GitHub Actions jobs (Node.js) ──> Supabase (Postgres + pgvector, RLS on, service-key only)
 Apify actors (TikTok, Instagram, Facebook) ┘          │                                  ▲                │
                               ├─ Gemini: embeddings + labels ────┘                ├─> agents (Supabase connector / REST)
                               └─ weekly brief (Mondays)                           └─> downstream app (claim/update asset status)
 Your computer: transcripts.py (YouTube captions)            Metricool (own analytics): connected, sync job NOT built
```
Configuration is **data, not code**: tables `regions`, `niches`, `settings`. Edit a row and the next run adapts.

## 3. What the database holds
| Area | Tables | Granularity / source |
|---|---|---|
| Videos | `videos`, `video_snapshots`, `channels`, `channel_snapshots` | YouTube + TikTok videos; one snapshot per video per poll (views, likes, comments, shares, saves) |
| Trends | `search_terms`, `search_term_snapshots`, `hashtags`, `hashtag_snapshots`, `audios` | Google "trending now" terms; TikTok hashtags (stage, momentum, popularity curve); TikTok sounds seen in videos |
| Text + search | `content_chunks` | titles, descriptions, captions, hooks, transcripts, trend headlines; 768-dim vectors + Spanish full-text |
| Watch lists | `niche_sources`, `apify_usage` | per-niche Instagram/Facebook/TikTok sources; ledger of estimated Apify spend |
| Visual understanding | `visual_analysis` | what Gemini *sees*: format, pacing, shots, text overlays, faces, setting, audio style |
| Understanding | `creative_analysis`, `briefs` | Gemini labels (hook type, format, topic, tone, CTA); weekly written brief + evidence |
| Organisation | `niches`, `video_niches`, `hashtag_niches`, `regions`, `settings` | what to follow and how videos map to it |
| Workflow state | `video_assets`, `v_video_status` | trending / ready / downloaded flags for a downstream app |
| Operations | `ingestion_runs`, `search_log`, `apify_usage` | health, search rotation, spend ledger |
Not populated (schema only): `ads`, `search_interest`; `is_own` content (needs Metricool sync).

## 4. Update schedule (UTC) and cost
| Job (workflow) | Cadence | Source | Writes | Limit / cost |
|---|---|---|---|---|
| YouTube (`youtube.yml`) | every 6 h | Data API: regional charts, re-poll of videos first seen < 7 days ago, 12 niche keyword searches per run | videos, snapshots, channels, niche links | quota 10,000/day (a search = 100) |
| Google Trends (`google-trends.yml`) | every 3 h | public RSS per region | terms, snapshots, chunks | free; ~10 newest terms per region |
| TikTok (`tiktok.yml`) | daily; hashtags daily, videos every 3 days, only regions with `tiktok = true` | Apify actor (Creative Center + Explore) | hashtags, snapshots, videos, sounds | `settings.apify_monthly_budget_usd` (4.8) enforced before each run |
| Social (`social.yml`) | every 12 h; a planner decides which jobs are due | Apify actors, cheap first: Instagram hashtags/accounts, Facebook Pages, growth re-polls of known videos (TikTok, Instagram, Facebook) | videos, snapshots, channels, niche links | shared monthly Apify budget (4.8); about $0.01 per Instagram niche run |
| Embeddings (`embeddings.yml`) | every 6 h | Gemini `gemini-embedding-001` (768 dims) | `content_chunks.embedding` | free tier rate limits; partial runs resume |
| Analysis (`analysis.yml`) | every 6 h | Gemini text + video models | text labels (150/run), visual analysis (8 videos/run), briefs on Mondays | free-tier limits; YouTube video ~8 h/day |
| Transcripts (`scripts/transcripts.py`) | manual / local scheduler | YouTube captions | hook + transcript chunks | cloud IPs are blocked: run at home |
Typical freshness: 3-6 h (a few jobs run late: GitHub schedules are best effort). **Querying** is on demand: agents use the Supabase connector or REST; the only scheduled readers are the labelling, embedding and brief jobs.

## 5. Limitations (read before trusting an answer)
1. **Coverage:** YouTube + Google Trends in every active region; TikTok only where `regions.tiktok = true`; Instagram hashtags/accounts and Facebook **Pages you list** via scraper actors (public content only). No X. `ads` is empty (no Meta Ad Library collector).
2. **TikTok is shallow:** Creative Center exposes ~45 hashtags per country (3 per industry); videos come from the Explore feed, a **non-targeted sample**, so Explore videos get growth curves only when they match a niche (they are then re-polled by URL); niche-targeted TikTok search exists but is **off by default** because it is the costly part; sound rankings no longer exist publicly (sound momentum is sample-based).
3. **YouTube:** the "most popular" chart skews to music/entertainment; each niche search returns at most 50 videos from the last 7 days; Shorts are inferred from duration (<= 180 s); hidden likes/subscribers appear as NULL.
4. **Short history:** collection began on the install date; growth needs >= 2 polls, "what works" needs weeks and >= 3 labelled videos per label. No backfill.
5. **Labels are unvalidated:** text labels see only title/caption/opening words. Visual features come from a separate Gemini pass over the video; for non-YouTube platforms it needs the scraper's media link, which expires or is blocked from cloud servers (not validated live), so some rows fall back to a single cover frame (`input_mode = cover_image`). Neither accuracy has been measured.
6. **Transcripts:** YouTube only, top performers only, best effort, depend on a person running a script locally.
7. **Own performance:** none until channels exist and a Metricool sync job is built.
8. **Google Trends:** a rolling window of ~10 terms with traffic *floors* ("200+"); no interest-over-time.
9. **Semantic search:** vectors exist, but embedding a *new free-text query* needs a bridge that is not built. Available today: keyword search and "more like this".
10. **Identity:** the same content or creator is not linked across platforms. `engagement_rate` and `views_per_sub` are not comparable across platforms; `views_per_sub` uses current subscriber counts.
11. **Tagging noise:** niche tags from keyword text matching are noisy; tags from `youtube_search` are reliable (see `video_niches.source`).
12. **Platform constraints:** free tiers (Apify credit, YouTube quota, Gemini rate limits, Supabase storage and pausing) and no point-in-time backups. Failures are visible only via GitHub emails and `ingestion_runs`.
13. **Instagram/Facebook specifics:** no follower counts (so no views-per-subscriber; a follower-independent trending test is used), Facebook has no hashtag search (niches need curated Pages), community scraper actors are cheap but unproven and change their output without notice (cheap-first with official fallback mitigates cost, not schema drift), and Meta's terms restrict automated collection.
14. **Security model:** one secret key with full access; no least-privilege role for downstream apps.

## 6. Gaps another agent could fill (highest value first)
1. Run the first labelling/brief cycles and **tune** `trending_*` thresholds against real distributions.
2. **Metricool sync:** copy your own posts' analytics (reach, impressions, watch time) into `videos.is_own` + `video_snapshots`.
3. **Validate Instagram/Facebook live:** run the social job, inspect `ingestion_runs` for `social_*` errors, and check that actor output maps to the right counts; curate Facebook Pages and Instagram accounts per niche.
4. **Semantic-search bridge** (Edge Function or small MCP server that embeds a query with `RETRIEVAL_QUERY` and calls `search_content`).
5. **Visual analysis quality:** check ~100 results by hand, find out which platforms actually yield `file` rather than `cover_image`, and add music/sound identification.
6. **Label evaluation:** hand-check ~100 labels, then adjust vocabularies (e.g. add `meme`, `cute_animals`).
7. **Monitoring + backups:** alert when no new snapshots for 12 h; scheduled exports.
8. **More sources:** Meta Ad Library / Instagram; Google interest-over-time (`search_interest`).
9. **Least-privilege Postgres role** (read views + two RPCs) for downstream apps.

## 7. Operating it
- Health: `select * from ingestion_runs where status = 'error' order by id desc;` and `select max(captured_at) from video_snapshots;`
- Cost: `select * from tiktok_cost_forecast();`
- Add a niche/region: insert a row (see `SCHEMA_HANDOFF.md`), then `select refresh_niche_links(60);`
- Rotate a key: replace the GitHub secret (Settings -> Secrets and variables -> Actions); nothing else changes.
