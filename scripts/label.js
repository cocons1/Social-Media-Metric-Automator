// Labels videos (hook type, tone, content type, topic, call to action) with Gemini's free tier.
// It only sees TEXT metadata (title, caption, opening words, duration, hashtags), never the video itself.
import { opt, rpc, run, sleep, getConfig, setting, geminiGenerate } from './lib.js';

const MODELS = [opt('GEMINI_TEXT_MODEL', 'gemini-3.5-flash-lite'), 'gemini-3.1-flash-lite', 'gemini-2.5-flash-lite'];
const PAUSE_MS = 5000; // free tier allows ~15 requests/minute

export const HOOK_TYPES = ['question', 'bold_claim', 'story', 'pov', 'listicle', 'curiosity_gap', 'tutorial_promise',
  'before_after', 'challenge', 'relatable', 'direct_address', 'news_update', 'none_or_music', 'other'];
export const FORMATS = ['tutorial', 'list_tips', 'story_time', 'review_recommendation', 'comedy_skit', 'reaction_commentary',
  'vlog_day_in_life', 'news_info', 'music_lyrics', 'trailer_clip', 'product_demo', 'challenge_trend', 'other'];
export const TONES = ['funny', 'educational', 'emotional', 'inspirational', 'urgent', 'informative', 'provocative', 'relaxed', 'other'];
export const CTAS = ['follow', 'comment', 'link_or_buy', 'share_save', 'watch_next', 'none'];

const SYSTEM = `You label short-form videos for a content-strategy database.
You only see TEXT metadata (title, caption, opening words, duration, hashtags) - never the video itself.
For every input item return one object, using ONLY the allowed values.
Be conservative: when the evidence is thin choose "other" (or "none" for cta_type).
- hook_text: the attention-grabbing opening line, copied from the provided text (opening_words if present, else the title). Never invent text.
- hook_type: how the opening grabs attention.
- format: the kind of content, inferred from the text only.
- topic: 1-3 lowercase words, in the language of the content.
- tone, cta_type: as best as the text shows.
- language: ISO 639-1 code of the content. confidence: 0 to 1.`;

export const schema = {
  type: 'ARRAY',
  items: {
    type: 'OBJECT',
    properties: {
      id: { type: 'INTEGER' },
      hook_text: { type: 'STRING' },
      hook_type: { type: 'STRING', enum: HOOK_TYPES },
      format: { type: 'STRING', enum: FORMATS },
      topic: { type: 'STRING' },
      tone: { type: 'STRING', enum: TONES },
      cta_type: { type: 'STRING', enum: CTAS },
      language: { type: 'STRING' },
      confidence: { type: 'NUMBER' },
    },
    required: ['id', 'hook_text', 'hook_type', 'format', 'topic', 'tone', 'cta_type', 'language', 'confidence'],
  },
};

const chunk = (arr, n) => Array.from({ length: Math.ceil(arr.length / n) }, (_, i) => arr.slice(i * n, i * n + n));

run('creative_labels', async () => {
  const cfg = await getConfig();
  const batchSize = Number(setting(cfg, 'label_batch_size', 10));
  const maxPerRun = Number(setting(cfg, 'label_max_per_run', 150));

  const links = await rpc('refresh_niche_links', { p_days: 60 });      // keep niche tags current
  const rows = await rpc('videos_needing_labels', { p_limit: maxPerRun });
  if (!Array.isArray(rows) || rows.length === 0) return { labelled: 0, niche_links: links, note: 'nothing to label' };

  let labelled = 0, stopped = null, model = null;
  for (const batch of chunk(rows, batchSize)) {
    const input = batch.map((r) => ({
      id: r.video_id, platform: r.platform, title: r.title, caption: r.caption || null,
      opening_words: r.hook || null, duration_s: r.duration_s, hashtags: r.hashtags || [],
    }));
    try {
      const res = await geminiGenerate(MODELS, {
        systemInstruction: { parts: [{ text: SYSTEM }] },
        contents: [{ role: 'user', parts: [{ text: JSON.stringify(input) }] }],
        generationConfig: { responseMimeType: 'application/json', responseSchema: schema, temperature: 0.2, maxOutputTokens: 4096 },
      });
      model = res.model;
      let parsed = JSON.parse(res.text);
      if (!Array.isArray(parsed)) throw new Error('model did not return an array');
      const ok = new Set(batch.map((r) => r.video_id));
      parsed = parsed.filter((p) => ok.has(p.id)).map((p) => ({ ...p, video_id: p.id }));
      if (parsed.length) {
        const r = await rpc('ingest_creative_labels', { payload: { model, items: parsed } });
        labelled += r.labelled || 0;
      }
    } catch (e) {
      stopped = e.message.slice(0, 200);   // rate limit or bad output: keep progress, the next run continues
      break;
    }
    await sleep(PAUSE_MS);
  }
  if (stopped && labelled === 0) throw new Error(stopped);
  return { labelled, candidates: rows.length, model, niche_links: links, stopped_early: stopped };
});
