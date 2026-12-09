\set ON_ERROR_STOP on

-- Isolated PostgreSQL 17 fixture for D7-3 migrations.
-- Never run this fixture against production.

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
        CREATE ROLE anon NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
        CREATE ROLE authenticated NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
        CREATE ROLE service_role NOLOGIN;
    END IF;
END
$$;

CREATE SCHEMA IF NOT EXISTS auth;
CREATE SCHEMA IF NOT EXISTS private;

CREATE TABLE auth.users (
    id uuid PRIMARY KEY
);

CREATE OR REPLACE FUNCTION auth.jwt()
RETURNS jsonb
LANGUAGE sql
STABLE
AS $$
    SELECT COALESCE(
        NULLIF(current_setting('request.jwt.claim', true), ''),
        NULLIF(current_setting('request.jwt.claims', true), '')
    )::jsonb
$$;

CREATE OR REPLACE FUNCTION auth.uid()
RETURNS uuid
LANGUAGE sql
STABLE
AS $$
    SELECT COALESCE(
        NULLIF(current_setting('request.jwt.claim.sub', true), ''),
        (NULLIF(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')
    )::uuid
$$;

CREATE TABLE public.blocked_users (
    blocker_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    blocked_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (blocker_id, blocked_id),
    CHECK (blocker_id <> blocked_id)
);

ALTER TABLE public.blocked_users ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.blocked_users FROM PUBLIC, anon, authenticated;

CREATE TABLE public."Profiles" (
    id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
    username text NOT NULL UNIQUE,
    display_name text,
    avatar_url text,
    bio text,
    created_at timestamptz DEFAULT now(),
    updated_at timestamptz DEFAULT now()
);

CREATE TABLE public.videos (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES public."Profiles"(id) ON DELETE CASCADE,
    video_url text,
    "thumbnail-url" text,
    caption text,
    created_at timestamptz DEFAULT now(),
    likes_count bigint,
    "comments-count" bigint,
    views_count bigint,
    "updated-at" timestamptz DEFAULT now(),
    visibility text NOT NULL DEFAULT 'public'
        CHECK (visibility IN ('public', 'private', 'moderation_hidden')),
    storage_bucket text,
    storage_path text,
    category text NOT NULL DEFAULT 'general'
);

-- Production-compatible social follows table for D7-4 tests.
CREATE TABLE public.follows (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    "follower-id" uuid NOT NULL REFERENCES public."Profiles"(id) ON DELETE CASCADE,
    "following-id" uuid NOT NULL REFERENCES public."Profiles"(id) ON DELETE CASCADE,
    "created-at" timestamptz DEFAULT now(),
    CONSTRAINT follows_follower_following_unique
        UNIQUE ("follower-id", "following-id"),
    CONSTRAINT follows_no_self CHECK ("follower-id" <> "following-id")
);

ALTER TABLE public.follows ENABLE ROW LEVEL SECURITY;
GRANT SELECT, INSERT, DELETE ON public.follows TO authenticated;

CREATE POLICY "Users can create their own follows"
ON public.follows
FOR INSERT TO authenticated
WITH CHECK ("follower-id" = auth.uid());

-- Reproduce the production column-level ACL exposure for D7-4.
GRANT INSERT (
    id, username, display_name, avatar_url, bio, created_at, updated_at
), UPDATE (
    id, username, display_name, avatar_url, bio, created_at, updated_at
), REFERENCES (
    id, username, display_name, avatar_url, bio, created_at, updated_at
)
ON TABLE public."Profiles"
TO anon, authenticated;

GRANT INSERT (
    id, user_id, video_url, "thumbnail-url", caption, created_at,
    likes_count, "comments-count", views_count, "updated-at",
    visibility, storage_bucket, storage_path, category
), UPDATE (
    id, user_id, video_url, "thumbnail-url", caption, created_at,
    likes_count, "comments-count", views_count, "updated-at",
    visibility, storage_bucket, storage_path, category
), REFERENCES (
    id, user_id, video_url, "thumbnail-url", caption, created_at,
    likes_count, "comments-count", views_count, "updated-at",
    visibility, storage_bucket, storage_path, category
)
ON TABLE public.videos
TO anon, authenticated;

-- Stable synthetic identities; no production users or data.
INSERT INTO auth.users (id) VALUES
    ('00000000-0000-4000-8000-000000000001'),
    ('00000000-0000-4000-8000-000000000002'),
    ('00000000-0000-4000-8000-000000000003'),
    ('00000000-0000-4000-8000-000000000004');

INSERT INTO public."Profiles" (id, username) VALUES
    ('00000000-0000-4000-8000-000000000001', 'd7_super_admin'),
    ('00000000-0000-4000-8000-000000000002', 'd7_reporter'),
    ('00000000-0000-4000-8000-000000000003', 'd7_creator'),
    ('00000000-0000-4000-8000-000000000004', 'd7_other_user');

INSERT INTO public.videos (id, user_id, caption, visibility) VALUES
    ('10000000-0000-4000-8000-000000000001',
     '00000000-0000-4000-8000-000000000003', 'D7 public test video', 'public'),
    ('10000000-0000-4000-8000-000000000002',
     '00000000-0000-4000-8000-000000000003', 'D7 private test video', 'private'),
    ('10000000-0000-4000-8000-000000000003',
     '00000000-0000-4000-8000-000000000004', 'D7 second creator video', 'public');
