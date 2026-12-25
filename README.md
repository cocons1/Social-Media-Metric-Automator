# Short-form trend intelligence: Supabase + GitHub Actions

An open template that collects what is trending on **YouTube, Google Trends, TikTok, Instagram and Facebook** for the countries and **niches you choose**, measures which videos over-perform,
labels *how* they hook viewers (Gemini), and stores everything in **your own Supabase database** so you or an AI agent can ask:
*what is working, what is not, and what should I make next?* It runs on free tiers. Nothing here is hosted: **you bring your own accounts and keys.**

> No credentials, project URLs or data are in this repository. Every user runs their own copy against their own database.

## What you get
- Time-series snapshots of videos, channels, TikTok hashtags and Google trending terms.
- Outlier detection (views relative to channel size), growth velocity, rising hashtags, persistent search trends.
- Gemini labels per video (hook type, tone, format, topic, call to action) and a weekly written brief with video ideas.
- Instagram/Facebook discovery, growth tracking by URL, and Gemini visual analysis (format, pacing, shots, text overlays, faces).
- Text search (keyword + vector) and a ready/trending/downloaded status contract for a downstream app.
- Read `PROJECT_OVERVIEW.md` (architecture, schedules, **limitations**) and `SCHEMA_HANDOFF.md` (how to query and update it).

## Cost (free tiers, at default settings)
Supabase Free, GitHub Actions (private repo: ~2,000 free minutes/month; public repo: free), YouTube Data API (10,000 free units/day), Gemini API free tier, Apify Free plan ($5/month credit;
a built-in budget guard stops runs before the credit is exhausted). Check current free-tier terms before relying on them.

## Setup (about 30 minutes)
1. **Use this code in your own repo.** Fork it, or create a new repository and upload these files. *Private is recommended* (your niche strategy is your business). Keep the hidden `.github` folder.
2. **Create a Supabase project.** In the SQL editor run, in order: `sql/01_supabase_schema.sql`, `04_supabase_tiktok_migration.sql`, `06_supabase_embeddings_transcripts.sql`,
   `07_regions_niches_labels_briefs.sql`, `08_status_flags_and_downstream.sql`, `09_grants_service_role.sql`, then `10_social_coverage_and_visual.sql`.
3. **Add your niches.** Edit and run `sql/seed_example_niches.sql`. Regions are in the `regions` table (defaults: MX, US, ES, AR, CO; TikTok is on for `MX` only: edit to suit).
4. **Create keys:** YouTube Data API v3 key (Google Cloud; restrict it to that API), Apify API token, Gemini API key (Google AI Studio), and your Supabase **secret** key (Project Settings -> API Keys).
5. **Add them to GitHub:** Settings -> Secrets and variables -> Actions. Secrets: `SUPABASE_SERVICE_KEY`, `YOUTUBE_API_KEY`, `APIFY_TOKEN`, `GEMINI_API_KEY`. Variable: `SUPABASE_URL` (`https://<your-project-ref>.supabase.co`).
6. **Enable Actions** (forks start with workflows disabled), then run once by hand, in order: YouTube trends, Google Trends, TikTok trends, Social discovery, Embeddings, Analysis.
7. **Verify:** `select workflow, status, started_at from ingestion_runs order by id desc limit 20;` should show `ok` rows. Schedules then run on their own.
8. *(Optional)* Transcripts run on your own computer: `scripts/transcripts.py` (see the file header).

## Security: read this
- **Never commit keys or `.env` files.** Use GitHub Secrets only. If a key ever lands in a commit or chat, revoke and recreate it immediately.
- The Supabase secret key has **full database access**. It lives only in GitHub Secrets and your own server-side tools: never in a browser or mobile app.
- Row-level security is on for every table with no public policies. Do not add policies that expose data to the anon key unless you understand the consequences.
- Secrets are not exposed to workflows triggered from forks or pull requests. Scheduled workflows in *public* repositories are disabled after 60 days without repository activity.

## Instagram and Facebook: read before enabling
Both are collected by third-party scraper actors reading **public** pages. Meta's terms restrict automated collection and the legality of scraping public content is contested in some jurisdictions.
Use only public data, never log in, do not profile private individuals, honour takedown requests, and decide for yourself whether this is acceptable for your use. Facebook has no hashtag search, so add the public Pages you want per niche
(`niche_sources`). Cheap community actors are tried first and the official actor is the fallback; actor output formats change, so check `ingestion_runs` for `social_*` errors. Budget: `settings.apify_monthly_budget_usd`.

## Responsible use
Collected data is public-platform metadata, stored for your analysis. This project **does not download media.** Platform terms and copyright apply to anything you download or reuse;
reposting other people's videos without permission or a licence is infringement. Respect each API's terms and rate limits. You are responsible for your use.

## License
MIT (see `LICENSE`). No warranty.
