// Instagram + Facebook (+ optional TikTok) niche discovery, and growth tracking for all three.
// What runs, how often and under which budget is decided in Supabase (plan_social_jobs); this file only executes it.
//  * discovery : niche hashtags (Instagram, TikTok) / watch-listed accounts (Instagram) / Pages (Facebook)
//  * tracking  : re-polls known niche videos by URL so view counts form growth curves
// Cheap community actors are tried first; the official actor is the fallback (see settings.actor_*).
import { opt, rpc, run, getConfig, apifyRun, asList } from './lib.js';

const FORCE = opt('FORCE_ALL', 'false') === 'true';
const num = (v) => { if (v === undefined || v === null || v === '') return null; const n = Number(v); return Number.isFinite(n) ? n : null; };
const nonNeg = (v) => { const n = num(v); return n !== null && n >= 0 ? n : null; };          // Instagram uses -1 for hidden likes
const tagsOf = (arr, text) => [...new Set([
  ...(Array.isArray(arr) ? arr.map((h) => (typeof h === 'string' ? h : h && (h.name || h.title)) || '') : []),
  ...((text || '').match(/#[\p{L}\p{N}_]+/gu) || []),
].map((h) => String(h).replace(/^#/, '').toLowerCase()).filter(Boolean))].slice(0, 30);
const isoOf = (v) => {
  if (v === undefined || v === null || v === '') return null;
  const d = typeof v === 'number' ? new Date(v < 1e12 ? v * 1000 : v) : new Date(v);
  return isNaN(d) ? null : d.toISOString();
};

// ---------------- normalisers (pure functions, unit-tested) ----------------
export function ttItems(rows) {
  return rows.filter((r) => r && r.id).map((r, i) => ({
    video_id: String(r.id), url: r.webVideoUrl || null, caption: r.text || null, published_at: r.createTimeISO || isoOf(r.createTime),
    duration_s: num(r.videoMeta && r.videoMeta.duration) !== null ? Math.round(num(r.videoMeta.duration)) : null,
    hashtags: tagsOf(r.hashtags, r.text), cover_url: (r.videoMeta && (r.videoMeta.coverUrl || r.videoMeta.originalCoverUrl)) || null,
    media_url: (r.videoMeta && r.videoMeta.downloadAddr) || (Array.isArray(r.mediaUrls) && r.mediaUrls[0]) || r.videoUrl || null, media_type: 'video',
    author_handle: (r.authorMeta && r.authorMeta.name) || null, author_name: (r.authorMeta && r.authorMeta.nickName) || null,
    author_followers: num(r.authorMeta && r.authorMeta.fans),
    sound_id: r.musicMeta && r.musicMeta.musicId ? String(r.musicMeta.musicId) : null,
    sound_name: (r.musicMeta && r.musicMeta.musicName) || null, sound_author: (r.musicMeta && r.musicMeta.musicAuthor) || null,
    views: num(r.playCount), likes: num(r.diggCount), comments: num(r.commentCount), shares: num(r.shareCount), saves: num(r.collectCount),
    is_ad: !!r.isAd, source_order: i + 1,
  }));
}

export function igItems(rows) {
  return rows.filter((r) => (r.shortCode || r.code) &&
      (r.videoUrl || r.videoPlayCount != null || r.videoViewCount != null || /video|reel|clip/i.test(String(r.type || r.productType || ''))))
    .map((r, i) => {
      const code = r.shortCode || r.code;
      const music = r.musicInfo || {};
      return {
        video_id: String(code), url: r.url || `https://www.instagram.com/reel/${code}/`, caption: r.caption || null,
        published_at: isoOf(r.timestamp || r.takenAt), duration_s: num(r.videoDuration) !== null ? Math.round(num(r.videoDuration)) : null,
        hashtags: tagsOf(r.hashtags, r.caption), cover_url: r.displayUrl || r.thumbnailUrl || null, media_url: r.videoUrl || null, media_type: 'video',
        author_handle: r.ownerUsername || null, author_name: r.ownerFullName || null, author_followers: num(r.ownerFollowersCount ?? r.followersCount),
        sound_id: music.audio_id ? String(music.audio_id) : null, sound_name: music.song_name || null, sound_author: music.artist_name || null,
        views: num(r.videoPlayCount ?? r.videoViewCount ?? r.playCount), likes: nonNeg(r.likesCount), comments: nonNeg(r.commentsCount),
        shares: num(r.sharesCount), saves: num(r.savesCount), is_ad: false, source_order: i + 1,
      };
    });
}

const fbIdFromUrl = (u) => { const m = /(?:reel|videos?|watch\/?\?v=|posts)\/?(?:[^/]*\/)?(\d{6,})/.exec(u || '') || /[?&]v=(\d{6,})/.exec(u || ''); return m ? m[1] : null; };
export function fbItems(rows) {
  return rows.map((r, i) => {
    const url = r.url || r.postUrl || r.reelUrl || r.facebookUrl || r.link || null;
    const id = fbIdFromUrl(url) || r.reelId || r.videoId || r.postId || r.post_id || r.id;
    const media = r.videoUrl || r.video_url || r.hdVideoUrl || r.sdVideoUrl || r.mp4Url || (typeof r.video === 'string' ? r.video : null) || null;
    const isVideo = media || r.isVideo || r.viewsCount != null || r.playCount != null || r.videoPostViewCount != null || /reel|video/i.test(url || '');
    if (!id || !isVideo) return null;
    const dur = num(r.duration ?? r.length ?? r.videoDuration ?? r.lengthSeconds);
    return {
      video_id: String(id), url, caption: r.text || r.message || r.caption || null,
      published_at: isoOf(r.time || r.timestamp || r.creation_time || r.creationTime || r.date),
      duration_s: dur !== null ? Math.round(dur > 3600 ? dur / 1000 : dur) : null,
      hashtags: tagsOf(r.hashtags, r.text || r.message || r.caption), cover_url: r.thumbnail || r.thumbnailUrl || r.image || null,
      media_url: media, media_type: 'video',
      author_handle: String(r.pageId || r.pageName || (r.user && r.user.name) || '') || null, author_name: r.pageName || (r.user && r.user.name) || null,
      author_followers: num(r.followers ?? r.pageFollowers ?? r.pageLikes), sound_id: null, sound_name: null, sound_author: null,
      views: num(r.viewsCount ?? r.playCount ?? r.videoPostViewCount ?? r.views),
      likes: num(r.likes ?? r.reactionsCount ?? r.topReactionsCount ?? r.reactions), comments: num(r.comments ?? r.commentsCount),
      shares: num(r.shares ?? r.sharesCount), saves: null, is_ad: false, source_order: i + 1,
    };
  }).filter(Boolean);
}

const NORMALISE = { tiktok: ttItems, instagram: igItems, facebook: fbItems };
const SETTING_FOR = (job) => job.platform === 'tiktok' ? 'actor_tiktok'
  : job.platform === 'facebook' ? 'actor_facebook'
  : job.kind === 'discovery' ? 'actor_instagram_hashtag' : 'actor_instagram_account';

export function buildInput(job) {
  const n = job.results_limit;
  if (job.platform === 'tiktok') {
    if (job.kind === 'track') return { postURLs: job.urls, shouldDownloadVideos: false };
    const input = { hashtags: job.hashtags, resultsPerPage: n, shouldDownloadVideos: false };
    if (job.queries && job.queries.length) { input.searchQueries = job.queries; input.searchSection = '/video'; }
    return input;
  }
  if (job.platform === 'instagram') {
    if (job.kind === 'discovery') return { hashtags: job.hashtags, resultsType: 'reels', resultsLimit: n };
    return { directUrls: job.urls, resultsType: 'posts', resultsLimit: job.kind === 'track' ? 1 : n };
  }
  return { startUrls: job.urls.map((url) => ({ url })), resultsLimit: job.kind === 'track' ? 1 : n };
}

run('social', async () => {
  const cfg = await getConfig();
  const jobs = await rpc('plan_social_jobs', { p_force: FORCE, p_ignore_budget: false });
  if (!Array.isArray(jobs) || !jobs.length) return { jobs: 'none due or affordable this month' };

  const captured_at = new Date().toISOString();
  const out = {}, errors = [];
  for (const job of jobs) {
    try {
      const configured = asList(cfg.settings[SETTING_FOR(job)]);
      const actors = [job.actor, ...configured.filter((a) => a !== job.actor)];
      const res = await apifyRun(actors, buildInput(job));
      const items = NORMALISE[job.platform](res.rows);
      const tracking = job.kind === 'track';
      const payload = {
        captured_at, platform: job.platform, source: `${job.platform}_${tracking ? 'tracked' : 'search'}`,
        country: tracking ? 'ALL' : job.region, niche_id: tracking ? null : job.niche_id,
        term: (job.hashtags || []).join(',') || job.niche_slug, items,
      };
      if (!items.length) payload.error = `${res.actor} returned ${res.rows.length} rows but none were videos (${job.job_key})`;
      // record the spend FIRST: the money is gone even if ingestion fails, and the budget guard must see it
      await rpc('log_social_usage', {
        p_platform: job.platform, p_kind: job.kind, p_rows: res.rows.length, p_niche_id: job.niche_id,
        p_actor: res.actor, p_terms: job.hashtags && job.hashtags.length ? job.hashtags : null,
      });
      out[job.job_key] = await rpc('ingest_social_videos', { payload });
      if (res.fallbackUsed) out[job.job_key].fallback_actor = res.actor;
      if (!items.length) errors.push(payload.error);
    } catch (e) {
      errors.push(`${job.job_key}: ${e.message}`);
      await rpc('ingest_social_videos', { payload: { platform: job.platform, source: `${job.platform}_search`, items: [], error: e.message.slice(0, 400) } }).catch(() => {});
    }
  }
  if (errors.length) throw new Error(errors.join(' | '));
  return out;
});
