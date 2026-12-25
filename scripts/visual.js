// Visual analysis: Gemini watches the video and records objective features (format, pacing, shots, text overlays,
// faces, setting, audio style...). YouTube is analysed by URL (free tier: 8 h of YouTube video per day). Other platforms
// need the video FILE, taken from the scraper's media link (links expire, so refreshed links from growth tracking help).
// If a file cannot be fetched, the cover image is analysed instead (a reduced set of features, flagged input_mode = cover_image).
import { opt, rpc, run, sleep, getConfig, setting, geminiGenerate } from './lib.js';

const MODELS = [opt('GEMINI_VIDEO_MODEL', 'gemini-3.5-flash'), 'gemini-3.6-flash', 'gemini-3.5-flash-lite'];
const PAUSE_MS = 6000;
const UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36';

const FORMATS = ['talking_head', 'voiceover_broll', 'screen_recording', 'skit_acted', 'tutorial_demo', 'text_on_screen', 'compilation',
  'animation', 'product_showcase', 'pov', 'interview', 'reaction', 'dance_trend', 'slideshow', 'other'];
const PEOPLE = ['none', 'one', 'two_plus', 'crowd'];
const SETTINGS = ['home_indoors', 'kitchen', 'outdoors', 'studio', 'car', 'workplace', 'gym', 'nature', 'abstract_graphic', 'other'];
const AUDIO = ['original_speech', 'trending_music', 'voiceover_with_music', 'sound_effects_only', 'silence', 'other'];
const QUALITY = ['low_fi_ugc', 'polished_ugc', 'professional'];
const PACING = ['slow', 'medium', 'fast', 'very_fast'];

const S = (extra = {}) => ({ type: 'STRING', ...extra });
const B = { type: 'BOOLEAN' };
export const VIDEO_SCHEMA = {
  type: 'OBJECT',
  properties: {
    format: S({ enum: FORMATS }), hook_visual: S(), first_3s_has_face: B, first_3s_text_overlay: B,
    pacing: S({ enum: PACING }), shot_count: { type: 'INTEGER' }, has_text_overlay: B, has_burned_in_captions: B,
    people_on_screen: S({ enum: PEOPLE }), setting: S({ enum: SETTINGS }), audio_style: S({ enum: AUDIO }),
    speech_present: B, music_present: B, spoken_language: S(), production_quality: S({ enum: QUALITY }),
    visual_cta: S(), main_subjects: { type: 'ARRAY', items: S() }, summary: S(), confidence: { type: 'NUMBER' },
  },
  required: ['format', 'hook_visual', 'pacing', 'shot_count', 'has_text_overlay', 'people_on_screen', 'setting', 'audio_style',
    'production_quality', 'main_subjects', 'summary', 'confidence'],
};
export const IMAGE_SCHEMA = {
  type: 'OBJECT',
  properties: {
    format: S({ enum: FORMATS }), first_3s_has_face: B, has_text_overlay: B, people_on_screen: S({ enum: PEOPLE }),
    setting: S({ enum: SETTINGS }), production_quality: S({ enum: QUALITY }), main_subjects: { type: 'ARRAY', items: S() },
    summary: S(), confidence: { type: 'NUMBER' },
  },
  required: ['format', 'has_text_overlay', 'people_on_screen', 'setting', 'production_quality', 'main_subjects', 'summary', 'confidence'],
};

const VIDEO_PROMPT = `Describe this short video OBJECTIVELY for a content-strategy database. Do not judge quality or predict performance.
- hook_visual: what is shown or happens in the first 3 seconds (one sentence, factual).
- shot_count: your best estimate of the number of distinct shots/cuts in the whole video.
- pacing: slow (long takes), medium, fast, very_fast (cuts every ~1 second or less).
- has_text_overlay / has_burned_in_captions: on-screen text added in editing / subtitles burned into the video.
- audio_style: what the soundtrack is. visual_cta: any on-screen call to action text, else empty.
- main_subjects: up to 4 short lowercase nouns (e.g. cat, baby, hands, phone screen). summary: <= 200 characters, factual.
- confidence: 0 to 1. If unsure of a field choose "other" or the most conservative value.`;
const IMAGE_PROMPT = `You see ONE cover frame of a short video. Describe only what is visible, objectively. You cannot know pacing or audio, so they are not requested.
format = your best guess of the video format from this frame; confidence should be low (below 0.5) because it is a single frame.`;

async function fetchMedia(url, platform, maxBytes) {
  const referer = { tiktok: 'https://www.tiktok.com/', instagram: 'https://www.instagram.com/', facebook: 'https://www.facebook.com/' }[platform];
  const res = await fetch(url, { headers: { 'User-Agent': UA, ...(referer ? { Referer: referer } : {}) }, redirect: 'follow', signal: AbortSignal.timeout(60000) });
  if (!res.ok) throw new Error(`media HTTP ${res.status}`);
  const mime = (res.headers.get('content-type') || '').split(';')[0].trim().toLowerCase();
  if (mime.startsWith('text/') || mime.includes('json')) throw new Error(`not media (${mime})`);
  const declared = Number(res.headers.get('content-length') || 0);
  if (declared && declared > maxBytes) throw new Error('too_large');
  const buf = Buffer.from(await res.arrayBuffer());
  if (buf.length > maxBytes) throw new Error('too_large');
  return { buf, mime: mime.startsWith('video/') || mime.startsWith('image/') ? mime : 'video/mp4' };
}

async function ask(parts, schema) {
  const body = (withRes) => ({
    contents: [{ role: 'user', parts }],
    generationConfig: { responseMimeType: 'application/json', responseSchema: schema, temperature: 0.1, maxOutputTokens: 2048,
      ...(withRes ? { mediaResolution: 'MEDIA_RESOLUTION_LOW' } : {}) },
  });
  let res;
  try { res = await geminiGenerate(MODELS, body(true)); }
  catch (e) { if (e.status === 400 && /media_?resolution/i.test(e.message)) res = await geminiGenerate(MODELS, body(false)); else throw e; }
  return { data: JSON.parse(res.text), model: res.model };
}

export function toItem(video, mode, data, model) {
  const shots = Number.isFinite(data.shot_count) && data.shot_count > 0 ? data.shot_count : null;
  return {
    video_id: video.video_id, status: 'ok', model, input_mode: mode, format: data.format, hook_visual: data.hook_visual || null,
    first_3s_has_face: data.first_3s_has_face ?? null, first_3s_text_overlay: data.first_3s_text_overlay ?? null,
    pacing: data.pacing || null, shot_count: shots,
    avg_shot_seconds: shots && video.duration_s ? Math.round((video.duration_s / shots) * 100) / 100 : null,
    has_text_overlay: data.has_text_overlay ?? null, has_burned_in_captions: data.has_burned_in_captions ?? null,
    people_on_screen: data.people_on_screen || null, setting: data.setting || null, audio_style: data.audio_style || null,
    speech_present: data.speech_present ?? null, music_present: data.music_present ?? null, spoken_language: data.spoken_language || null,
    production_quality: data.production_quality || null, visual_cta: data.visual_cta || null,
    main_subjects: Array.isArray(data.main_subjects) ? data.main_subjects.slice(0, 6) : [], summary: data.summary || null,
    confidence: typeof data.confidence === 'number' ? data.confidence : null,
  };
}

run('visual_analysis', async () => {
  const cfg = await getConfig();
  const maxRun = Number(setting(cfg, 'visual_max_per_run', 8));
  const maxBytes = Number(setting(cfg, 'visual_max_file_mb', 14)) * 1024 * 1024;
  const rows = await rpc('videos_needing_visual', { p_limit: maxRun });
  if (!Array.isArray(rows) || !rows.length) return { analysed: 0, note: 'nothing to analyse' };

  const items = [];
  let model = null, stoppedRate = null;
  for (const v of rows) {
    try {
      let result;
      if (v.platform === 'youtube') {
        const r = await ask([{ file_data: { file_uri: v.url } }, { text: VIDEO_PROMPT }], VIDEO_SCHEMA);
        result = toItem(v, 'youtube_url', r.data, r.model); model = r.model;
      } else {
        let media = null, why = null;
        if (v.media_url) { try { media = await fetchMedia(v.media_url, v.platform, maxBytes); } catch (e) { why = e.message; } } else why = 'no media link';
        if (media && media.mime.startsWith('video/')) {
          const r = await ask([{ inline_data: { mime_type: media.mime, data: media.buf.toString('base64') } }, { text: VIDEO_PROMPT }], VIDEO_SCHEMA);
          result = toItem(v, 'file', r.data, r.model); model = r.model;
        } else if (v.cover_url) {
          const img = await fetchMedia(v.cover_url, v.platform, 5 * 1024 * 1024).catch((e) => { throw new Error(`${why || 'video unavailable'}; cover: ${e.message}`); });
          const r = await ask([{ inline_data: { mime_type: img.mime.startsWith('image/') ? img.mime : 'image/jpeg', data: img.buf.toString('base64') } }, { text: IMAGE_PROMPT }], IMAGE_SCHEMA);
          result = toItem(v, 'cover_image', r.data, r.model); model = r.model;
          Object.assign(result, { pacing: null, shot_count: null, avg_shot_seconds: null, audio_style: null, speech_present: null, music_present: null, hook_visual: null });
        } else {
          throw new Error(why || 'no media');
        }
      }
      items.push(result);
    } catch (e) {
      if (e.status === 429) { stoppedRate = e.message.slice(0, 160); break; }       // free-tier limit: stop, resume next run
      items.push({ video_id: v.video_id, status: 'failed', error: e.message.slice(0, 250), model, input_mode: null });
    }
    await sleep(PAUSE_MS);
  }
  const saved = items.length ? await rpc('ingest_visual_analysis', { payload: { model, items } }) : { analysed: 0 };
  if (!items.length && stoppedRate) throw new Error(stoppedRate);
  return { ...saved, attempted: rows.length, stopped_early: stoppedRate };
});
