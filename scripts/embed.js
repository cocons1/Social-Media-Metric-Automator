// Embeds new text chunks (titles, captions, hooks, transcripts, trend headlines) with Google's free
// gemini-embedding-001 model (multilingual, 768 dimensions) and stores them in Supabase.
import { env, opt, http, rpc, restGet, run } from './lib.js';

const MODEL = 'gemini-embedding-001';
const DIMS = 768;
const BATCH = 50;                                   // texts per API call
const MAX_PER_RUN = Number(opt('EMBED_MAX_PER_RUN', '600'));

const normalize = (v) => { const n = Math.sqrt(v.reduce((s, x) => s + x * x, 0)) || 1; return v.map((x) => +(x / n).toFixed(6)); };

async function embedBatch(texts) {
  const res = await http(`https://generativelanguage.googleapis.com/v1beta/models/${MODEL}:batchEmbedContents`, {
    method: 'POST',
    headers: { 'x-goog-api-key': env('GEMINI_API_KEY'), 'Content-Type': 'application/json' },
    body: JSON.stringify({
      requests: texts.map((t) => ({
        model: `models/${MODEL}`,
        content: { parts: [{ text: t }] },
        taskType: 'RETRIEVAL_DOCUMENT',
        outputDimensionality: DIMS,
      })),
    }),
    retries: 4,
    timeoutMs: 90000,
  });
  const out = res && res.embeddings;
  if (!Array.isArray(out) || out.length !== texts.length) throw new Error('Unexpected embedding response');
  return out.map((e) => normalize(e.values));
}

run('embeddings', async () => {
  let done = 0, stoppedEarly = null;
  while (done < MAX_PER_RUN) {
    const rows = await restGet(`content_chunks?select=id,text&embedding=is.null&order=id.asc&limit=${BATCH}`);
    if (!Array.isArray(rows) || rows.length === 0) break;
    let vectors;
    try {
      vectors = await embedBatch(rows.map((r) => r.text.slice(0, 6000)));
    } catch (e) {
      // free-tier rate limit or transient failure: keep what we have, the next run continues
      stoppedEarly = e.message;
      break;
    }
    await rpc('set_chunk_embeddings', { payload: { model: MODEL, items: rows.map((r, i) => ({ id: r.id, embedding: vectors[i] })) } });
    done += rows.length;
  }
  if (stoppedEarly && done === 0) throw new Error(stoppedEarly);
  return { embedded: done, stopped_early: stoppedEarly ? stoppedEarly.slice(0, 160) : null };
});
