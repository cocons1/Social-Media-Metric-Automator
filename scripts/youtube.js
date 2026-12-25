// YouTube Data API -> Supabase.
//  * regional "most popular" charts (1 quota unit each)
//  * re-polls recently discovered videos to build growth curves
//  * niche keyword searches (100 units each, rotated within a daily budget)
// Regions, niches and budgets are read from Supabase tables, so you change them without touching code.
import { env, opt, http, rpc, run, getConfig, setting } from './lib.js';

const API = 'https://www.googleapis.com/youtube/v3';
const yt = (path, params) => {
  const q = new URLSearchParams();
  for (const [k, v] of Object.entries({ ...params, key: env('YOUTUBE_API_KEY') })) if (v !== undefined && v !== null) q.set(k, String(v));
  return http(`${API}/${path}?${q}`);
};

const num = (v) => (v === undefined || v === null || v === '' ? null : Number(v));
const dur = (s) => {
  const m = /^P(?:(\d+)D)?T?(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?$/.exec(s || '');
  return m ? (+m[1] || 0) * 86400 + (+m[2] || 0) * 3600 + (+m[3] || 0) * 60 + (+m[4] || 0) : null;
};

export function normalize(it, region, source, rank) {
  const sn = it.snippet || {}, st = it.statistics || {}, cd = it.contentDetails || {};
  const text = `${sn.title || ''} ${sn.description || ''}`;
  const hashtags = [...new Set((text.match(/#[\p{L}\p{N}_]+/gu) || []).map((h) => h.slice(1).toLowerCase()))].slice(0, 30);
  return {
    video: {
      platform_video_id: it.id, platform_channel_id: sn.channelId,
      url: `https://www.youtube.com/watch?v=${it.id}`,
      title: sn.title || null, description: (sn.description || '').slice(0, 4000) || null,
      published_at: sn.publishedAt || null, duration_s: dur(cd.duration),
      language: sn.defaultAudioLanguage || sn.defaultLanguage || null,
      category_id: sn.categoryId || null, hashtags, tags: (sn.tags || []).slice(0, 30),
      thumbnail_url: (sn.thumbnails && (sn.thumbnails.high || sn.thumbnails.medium || {}).url) || null,
      first_seen_region: region === 'ALL' ? null : region,
    },
    snap: {
      platform_video_id: it.id, source, region, chart_rank: rank,
      view_count: num(st.viewCount), like_count: num(st.likeCount), comment_count: num(st.commentCount),
    },
  };
}

const chunk = (arr, n) => Array.from({ length: Math.ceil(arr.length / n) }, (_, i) => arr.slice(i * n, i * n + n));

run('youtube_ingest', async () => {
  const cfg = await getConfig();
  let regions = cfg.regions.filter((r) => r.youtube).map((r) => r.code);
  if (!regions.length) regions = opt('YT_REGIONS', 'MX').split(',').map((s) => s.trim()).filter(Boolean);

  const captured_at = new Date().toISOString();
  const videos = [], snapshots = [], seen = new Set();

  // 1) regional most-popular charts
  for (const region of regions) {
    const r = await yt('videos', { part: 'snippet,contentDetails,statistics', chart: 'mostPopular', regionCode: region, maxResults: 50 });
    (r.items || []).forEach((it, i) => {
      const n = normalize(it, region, 'yt_most_popular', i + 1);
      videos.push(n.video); snapshots.push(n.snap); seen.add(it.id);
    });
  }

  // 2) re-poll recently discovered videos (growth curves)
  const tracked = await rpc('videos_to_track', { p_limit: 50, p_max_age_days: 7 });
  const trackIds = (Array.isArray(tracked) ? tracked : []).map((r) => r.platform_video_id).filter((id) => id && !seen.has(id)).slice(0, 50);
  if (trackIds.length) {
    const r = await yt('videos', { part: 'snippet,contentDetails,statistics', id: trackIds.join(','), maxResults: 50 });
    (r.items || []).forEach((it) => {
      const n = normalize(it, 'ALL', 'yt_tracked', null);
      videos.push(n.video); snapshots.push(n.snap); seen.add(it.id);
    });
  }

  // 3) niche keyword searches (rotating, quota-budgeted)
  const plan = await rpc('plan_youtube_searches', { p_limit: Number(setting(cfg, 'youtube_searches_per_run', 12)) });
  const hits = [];
  let quotaExhausted = false;
  for (const s of Array.isArray(plan) ? plan : []) {
    if (quotaExhausted) break;
    try {
      const r = await yt('search', {
        part: 'snippet', type: 'video', q: s.keyword, regionCode: s.region, relevanceLanguage: s.language,
        order: 'viewCount', publishedAfter: new Date(Date.now() - s.window_days * 86400000).toISOString(),
        videoDuration: s.duration === 'any' ? undefined : s.duration, maxResults: 50,
      });
      hits.push({ s, ids: (r.items || []).map((i) => i.id && i.id.videoId).filter(Boolean) });
    } catch (e) {
      if (/quota/i.test(e.message)) quotaExhausted = true;
      else console.warn(`search failed (${s.keyword}/${s.region}): ${e.message}`);
    }
  }
  const searchItems = new Map();
  const wanted = [...new Set(hits.flatMap((h) => h.ids))];
  for (const ids of chunk(wanted, 50)) {
    const r = await yt('videos', { part: 'snippet,contentDetails,statistics', id: ids.join(','), maxResults: 50 });
    (r.items || []).forEach((it) => searchItems.set(it.id, it));
  }
  const links = [], searches = [];
  for (const { s, ids } of hits) {
    searches.push({ niche_id: s.niche_id, keyword: s.keyword, region: s.region, results: ids.length });
    ids.forEach((id, i) => {
      const it = searchItems.get(id);
      if (!it) return;
      const n = normalize(it, s.region, 'yt_search', i + 1);
      videos.push(n.video); snapshots.push(n.snap);
      links.push({ platform_video_id: id, niche_id: s.niche_id, term: s.keyword });
    });
  }

  // 4) channels (subscriber counts power the views-per-subscriber outlier metric)
  const chanIds = [...new Set(videos.map((v) => v.platform_channel_id).filter(Boolean))];
  const channels = [];
  for (const ids of chunk(chanIds, 50)) {
    const r = await yt('channels', { part: 'snippet,statistics', id: ids.join(','), maxResults: 50 });
    (r.items || []).forEach((c) => {
      const st = c.statistics || {}, sn = c.snippet || {};
      channels.push({
        platform_channel_id: c.id, handle: sn.customUrl || null, title: sn.title || null, country: sn.country || null,
        subscriber_count: st.hiddenSubscriberCount ? null : num(st.subscriberCount),
        hidden_subscriber_count: !!st.hiddenSubscriberCount,
        video_count: num(st.videoCount), view_count: num(st.viewCount),
      });
    });
  }

  if (!videos.length) throw new Error('YouTube returned no videos');
  const ingest = await rpc('ingest_youtube_batch', { payload: { captured_at, channels, videos, snapshots } });
  const logged = searches.length ? await rpc('record_youtube_searches', { payload: { searches, links } }) : null;
  return { regions, ingest, niche_searches: searches.length, quota_exhausted: quotaExhausted, logged };
});
