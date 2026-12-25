-- =====================================================================
--  Embeddings + transcripts migration (run after 01 and 04; idempotent)
--  Embedding model: Google gemini-embedding-001, 768 dimensions (free tier, multilingual).
--  NOTE: switching dimension wipes existing embeddings (they are re-created by the embed job).
-- =====================================================================

-- 1. vector(1536) -> vector(768)
do $$
begin
  if (select atttypmod from pg_attribute
      where attrelid = 'public.content_chunks'::regclass and attname = 'embedding') <> 768 then
    drop index if exists content_chunks_hnsw_idx;
    alter table content_chunks alter column embedding type vector(768) using null;
    update content_chunks set embedding_model = null;
  end if;
end $$;
create index if not exists content_chunks_hnsw_idx on content_chunks using hnsw (embedding vector_cosine_ops);

-- 2. write embeddings back in bulk
create or replace function set_chunk_embeddings(payload jsonb)
returns jsonb
language plpgsql
set search_path = public, extensions
as $$
declare n int := 0;
begin
  with x as (
    select * from jsonb_to_recordset(coalesce(payload->'items', '[]'::jsonb)) as q(id bigint, embedding jsonb)
  ), u as (
    update content_chunks c
       set embedding = (x.embedding::text)::vector,
           embedding_model = coalesce(payload->>'model', 'gemini-embedding-001')
      from x where c.id = x.id
    returning 1
  )
  select count(*) into n from u;
  return jsonb_build_object('embedded', n);
end $$;

-- 3. which videos deserve a transcript? (high performers first; skips ones already tried)
create or replace function videos_needing_transcripts(
  p_limit int default 25, p_days int default 14, p_min_views bigint default 5000
)
returns table (video_id bigint, platform_video_id text, title text, views_per_sub numeric, view_count bigint)
language sql stable
set search_path = public, extensions
as $$
  select v.id, v.platform_video_id, v.title, pf.views_per_sub, pf.view_count
  from v_video_perf pf
  join videos v on v.id = pf.video_id
  where v.platform = 'youtube'
    and pf.published_at >= now() - make_interval(days => p_days)
    and pf.view_count >= p_min_views
    and coalesce(v.extra->>'transcript_status', '') = ''
  order by pf.views_per_sub desc nulls last, pf.view_count desc
  limit p_limit
$$;

-- 4. store transcripts: a 'hook' chunk (first seconds) + 'transcript' chunks
-- payload = {items:[{platform_video_id, status:'ok'|'unavailable', language, hook, chunks:[text,...]}]}
create or replace function ingest_transcripts(payload jsonb)
returns jsonb
language plpgsql
set search_path = public, extensions
as $$
declare n_ok int := 0; n_na int := 0; n_chunks int := 0;
begin
  with x as (
    select * from jsonb_to_recordset(coalesce(payload->'items', '[]'::jsonb)) as q(
      platform_video_id text, status text, language text, hook text, chunks jsonb)
  ), upd as (
    update videos v
       set extra = v.extra || jsonb_build_object('transcript_status', coalesce(x.status, 'unavailable'),
                                                 'transcript_lang', x.language)
      from x
     where v.platform = 'youtube' and v.platform_video_id = x.platform_video_id
    returning v.id, coalesce(x.status, 'unavailable') as status, x.hook, x.chunks, x.language
  ), ins_hook as (
    insert into content_chunks (source_type, video_id, chunk_index, text, language, content_hash)
    select 'hook', u.id, 0, u.hook, u.language, md5('hook:' || u.id || ':' || u.hook)
    from upd u
    where u.status = 'ok' and nullif(btrim(u.hook), '') is not null
    on conflict (content_hash) do nothing
    returning 1
  ), ins_chunks as (
    insert into content_chunks (source_type, video_id, chunk_index, text, language, content_hash)
    select 'transcript', u.id, (c.ord - 1)::int, c.txt, u.language, md5('transcript:' || u.id || ':' || c.txt)
    from upd u
    cross join lateral jsonb_array_elements_text(
        case when jsonb_typeof(u.chunks) = 'array' then u.chunks else '[]'::jsonb end) with ordinality as c(txt, ord)
    where u.status = 'ok' and nullif(btrim(c.txt), '') is not null
    on conflict (content_hash) do nothing
    returning 1
  )
  select (select count(*) from upd where status = 'ok'),
         (select count(*) from upd where status <> 'ok'),
         (select count(*) from ins_hook) + (select count(*) from ins_chunks)
    into n_ok, n_na, n_chunks;

  insert into ingestion_runs (workflow, source, rows_affected)
  values ('transcripts', 'youtube_captions',
          jsonb_build_object('transcribed', n_ok, 'unavailable', n_na, 'new_chunks', n_chunks));
  return jsonb_build_object('transcribed', n_ok, 'unavailable', n_na, 'new_chunks', n_chunks);
end $$;

-- 5. let scripts record failures so they are visible in SQL
create or replace function log_ingestion_run(p_workflow text, p_source text, p_status text, p_error text default null)
returns void
language sql
set search_path = public, extensions
as $$
  insert into ingestion_runs (workflow, source, status, error) values (p_workflow, p_source, p_status, p_error)
$$;

-- 6. security: service key only
revoke all on function set_chunk_embeddings(jsonb)                      from public, anon, authenticated;
revoke all on function videos_needing_transcripts(int, int, bigint)      from public, anon, authenticated;
revoke all on function ingest_transcripts(jsonb)                         from public, anon, authenticated;
revoke all on function log_ingestion_run(text, text, text, text)         from public, anon, authenticated;
grant execute on function set_chunk_embeddings(jsonb)                    to service_role;
grant execute on function videos_needing_transcripts(int, int, bigint)   to service_role;
grant execute on function ingest_transcripts(jsonb)                      to service_role;
grant execute on function log_ingestion_run(text, text, text, text)      to service_role;
