-- Minimal isolated Supabase-compatible Auth and Vault fixtures.
-- This file is intended only for the disposable PostgreSQL CI service.

DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'anon') THEN
    CREATE ROLE anon NOLOGIN;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'service_role') THEN
    CREATE ROLE service_role NOLOGIN;
  END IF;
END
$roles$;

CREATE SCHEMA extensions;
CREATE EXTENSION pgcrypto WITH SCHEMA extensions;

CREATE SCHEMA auth;
CREATE SCHEMA vault;
CREATE SCHEMA storage;
CREATE SCHEMA account_security AUTHORIZATION postgres;

-- Support Supabase's JWT subject lookup used by auth.uid().
CREATE OR REPLACE FUNCTION auth.uid()
RETURNS uuid
LANGUAGE sql
STABLE
AS $function$
  SELECT coalesce(
    nullif(
      pg_catalog.current_setting('request.jwt.claim.sub', true),
      ''
    ),
    nullif(
      (
        nullif(
          pg_catalog.current_setting('request.jwt.claims', true),
          ''
        )::jsonb
      ) ->> 'sub',
      ''
    )
  )::uuid;
$function$;

CREATE TABLE auth.users (
  id uuid PRIMARY KEY,
  email text,
  created_at timestamptz,
  updated_at timestamptz
);

-- Minimal application tables needed by the restrictive RLS policies in
-- the account-deletion grace-period migration.
CREATE TABLE public.profiles (
  id uuid PRIMARY KEY
);

CREATE TABLE storage.objects (
  id uuid PRIMARY KEY,
  bucket_id text,
  name text,
  owner_id text,
  version text,
  archived_at timestamptz,
  is_versioned boolean NOT NULL DEFAULT false,
  is_delete_marker boolean NOT NULL DEFAULT false
);

-- Minimal Vault fixture used by the account-deletion migration.
-- The real Supabase Vault implementation is not installed in this CI DB.
CREATE TABLE vault.decrypted_secrets (
  name text PRIMARY KEY,
  decrypted_secret text NOT NULL
);

ALTER TABLE vault.decrypted_secrets OWNER TO postgres;

CREATE OR REPLACE FUNCTION vault.create_secret(
  p_secret text,
  p_name text,
  p_description text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_id uuid := extensions.gen_random_uuid();
BEGIN
  INSERT INTO vault.decrypted_secrets (
    name,
    decrypted_secret
  )
  VALUES (
    p_name,
    p_secret
  );

  RETURN v_id;
END;
$function$;

ALTER FUNCTION vault.create_secret(text, text, text)
  OWNER TO postgres;

REVOKE ALL ON TABLE vault.decrypted_secrets
  FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION vault.create_secret(text, text, text)
  FROM PUBLIC, anon, authenticated, service_role;
