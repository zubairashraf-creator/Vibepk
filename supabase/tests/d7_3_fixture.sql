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

-- D7-4 content privacy baseline: mirror the verified production schema.
CREATE TABLE public.photo_posts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL REFERENCES public."Profiles"(id) ON DELETE CASCADE,
    photo_url text NOT NULL,
    caption text,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    likes_count bigint NOT NULL DEFAULT 0,
    comments_count bigint NOT NULL DEFAULT 0,
    views_count bigint NOT NULL DEFAULT 0
);

CREATE TABLE public.comments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    "user-id" uuid NOT NULL REFERENCES public."Profiles"(id) ON DELETE CASCADE,
    "video-id" uuid REFERENCES public.videos(id) ON DELETE CASCADE,
    content text,
    created_at timestamptz DEFAULT now(),
    "parent-comment-id" uuid REFERENCES public.comments(id) ON DELETE CASCADE
);

ALTER TABLE public.videos ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.photo_posts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.comments ENABLE ROW LEVEL SECURITY;

GRANT USAGE ON SCHEMA private TO anon, authenticated;
GRANT SELECT ON public.videos, public.photo_posts, public.comments TO anon, authenticated;
GRANT INSERT, DELETE ON public.comments TO authenticated;

-- Production block helper baseline.
CREATE OR REPLACE FUNCTION private.users_are_blocked(
    p_user_a uuid,
    p_user_b uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
    SELECT CASE
        WHEN p_user_a IS NULL OR p_user_b IS NULL THEN false
        ELSE EXISTS (
            SELECT 1
            FROM public.blocked_users b
            WHERE (b.blocker_id = p_user_a AND b.blocked_id = p_user_b)
               OR (b.blocker_id = p_user_b AND b.blocked_id = p_user_a)
        )
    END;
$function$;

CREATE OR REPLACE FUNCTION private.current_user_has_block_relationship(
    p_target_id uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
    SELECT private.users_are_blocked(auth.uid(), p_target_id);
$function$;

CREATE OR REPLACE FUNCTION private.can_comment_on_video(p_video_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
    SELECT EXISTS (
        SELECT 1
        FROM public.videos v
        WHERE v.id = p_video_id
          AND (v.visibility = 'public' OR v.user_id = auth.uid())
          AND NOT private.users_are_blocked(auth.uid(), v.user_id)
    );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_comment(
    p_comment_user_id uuid,
    p_video_id uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
    SELECT
        NOT private.users_are_blocked(auth.uid(), p_comment_user_id)
        AND EXISTS (
            SELECT 1
            FROM public.videos v
            WHERE v.id = p_video_id
              AND (v.visibility = 'public' OR v.user_id = auth.uid())
              AND NOT private.users_are_blocked(auth.uid(), v.user_id)
        );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_photo_post(p_creator_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
    SELECT NOT private.users_are_blocked(auth.uid(), p_creator_id);
$function$;

REVOKE ALL ON FUNCTION private.users_are_blocked(uuid, uuid)
FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.users_are_blocked(uuid, uuid) TO postgres;

GRANT EXECUTE ON FUNCTION private.current_user_has_block_relationship(uuid)
TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_comment_on_video(uuid)
TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_view_comment(uuid, uuid)
TO anon, authenticated;
GRANT EXECUTE ON FUNCTION private.can_view_photo_post(uuid)
TO anon, authenticated;

-- Reproduce the existing production SELECT policies.
CREATE POLICY "Users can view public videos or their own"
ON public.videos
FOR SELECT TO public
USING (visibility = 'public' OR auth.uid() = user_id);

CREATE POLICY "Blocked accounts restrict video visibility"
ON public.videos
AS RESTRICTIVE
FOR SELECT TO authenticated
USING (
    user_id = auth.uid()
    OR NOT private.current_user_has_block_relationship(user_id)
);

CREATE POLICY "Moderated videos are hidden"
ON public.videos
AS RESTRICTIVE
FOR SELECT TO public
USING (visibility <> 'moderation_hidden');

CREATE POLICY "Photo posts are viewable by everyone"
ON public.photo_posts
FOR SELECT TO public
USING (true);

CREATE POLICY "Blocked accounts restrict photo post visibility"
ON public.photo_posts
AS RESTRICTIVE
FOR SELECT TO authenticated
USING (private.can_view_photo_post(user_id));

CREATE POLICY "Comments are viewable by everyone"
ON public.comments
FOR SELECT TO anon, authenticated
USING (true);

CREATE POLICY "Blocked accounts restrict comment visibility"
ON public.comments
AS RESTRICTIVE
FOR SELECT TO authenticated
USING (private.can_view_comment("user-id", "video-id"));

CREATE POLICY "Users can create their own comments"
ON public.comments
FOR INSERT TO authenticated
WITH CHECK (
    auth.uid() = "user-id"
    AND private.can_comment_on_video("video-id")
);

CREATE POLICY "Blocked accounts restrict comment creation"
ON public.comments
AS RESTRICTIVE
FOR INSERT TO authenticated
WITH CHECK (private.can_comment_on_video("video-id"));

CREATE POLICY "Users can delete their own comments"
ON public.comments
FOR DELETE TO authenticated
USING (auth.uid() = "user-id");

INSERT INTO public.photo_posts (id, user_id, photo_url, caption) VALUES
    ('20000000-0000-4000-8000-000000000001',
     '00000000-0000-4000-8000-000000000003',
     'fixture/photo-creator-3.jpg', 'D7 private creator photo');

INSERT INTO public.comments (id, "user-id", "video-id", content) VALUES
    ('30000000-0000-4000-8000-000000000001',
     '00000000-0000-4000-8000-000000000003',
     '10000000-0000-4000-8000-000000000001',
     'D7 private creator comment');
