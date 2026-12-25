// TikTok trends via the Apify actor automation-lab/tiktok-trends-scraper -> Supabase.
// Which regions to fetch, how often, and the monthly Apify budget all come from Supabase
// (tables: regions, settings; function: plan_tiktok_jobs). Jobs that would exceed the budget are not started.
import { env, opt, http, rpc, run } from './lib.js';

const ACTOR = 'automation-lab~tiktok-trends-scraper';
const FORCE_ALL = opt('FORCE_ALL', 'false') === 'true';

const apify = (input) =>
  http(`https://api.apify.com/v2/acts/${ACTOR}/run-sync-get-dataset-items?clean=true`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${env('APIFY_TOKEN')}`, 'Content-Type': 'application/json' },
    body: JSON.stringify(input),
    retries: 0,            // paid runs: never retry automatically
    timeoutMs: 295000,     // Apify's synchronous endpoint allows up to 300s
  });

export function hashtagItems(rows) {
  return rows.filter((r) => r.type === 'hashtag' && r.name).map((r) => ({
    tag: r.name,
    rank: r.isFormalRanking ? r.rank : null,   // only TikTok's own overall rank; merged-list rows stay null
    post_count: r.publishedVideoCount ?? null,
    view_count: r.videoViews ?? null,
    industry: (r.industries && r.industries[0]) || null,
    extra: {
      trend: r.trend, trend_stage: r.trendStage, momentum_pct: r.momentumPct, peak_date: r.peakDate,
      popularity_curve: r.popularityCurve, industries: r.industries,
      list_rank: r.listRank, list_industry: r.listIndustry, run_position: r.rank, hashtag_id: r.hashtagId,
    },
  }));
}

export function videoItems(rows) {
  return rows.filter((r) => r.type === 'video' && r.videoId).map((r, i) => ({
    video_id: String(r.videoId), url: r.videoUrl || null, caption: r.videoDesc || r.name || null,
    published_at: r.videoCreatedAt || null, duration_s: r.durationSeconds ?? null,
    hashtags: r.hashtags || [], cover_url: r.videoCoverUrl || null,
    author_handle: r.authorHandle || null, author_name: r.authorName || null,
    author_followers: r.authorFollowerCount ?? null,
    sound_id: r.soundId ? String(r.soundId) : null, sound_name: r.soundName || null, sound_author: r.soundAuthor || null,
    views: r.playCount ?? null, likes: r.likeCountVideo ?? null, comments: r.commentCount ?? null,
    shares: r.shareCount ?? null, saves: r.collectCount ?? null,
    is_ad: !!r.isAd, source_order: r.rank ?? i + 1,
  }));
}

run('tiktok', async () => {
  const captured_at = new Date().toISOString();
  const jobs = await rpc('plan_tiktok_jobs', { p_force: FORCE_ALL });
  if (!Array.isArray(jobs) || jobs.length === 0) return { jobs: 'none due or affordable this month' };

  const out = {}, errors = [];
  for (const job of jobs) {
    const key = `${job.kind}_${job.region}`;
    try {
      if (job.kind === 'hashtag') {
        const rows = await apify({ trendType: 'hashtag', countryCode: job.region, period: job.period_days, maxResults: job.max_results });
        const items = hashtagItems(Array.isArray(rows) ? rows : []);
        const payload = { captured_at, country: job.region, period_days: job.period_days, items };
        if (!items.length) payload.error = `Apify returned no hashtag rows for ${job.region}/${job.period_days}d`;
        out[key] = await rpc('ingest_tiktok_hashtags', { payload });
        await rpc('log_apify_usage', { p_region: job.region, p_kind: 'hashtag', p_rows: items.length });
        if (!items.length) errors.push(payload.error);
      } else {
        const rows = await apify({ trendType: 'video', videoSource: 'explore', countryCode: job.region, period: 7, maxResults: job.max_results });
        const items = videoItems(Array.isArray(rows) ? rows : []);
        const payload = { captured_at, country: job.region, source: 'tiktok_explore', items };
        if (!items.length) payload.error = `Apify returned no video rows for ${job.region}`;
        out[key] = await rpc('ingest_tiktok_videos', { payload });
        await rpc('log_apify_usage', { p_region: job.region, p_kind: 'video', p_rows: items.length });
        if (!items.length) errors.push(payload.error);
      }
    } catch (e) {
      errors.push(`${key}: ${e.message}`);
      const fn = job.kind === 'hashtag' ? 'ingest_tiktok_hashtags' : 'ingest_tiktok_videos';
      await rpc(fn, { payload: { country: job.region, items: [], error: e.message.slice(0, 400) } }).catch(() => {});
    }
  }
  if (errors.length) throw new Error(errors.join(' | '));
  return out;
});
