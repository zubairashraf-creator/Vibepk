\set ON_ERROR_STOP on

-- D7-2 isolated PostgreSQL 17 test fixture.
-- Reuses synthetic auth users, Profiles and videos only.
-- NEVER run against Production.

\ir d7_3_fixture.sql

-- Supabase authenticated role needs access to auth.uid() in CI.
GRANT USAGE ON SCHEMA auth TO authenticated;
GRANT EXECUTE ON FUNCTION auth.uid() TO authenticated;

CREATE TABLE public.comments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  "user-id" uuid NOT NULL REFERENCES public."Profiles"(id),
  "video-id" uuid NOT NULL REFERENCES public.videos(id),
  content text NOT NULL,
  "parent-comment-id" uuid,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.follows (
  "follower-id" uuid NOT NULL REFERENCES public."Profiles"(id),
  "following-id" uuid NOT NULL REFERENCES public."Profiles"(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY ("follower-id", "following-id")
);

CREATE TABLE public.likes (
  "user-id" uuid NOT NULL REFERENCES public."Profiles"(id),
  "video-id" uuid NOT NULL REFERENCES public.videos(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY ("user-id", "video-id")
);

CREATE TABLE public.comment_reactions (
  comment_id uuid NOT NULL REFERENCES public.comments(id),
  user_id uuid NOT NULL REFERENCES public."Profiles"(id),
  reaction text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (comment_id, user_id)
);

CREATE TABLE public.photo_posts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public."Profiles"(id),
  photo_url text,
  caption text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public."Notification" (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  "actor-id" uuid REFERENCES public."Profiles"(id),
  "video-id" uuid REFERENCES public.videos(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.saves (
  "user-id" uuid NOT NULL REFERENCES public."Profiles"(id),
  "video-id" uuid NOT NULL REFERENCES public.videos(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY ("user-id", "video-id")
);

-- Enable RLS and grant test-role table access.
DO $$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'comments', 'follows', 'likes', 'comment_reactions',
    'photo_posts', 'Notification', 'saves'
  ]
  LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format(
      'GRANT SELECT, INSERT, UPDATE, DELETE ON public.%I TO authenticated',
      t
    );
  END LOOP;
END
$$;

-- D7-3 base fixture leaves these tables without RLS.
-- Enable it here so D7-2 restrictive policies are actually enforced.
ALTER TABLE public."Profiles" ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.videos ENABLE ROW LEVEL SECURITY;

GRANT SELECT ON public."Profiles", public.videos TO authenticated;

-- Permissive baseline policies: the Block migration adds restrictive
-- policies, which must be tested in combination with normal access.
CREATE POLICY d7_2_fixture_profiles_select
  ON public."Profiles" FOR SELECT TO authenticated USING (true);

CREATE POLICY d7_2_fixture_videos_select
  ON public.videos FOR SELECT TO authenticated USING (true);

CREATE POLICY d7_2_fixture_comments_all
  ON public.comments FOR ALL TO authenticated
  USING (true) WITH CHECK (true);

CREATE POLICY d7_2_fixture_follows_all
  ON public.follows FOR ALL TO authenticated
  USING (true) WITH CHECK (true);

CREATE POLICY d7_2_fixture_likes_all
  ON public.likes FOR ALL TO authenticated
  USING (true) WITH CHECK (true);

CREATE POLICY d7_2_fixture_reactions_all
  ON public.comment_reactions FOR ALL TO authenticated
  USING (true) WITH CHECK (true);

CREATE POLICY d7_2_fixture_photo_posts_all
  ON public.photo_posts FOR ALL TO authenticated
  USING (true) WITH CHECK (true);

CREATE POLICY d7_2_fixture_notifications_all
  ON public."Notification" FOR ALL TO authenticated
  USING (true) WITH CHECK (true);

CREATE POLICY d7_2_fixture_saves_all
  ON public.saves FOR ALL TO authenticated
  USING (true) WITH CHECK (true);

-- Seed social activity between the existing synthetic users:
-- reporter = ...0002, creator = ...0003.
INSERT INTO public.comments (id, "user-id", "video-id", content)
VALUES (
  '20000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000003',
  '10000000-0000-4000-8000-000000000001',
  'D7-2 fixture comment'
);

INSERT INTO public.follows ("follower-id", "following-id")
VALUES
  ('00000000-0000-4000-8000-000000000002',
   '00000000-0000-4000-8000-000000000003'),
  ('00000000-0000-4000-8000-000000000003',
   '00000000-0000-4000-8000-000000000002');

INSERT INTO public.likes ("user-id", "video-id")
VALUES (
  '00000000-0000-4000-8000-000000000003',
  '10000000-0000-4000-8000-000000000001'
);

INSERT INTO public.comment_reactions (comment_id, user_id, reaction)
VALUES (
  '20000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000003',
  'like'
);

INSERT INTO public.photo_posts (user_id, photo_url, caption)
VALUES (
  '00000000-0000-4000-8000-000000000003',
  'https://example.invalid/d7-2-fixture.jpg',
  'D7-2 fixture photo'
);

INSERT INTO public."Notification" ("actor-id", "video-id")
VALUES (
  '00000000-0000-4000-8000-000000000003',
  '10000000-0000-4000-8000-000000000001'
);

INSERT INTO public.saves ("user-id", "video-id")
VALUES (
  '00000000-0000-4000-8000-000000000002',
  '10000000-0000-4000-8000-000000000001'
  );
