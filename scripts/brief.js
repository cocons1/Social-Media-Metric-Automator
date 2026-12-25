// Weekly brief: turns the database evidence (trends, outliers, what works, your own results) into concrete
// video ideas and hooks, written by Gemini and stored in the `briefs` table. Runs on Mondays (UTC).
import { opt, rpc, run, sleep, geminiGenerate } from './lib.js';

const MODELS = [opt('GEMINI_BRIEF_MODEL', 'gemini-3.5-flash'), 'gemini-3.5-flash-lite', 'gemini-3.1-flash-lite'];
const FORCE = opt('FORCE_BRIEF', 'false') === 'true';

const SYSTEM = (lang) => `You are a short-form video strategist writing a weekly brief for a creator.
Use ONLY the JSON evidence provided. Never invent numbers, videos, hashtags, sounds or trends.
If a section is empty or the sample is small (n < 5), say so plainly and treat it as anecdotal.
Terms: views_per_sub = views divided by the channel's subscribers (above 1 means it travelled beyond the audience);
engagement_rate = (likes+comments+shares+saves)/views; "outliers" are the strongest views_per_sub performers.
Write in English, but write every video title and hook line in ${lang === 'es' ? 'Spanish (neutral Latin American)' : `the language with ISO code "${lang}"`}.
Keep it under 900 words, in Markdown, with exactly these sections:
## This week at a glance  (3 bullets)
## What is working - and what is not  (cite hook_type / tone / format numbers with their sample sizes)
## 5 video ideas  (each: working title; hook = the literal first line; format and length; why now = cite a specific evidence item; sound or hashtag to use if the evidence has one; one risk)
## Hashtags and sounds to ride
## Your results  (only if own_results is not empty; compare with the outliers)
## Data caveats`;

run('weekly_brief', async () => {
  if (!FORCE && new Date().getUTCDay() !== 1) return 'skipped (briefs are written on Mondays, or run manually with force)';
  await rpc('refresh_niche_links', { p_days: 60 });   // make sure niche tags are current before measuring the sample
  const due = await rpc('niches_needing_brief', { p_days: FORCE ? 0 : 6 });
  if (!Array.isArray(due) || due.length === 0) return 'no briefs due';

  const saved = [];
  for (const n of due) {
    const evidence = await rpc('brief_evidence', { p_niche_id: n.niche_id, p_region: n.region, p_days: 7 });
    const inScope = (evidence.sample && evidence.sample.videos_in_scope_last_14d) || 0;
    let body, model = null;
    if (n.niche_id && inScope < 5) {
      body = `# ${n.name}: not enough data yet\n\nOnly ${inScope} video(s) matched this niche in the last 14 days, which is too few for reliable conclusions.\n` +
        `Add keywords to the niche or wait for more collection runs, then ask for a new brief.`;
    } else {
      const res = await geminiGenerate(MODELS, {
        systemInstruction: { parts: [{ text: SYSTEM(n.language || 'es') }] },
        contents: [{ role: 'user', parts: [{ text: `Niche: ${n.name}\nRegion: ${n.region}\nEvidence (JSON):\n${JSON.stringify(evidence)}` }] }],
        generationConfig: { temperature: 0.7, maxOutputTokens: 4096 },
      });
      body = `# Weekly brief: ${n.name} (${n.region})\n\n${res.text}`;
      model = res.model;
      await sleep(5000);
    }
    const id = await rpc('save_brief', { p_niche_id: n.niche_id, p_region: n.region, p_model: model || 'none', p_body: body, p_evidence: evidence });
    saved.push({ niche: n.slug, brief_id: id, model });
  }
  return { saved };
});
