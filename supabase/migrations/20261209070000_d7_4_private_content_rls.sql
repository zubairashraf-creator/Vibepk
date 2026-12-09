BEGIN;

-- Central authorization rule for content owned by a creator.
-- Public profiles remain discoverable; private profiles require
-- ownership or an approved follows relationship.
CREATE OR REPLACE FUNCTION private.can_view_creator_content(
    p_creator_id uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
    SELECT EXISTS (
        SELECT 1
        FROM public."Profiles" p
        WHERE p.id = p_creator_id
          AND NOT private.users_are_blocked(auth.uid(), p.id)
          AND (
              p.id = auth.uid()
              OR p.is_private = false
              OR EXISTS (
                  SELECT 1
                  FROM public.follows f
                  WHERE f."follower-id" = auth.uid()
                    AND f."following-id" = p.id
              )
          )
    );
$function$;

-- Preserve existing comment-author block protection while enforcing
-- both the comment author's privacy and the video's creator privacy.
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
              AND private.can_view_creator_content(v.user_id)
        );
$function$;

-- Preserve the existing rule that private-visibility videos are
-- owner-only. Approved followers can comment on public videos only.
CREATE OR REPLACE FUNCTION private.can_comment_on_video(
    p_video_id uuid
)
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
          AND private.can_view_creator_content(v.user_id)
          AND NOT private.users_are_blocked(auth.uid(), v.user_id)
    );
$function$;

-- Photo posts inherit their creator's privacy and block restrictions.
CREATE OR REPLACE FUNCTION private.can_view_photo_post(
    p_creator_id uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
    SELECT private.can_view_creator_content(p_creator_id);
$function$;

-- Keep the helper available to RLS policies for both public and
-- authenticated reads. Existing block helper is not modified.
GRANT EXECUTE ON FUNCTION private.can_view_creator_content(uuid)
TO anon, authenticated;

GRANT EXECUTE ON FUNCTION private.can_view_comment(uuid, uuid)
TO anon, authenticated;

GRANT EXECUTE ON FUNCTION private.can_view_photo_post(uuid)
TO anon, authenticated;

GRANT EXECUTE ON FUNCTION private.can_comment_on_video(uuid)
TO authenticated;

-- Additional restrictive policies: existing permissive policies
-- and moderation-hidden restrictions remain in force.
DROP POLICY IF EXISTS "D7-4 private creator content visibility"
ON public.videos;

CREATE POLICY "D7-4 private creator content visibility"
ON public.videos
AS RESTRICTIVE
FOR SELECT
TO public
USING (private.can_view_creator_content(user_id));

DROP POLICY IF EXISTS "D7-4 private photo post visibility"
ON public.photo_posts;

CREATE POLICY "D7-4 private photo post visibility"
ON public.photo_posts
AS RESTRICTIVE
FOR SELECT
TO public
USING (private.can_view_photo_post(user_id));

DROP POLICY IF EXISTS "D7-4 private comment visibility"
ON public.comments;

CREATE POLICY "D7-4 private comment visibility"
ON public.comments
AS RESTRICTIVE
FOR SELECT
TO public
USING (private.can_view_comment("user-id", "video-id"));

COMMIT;
