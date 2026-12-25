// Google Trends "Trending now" public RSS feed -> Supabase. Free, no API key.
import { opt, http, rpc, run, getConfig } from './lib.js';

const decode = (s) => s
  .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, '$1')
  .replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>')
  .replace(/&quot;/g, '"').replace(/&#39;|&apos;/g, "'").trim();
const tag = (s, name) => {
  const m = new RegExp('<' + name + '(?:\\s[^>]*)?>([\\s\\S]*?)</' + name + '>').exec(s);
  return m ? decode(m[1]) : null;
};
// "200+" -> 200, "50K+" -> 50000 (Google publishes a floor, not an exact count)
const traffic = (t) => {
  if (!t) return null;
  const m = /([\d.,]+)\s*([KMB])?/i.exec(t);
  if (!m) return null;
  const mult = { K: 1e3, M: 1e6, B: 1e9 }[(m[2] || '').toUpperCase()] || 1;
  return Math.round(parseFloat(m[1].replace(/,/g, '')) * mult);
};
const iso = (s) => { if (!s) return null; const d = new Date(s); return isNaN(d) ? null : d.toISOString(); };

export function parseFeed(xml) {
  return (xml.match(/<item>[\s\S]*?<\/item>/g) || []).map((it, i) => {
    const news = (it.match(/<ht:news_item>[\s\S]*?<\/ht:news_item>/g) || []).map((n) => ({
      title: tag(n, 'ht:news_item_title'), url: tag(n, 'ht:news_item_url'), source: tag(n, 'ht:news_item_source'),
    }));
    const t = tag(it, 'ht:approx_traffic');
    return {
      rank: i + 1, term: tag(it, 'title'), approx_traffic_text: t, approx_traffic: traffic(t),
      started_at: iso(tag(it, 'pubDate')), news, picture_url: tag(it, 'ht:picture'),
    };
  }).filter((x) => x.term);
}

run('google_trends_rss', async () => {
  const cfg = await getConfig();
  let geos = cfg.regions.filter((r) => r.trends).map((r) => r.code);
  if (!geos.length) geos = opt('TRENDS_GEOS', 'MX').split(',').map((s) => s.trim()).filter(Boolean);
  const captured_at = new Date().toISOString();
  const results = {}, failed = [];
  for (const geo of geos) {
    try {
      const xml = await http(`https://trends.google.com/trending/rss?geo=${encodeURIComponent(geo)}`,
        { headers: { 'User-Agent': 'Mozilla/5.0 (compatible; trend-intel/1.0)' } });
      if (typeof xml !== 'string' || !xml.includes('<rss')) throw new Error('not an RSS document');
      const items = parseFeed(xml);
      results[geo] = await rpc('ingest_trends_rss', { payload: { captured_at, geo, source: 'google_trends_rss', items } });
    } catch (e) {
      failed.push(`${geo}: ${e.message}`);
    }
  }
  if (failed.length === geos.length) throw new Error(`Google Trends failed for all geos - ${failed.join('; ')}`);
  if (failed.length) console.warn('partial failure:', failed.join('; '));
  return results;
});
