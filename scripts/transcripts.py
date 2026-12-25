"""
Fetch YouTube captions for the best-performing recent videos and store them in Supabase.

Run this on YOUR OWN COMPUTER (home internet connection). YouTube blocks most cloud servers,
including GitHub's, so this job cannot run in GitHub Actions.

Setup (once):
    pip install youtube-transcript-api requests
    create a file named .env next to this script's folder (see README) with:
        SUPABASE_URL=https://xxxx.supabase.co
        SUPABASE_SERVICE_KEY=...
Run:
    python scripts/transcripts.py            # up to 25 videos
    python scripts/transcripts.py 10         # up to 10 videos
"""
import os, re, sys, time, json, pathlib
import requests

HOOK_SECONDS = 8        # the "hook" = what is said in the first few seconds
CHUNK_CHARS = 900
MAX_CHUNKS = 20
PAUSE_SECONDS = 4       # be gentle: too many requests get even home IPs blocked


def load_env():
    p = pathlib.Path(__file__).resolve().parent.parent / ".env"
    if p.exists():
        for line in p.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                os.environ.setdefault(k.strip(), v.strip().strip('"').strip("'"))


def sb_headers():
    key = os.environ["SUPABASE_SERVICE_KEY"]
    h = {"apikey": key, "Content-Type": "application/json"}
    if not key.startswith("sb_"):
        h["Authorization"] = f"Bearer {key}"
    return h


def rpc(fn, body):
    url = os.environ["SUPABASE_URL"].rstrip("/") + f"/rest/v1/rpc/{fn}"
    r = requests.post(url, headers=sb_headers(), data=json.dumps(body), timeout=60)
    r.raise_for_status()
    return r.json() if r.text else None


def split_text(text, size=CHUNK_CHARS, max_chunks=MAX_CHUNKS):
    """Split on sentence/space boundaries into ~size-character chunks."""
    text = re.sub(r"\s+", " ", text).strip()
    chunks = []
    while text and len(chunks) < max_chunks:
        if len(text) <= size:
            chunks.append(text)
            break
        cut = max(text.rfind(". ", 0, size), text.rfind("? ", 0, size), text.rfind("! ", 0, size))
        if cut < size * 0.5:
            cut = text.rfind(" ", 0, size)
        if cut <= 0:
            cut = size
        chunks.append(text[: cut + 1].strip())
        text = text[cut + 1:].strip()
    return chunks


def build_item(video_id, snippets, language):
    """snippets: list of (start_seconds, text)."""
    hook = " ".join(t for s, t in snippets if s <= HOOK_SECONDS).strip()[:300]
    full = " ".join(t for _, t in snippets)
    return {
        "platform_video_id": video_id,
        "status": "ok",
        "language": language,
        "hook": hook,
        "chunks": split_text(full),
    }


def main():
    load_env()
    limit = int(sys.argv[1]) if len(sys.argv) > 1 else 25
    from youtube_transcript_api import YouTubeTranscriptApi

    targets = rpc("videos_needing_transcripts", {"p_limit": limit, "p_days": 14, "p_min_views": 5000}) or []
    print(f"{len(targets)} videos to process")
    api = YouTubeTranscriptApi()
    items = []
    for t in targets:
        vid = t["platform_video_id"]
        try:
            fetched = api.fetch(vid, languages=["es", "es-419", "es-MX", "en"])
            snippets = [(float(s.start), s.text) for s in fetched]
            items.append(build_item(vid, snippets, getattr(fetched, "language_code", None)))
            print("  ok         ", vid, (t.get("title") or "")[:50])
        except Exception as e:  # classify by name so it works across library versions
            name = type(e).__name__
            if name in ("RequestBlocked", "IpBlocked"):
                print("  YouTube is blocking this connection; stopping. Try again later (or from another network).")
                break
            if name in ("TranscriptsDisabled", "NoTranscriptFound", "VideoUnavailable", "VideoUnplayable", "AgeRestricted"):
                items.append({"platform_video_id": vid, "status": "unavailable"})
                print("  no captions", vid)
            else:
                print("  skipped    ", vid, name)   # network hiccup: try again next time
        time.sleep(PAUSE_SECONDS)

    if items:
        print(rpc("ingest_transcripts", {"payload": {"items": items}}))
    else:
        print("nothing to save")


if __name__ == "__main__":
    main()
