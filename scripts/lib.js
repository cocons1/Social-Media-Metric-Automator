// Shared helpers: HTTP with retries, Supabase RPC calls, error logging.
export const env = (k) => {
  const v = process.env[k];
  if (!v) throw new Error(`Missing environment variable ${k}`);
  return v;
};
export const opt = (k, d) => (process.env[k] && process.env[k].trim() !== '' ? process.env[k] : d);

const RETRY = [429, 500, 502, 503, 504];
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export async function http(url, { method = 'GET', headers = {}, body, retries = 3, timeoutMs = 60000 } = {}) {
  let last;
  for (let i = 0; i <= retries; i++) {
    try {
      const res = await fetch(url, { method, headers, body, signal: AbortSignal.timeout(timeoutMs) });
      const text = await res.text();
      if (res.ok) {
        try { return JSON.parse(text); } catch { return text; }
      }
      // never print the query string: it can contain API keys
      last = new Error(`${method} ${url.split('?')[0]} -> HTTP ${res.status}: ${text.slice(0, 300)}`);
      last.status = res.status;
      if (!RETRY.includes(res.status)) throw last;
    } catch (e) {
      last = e;
      if (e.status && !RETRY.includes(e.status)) throw e;
    }
    if (i < retries) await sleep(2000 * 2 ** i);
  }
  throw last;
}

function sbHeaders() {
  const key = env('SUPABASE_SERVICE_KEY');
  const h = { apikey: key, 'Content-Type': 'application/json' };
  if (!key.startsWith('sb_')) h.Authorization = `Bearer ${key}`; // legacy JWT keys need both headers
  return h;
}
const base = () => env('SUPABASE_URL').replace(/\/+$/, '');

export const rpc = (fn, body) =>
  http(`${base()}/rest/v1/rpc/${fn}`, { method: 'POST', headers: sbHeaders(), body: JSON.stringify(body) });

export const restGet = (path) => http(`${base()}/rest/v1/${path}`, { headers: sbHeaders() });

export async function logRun(workflow, source, status, error) {
  try { await rpc('log_ingestion_run', { p_workflow: workflow, p_source: source, p_status: status, p_error: error }); }
  catch { /* logging must never mask the real error */ }
}

// Runs a job; on failure records it in ingestion_runs and fails the GitHub run (so you get an email).
export function run(name, fn) {
  return fn()
    .then((r) => console.log(`${name}: ok`, JSON.stringify(r)))
    .catch(async (e) => {
      console.error(`${name}: FAILED - ${e.message}`);
      await logRun(name, null, 'error', String(e.message).slice(0, 500));
      process.exitCode = 1;
    });
}

// ---- tracking configuration lives in Supabase (tables: regions, niches, settings) -----------------
export async function getConfig() {
  const c = (await rpc('get_tracking_config', {})) || {};
  return { regions: c.regions || [], niches: c.niches || [], settings: c.settings || {} };
}
export const setting = (cfg, key, dflt) => {
  const v = cfg.settings[key];
  return v === undefined || v === null ? dflt : v;
};

// ---- Gemini text generation with model fallback (model names change over time) ---------------------
export async function geminiGenerate(models, body) {
  let last;
  for (const model of models) {
    try {
      const res = await http(`https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent`, {
        method: 'POST',
        headers: { 'x-goog-api-key': env('GEMINI_API_KEY'), 'Content-Type': 'application/json' },
        body: JSON.stringify(body),
        retries: 5,            // free tier: per-minute limits clear within ~40s; backoff is 2,4,8,16,32s
        timeoutMs: 120000,
      });
      const cand = res && res.candidates && res.candidates[0];
      const text = cand && cand.content && cand.content.parts ? cand.content.parts.map((p) => p.text || '').join('') : '';
      if (!text) throw new Error(`Empty response from ${model} (${(cand && cand.finishReason) || (res && res.promptFeedback && res.promptFeedback.blockReason) || 'no reason given'})`);
      return { text, model };
    } catch (e) {
      last = e;
      if (e.status === 404 || (e.status === 400 && /model/i.test(e.message))) continue; // try the next model name
      throw e;
    }
  }
  throw last;
}

// ---- Apify with cheap-first actor fallback -----------------------------------------------------------
export const asList = (v) => (Array.isArray(v) ? v : v ? [v] : []);

// Tries each actor in order; moves on when one errors or returns no usable rows. Paid runs are never retried
// against the SAME actor. Returns the rows plus the actor that produced them (used for cost logging).
export async function apifyRun(actors, input, { timeoutMs = 295000 } = {}) {
  const list = asList(actors);
  if (!list.length) throw new Error('no Apify actor configured');
  let last;
  for (const actor of list) {
    try {
      const rows = await http(`https://api.apify.com/v2/acts/${actor.replace('/', '~')}/run-sync-get-dataset-items?clean=true`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${env('APIFY_TOKEN')}`, 'Content-Type': 'application/json' },
        body: JSON.stringify(input), retries: 0, timeoutMs,
      });
      const good = (Array.isArray(rows) ? rows : []).filter((r) => r && typeof r === 'object' && !r.error && !r.errorMessage);
      if (!good.length) { last = new Error(`${actor}: no usable rows`); continue; }
      return { rows: good, actor, fallbackUsed: actor !== list[0] };
    } catch (e) {
      last = new Error(`${actor}: ${e.message}`);
    }
  }
  throw last;
}
