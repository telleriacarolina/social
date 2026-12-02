-- Minimal isolated Supabase Auth schema for account-change limit CI tests.
-- This runs only against the PostgreSQL service created by GitHub Actions.

DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    EXECUTE 'CREATE ROLE anon NOLOGIN';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    EXECUTE 'CREATE ROLE authenticated NOLOGIN';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    EXECUTE 'CREATE ROLE service_role NOLOGIN';
  END IF;
END
$roles$;

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE SCHEMA auth;

-- Support both Supabase JWT claim formats in isolated CI.
CREATE OR REPLACE FUNCTION auth.uid()
RETURNS uuid
LANGUAGE sql
STABLE
AS $function$
  SELECT coalesce(
    nullif(current_setting('request.jwt.claim.sub', true), ''),
    nullif(
      (nullif(current_setting('request.jwt.claims', true), '')::jsonb)
        ->> 'sub',
      ''
    )
  )::uuid;
$function$;

CREATE TABLE auth.users (
  id uuid PRIMARY KEY,
  email text,
  encrypted_password text
);

-- auth.uid() is defined above; avoid redefining it here.
