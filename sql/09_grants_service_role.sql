-- =====================================================================
--  09: Data API permissions for the secret key (role service_role)
--  Run LAST on a fresh project (after 01, 04, 06, 07, 08). Idempotent.
--  Why: new Supabase projects do not auto-grant table access to the Data API roles, so without this every
--  pipeline call fails with HTTP 403 / SQLSTATE 42501. anon and authenticated stay locked out on purpose.
-- =====================================================================
grant usage on schema public to service_role;
grant select, insert, update, delete on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to service_role;
alter default privileges in schema public grant select, insert, update, delete on tables to service_role;
alter default privileges in schema public grant usage, select on sequences to service_role;
