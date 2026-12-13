BEGIN;

CREATE SCHEMA IF NOT EXISTS private;

CREATE TABLE IF NOT EXISTS public.blocked_users (
  blocker_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  blocked_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT blocked_users_pkey PRIMARY KEY (blocker_id, blocked_id),
  CONSTRAINT blocked_users_no_self_block CHECK (blocker_id <> blocked_id)
);

CREATE INDEX IF NOT EXISTS idx_blocked_users_blocked_id
ON public.blocked_users (blocked_id);

ALTER TABLE public.blocked_users ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.blocked_users
FROM PUBLIC, anon, authenticated;

GRANT SELECT ON TABLE public.blocked_users TO authenticated;

DROP POLICY IF EXISTS "Users can view their own blocked accounts"
ON public.blocked_users;

CREATE POLICY "Users can view their own blocked accounts"
ON public.blocked_users
FOR SELECT
TO authenticated
USING (blocker_id = (SELECT auth.uid()));

CREATE OR REPLACE FUNCTION private.users_are_blocked(
  p_user_a uuid,
  p_user_b uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT CASE
    WHEN p_user_a IS NULL OR p_user_b IS NULL THEN false
    ELSE EXISTS (
      SELECT 1
      FROM public.blocked_users b
      WHERE
        (b.blocker_id = p_user_a AND b.blocked_id = p_user_b)
        OR
        (b.blocker_id = p_user_b AND b.blocked_id = p_user_a)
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
SET search_path = ''
AS $function$
  SELECT private.users_are_blocked(auth.uid(), p_target_id);
$function$;

CREATE OR REPLACE FUNCTION private.current_user_blocked_target(
  p_target_id uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT CASE
    WHEN auth.uid() IS NULL OR p_target_id IS NULL THEN false
    ELSE EXISTS (
      SELECT 1
      FROM public.blocked_users b
      WHERE b.blocker_id = auth.uid()
        AND b.blocked_id = p_target_id
    )
  END;
$function$;

CREATE OR REPLACE FUNCTION private.can_view_comment(
  p_comment_user_id uuid,
  p_video_id uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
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

CREATE OR REPLACE FUNCTION private.can_comment_on_video(
  p_video_id uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT EXISTS (
    SELECT 1
    FROM public.videos v
    WHERE v.id = p_video_id
      AND (v.visibility = 'public' OR v.user_id = auth.uid())
      AND NOT private.users_are_blocked(auth.uid(), v.user_id)
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_video_activity(
  p_actor_id uuid,
  p_video_id uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT
    NOT private.users_are_blocked(auth.uid(), p_actor_id)
    AND EXISTS (
      SELECT 1
      FROM public.videos v
      WHERE v.id = p_video_id
        AND (v.visibility = 'public' OR v.user_id = auth.uid())
        AND NOT private.users_are_blocked(auth.uid(), v.user_id)
    );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_comment_reaction(
  p_actor_id uuid,
  p_comment_id uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT
    NOT private.users_are_blocked(auth.uid(), p_actor_id)
    AND EXISTS (
      SELECT 1
      FROM public.comments c
      JOIN public.videos v ON v.id = c."video-id"
      WHERE c.id = p_comment_id
        AND (v.visibility = 'public' OR v.user_id = auth.uid())
        AND NOT private.users_are_blocked(auth.uid(), c."user-id")
        AND NOT private.users_are_blocked(auth.uid(), v.user_id)
    );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_photo_post(
  p_creator_id uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT NOT private.users_are_blocked(auth.uid(), p_creator_id);
$function$;

CREATE OR REPLACE FUNCTION private.can_view_notification(
  p_actor_id uuid,
  p_video_id uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT
    NOT private.users_are_blocked(auth.uid(), p_actor_id)
    AND (
      p_video_id IS NULL
      OR EXISTS (
        SELECT 1
        FROM public.videos v
        WHERE v.id = p_video_id
          AND (v.visibility = 'public' OR v.user_id = auth.uid())
          AND NOT private.users_are_blocked(auth.uid(), v.user_id)
      )
    );
$function$;

REVOKE ALL ON FUNCTION private.users_are_blocked(uuid, uuid)
FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.current_user_has_block_relationship(uuid)
FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.current_user_blocked_target(uuid)
FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION private.current_user_has_block_relationship(uuid)
TO authenticated;
GRANT EXECUTE ON FUNCTION private.current_user_blocked_target(uuid)
TO authenticated;
REVOKE ALL ON FUNCTION private.can_view_comment(uuid, uuid)
FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.can_comment_on_video(uuid)
FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.can_view_video_activity(uuid, uuid)
FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.can_view_comment_reaction(uuid, uuid)
FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.can_view_photo_post(uuid)
FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.can_view_notification(uuid, uuid)
FROM PUBLIC, anon, authenticated;

GRANT USAGE ON SCHEMA private TO authenticated;

GRANT EXECUTE ON FUNCTION private.can_view_comment(uuid, uuid)
TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_comment_on_video(uuid)
TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_view_video_activity(uuid, uuid)
TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_view_comment_reaction(uuid, uuid)
TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_view_photo_post(uuid)
TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_view_notification(uuid, uuid)
TO authenticated;

CREATE OR REPLACE FUNCTION public.list_blocked_accounts()
RETURNS TABLE (
  blocked_id uuid,
  created_at timestamptz,
  username text,
  display_name text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT
    b.blocked_id,
    b.created_at,
    COALESCE(p.username, ''),
    COALESCE(p.display_name, '')
  FROM public.blocked_users AS b
  LEFT JOIN public."Profiles" AS p
    ON p.id = b.blocked_id
  WHERE b.blocker_id = auth.uid()
  ORDER BY b.created_at DESC;
$function$;

REVOKE ALL ON FUNCTION public.list_blocked_accounts()
FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.list_blocked_accounts()
TO authenticated;

CREATE OR REPLACE FUNCTION public.block_user(p_blocked_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_blocker_id uuid := auth.uid();
BEGIN
  IF v_blocker_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required'
      USING ERRCODE = '42501';
  END IF;

  IF p_blocked_id IS NULL OR p_blocked_id = v_blocker_id THEN
    RAISE EXCEPTION 'Invalid blocked account'
      USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.blocked_users (blocker_id, blocked_id)
  VALUES (v_blocker_id, p_blocked_id)
  ON CONFLICT (blocker_id, blocked_id) DO NOTHING;

  DELETE FROM public.follows
  WHERE
    ("follower-id" = v_blocker_id AND "following-id" = p_blocked_id)
    OR
    ("follower-id" = p_blocked_id AND "following-id" = v_blocker_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.unblock_user(p_blocked_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_blocker_id uuid := auth.uid();
BEGIN
  IF v_blocker_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required'
      USING ERRCODE = '42501';
  END IF;

  IF p_blocked_id IS NULL OR p_blocked_id = v_blocker_id THEN
    RAISE EXCEPTION 'Invalid blocked account'
      USING ERRCODE = '22023';
  END IF;

  DELETE FROM public.blocked_users
  WHERE blocker_id = v_blocker_id
    AND blocked_id = p_blocked_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.block_user(uuid)
FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.unblock_user(uuid)
FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.block_user(uuid)
TO authenticated;
GRANT EXECUTE ON FUNCTION public.unblock_user(uuid)
TO authenticated;

DROP POLICY IF EXISTS "Blocked accounts restrict profile visibility"
ON public."Profiles";

CREATE POLICY "Blocked accounts restrict profile visibility"
ON public."Profiles"
AS RESTRICTIVE
FOR SELECT
TO authenticated
USING (
  id = (SELECT auth.uid())
  OR NOT private.current_user_has_block_relationship(id)
);

DROP POLICY IF EXISTS "Blocked accounts restrict video visibility"
ON public.videos;

CREATE POLICY "Blocked accounts restrict video visibility"
ON public.videos
AS RESTRICTIVE
FOR SELECT
TO authenticated
USING (
  user_id = (SELECT auth.uid())
  OR NOT private.current_user_has_block_relationship(user_id)
);

DROP POLICY IF EXISTS "Blocked accounts restrict comment visibility"
ON public.comments;

CREATE POLICY "Blocked accounts restrict comment visibility"
ON public.comments
AS RESTRICTIVE
FOR SELECT
TO authenticated
USING (
  private.can_view_comment("user-id", "video-id")
);

DROP POLICY IF EXISTS "Blocked accounts restrict comment creation"
ON public.comments;

CREATE POLICY "Blocked accounts restrict comment creation"
ON public.comments
AS RESTRICTIVE
FOR INSERT
TO authenticated
WITH CHECK (
  private.can_comment_on_video("video-id")
);

DROP POLICY IF EXISTS "Blocked accounts restrict follow visibility"
ON public.follows;

CREATE POLICY "Blocked accounts restrict follow visibility"
ON public.follows
AS RESTRICTIVE
FOR SELECT
TO authenticated
USING (
  NOT private.current_user_has_block_relationship("follower-id")
  AND NOT private.current_user_has_block_relationship("following-id")
);

DROP POLICY IF EXISTS "Blocked accounts restrict new follows"
ON public.follows;

CREATE POLICY "Blocked accounts restrict new follows"
ON public.follows
AS RESTRICTIVE
FOR INSERT
TO authenticated
WITH CHECK (
  "follower-id" = (SELECT auth.uid())
  AND NOT private.current_user_has_block_relationship("following-id")
);


DROP POLICY IF EXISTS "Blocked accounts restrict like visibility"
ON public.likes;

CREATE POLICY "Blocked accounts restrict like visibility"
ON public.likes
AS RESTRICTIVE
FOR SELECT
TO authenticated
USING (
  private.can_view_video_activity("user-id", "video-id")
);

DROP POLICY IF EXISTS "Blocked accounts restrict new likes"
ON public.likes;

CREATE POLICY "Blocked accounts restrict new likes"
ON public.likes
AS RESTRICTIVE
FOR INSERT
TO authenticated
WITH CHECK (
  private.can_view_video_activity("user-id", "video-id")
);

DROP POLICY IF EXISTS "Blocked accounts restrict comment reaction visibility"
ON public.comment_reactions;

CREATE POLICY "Blocked accounts restrict comment reaction visibility"
ON public.comment_reactions
AS RESTRICTIVE
FOR SELECT
TO authenticated
USING (
  private.can_view_comment_reaction(user_id, comment_id)
);

DROP POLICY IF EXISTS "Blocked accounts restrict new comment reactions"
ON public.comment_reactions;

CREATE POLICY "Blocked accounts restrict new comment reactions"
ON public.comment_reactions
AS RESTRICTIVE
FOR INSERT
TO authenticated
WITH CHECK (
  private.can_view_comment_reaction(user_id, comment_id)
);

DROP POLICY IF EXISTS "Blocked accounts restrict comment reaction updates"
ON public.comment_reactions;

CREATE POLICY "Blocked accounts restrict comment reaction updates"
ON public.comment_reactions
AS RESTRICTIVE
FOR UPDATE
TO authenticated
USING (
  private.can_view_comment_reaction(user_id, comment_id)
)
WITH CHECK (
  private.can_view_comment_reaction(user_id, comment_id)
);

DROP POLICY IF EXISTS "Blocked accounts restrict photo post visibility"
ON public.photo_posts;

CREATE POLICY "Blocked accounts restrict photo post visibility"
ON public.photo_posts
AS RESTRICTIVE
FOR SELECT
TO authenticated
USING (
  private.can_view_photo_post(user_id)
);

DROP POLICY IF EXISTS "Blocked accounts restrict notification visibility"
ON public."Notification";

CREATE POLICY "Blocked accounts restrict notification visibility"
ON public."Notification"
AS RESTRICTIVE
FOR SELECT
TO authenticated
USING (
  private.can_view_notification("actor-id", "video-id")
);

DROP POLICY IF EXISTS "Users can only view their own saves"
ON public.saves;

CREATE POLICY "Users can only view their own saves"
ON public.saves
AS RESTRICTIVE
FOR SELECT
TO authenticated
USING (
  "user-id" = (SELECT auth.uid())
);

COMMIT;
