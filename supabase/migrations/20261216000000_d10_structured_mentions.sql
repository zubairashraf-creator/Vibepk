BEGIN;

CREATE TABLE private.user_mention_preferences (
    user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
    allow_mentions boolean NOT NULL DEFAULT true,
    allow_tag_notifications boolean NOT NULL DEFAULT true,
    updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE private.user_mention_preferences ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.user_mention_preferences FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE private.user_mention_preferences
FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE private.video_mentions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    video_id uuid NOT NULL REFERENCES public.videos(id) ON DELETE CASCADE,
    mentioned_user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    mentioned_by_user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT video_mentions_unique_user_per_video
        UNIQUE (video_id, mentioned_user_id),
    CONSTRAINT video_mentions_no_self
        CHECK (mentioned_user_id <> mentioned_by_user_id)
);

ALTER TABLE private.video_mentions ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.video_mentions FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE private.video_mentions
FROM PUBLIC, anon, authenticated, service_role;

CREATE INDEX video_mentions_recipient_history
ON private.video_mentions (mentioned_user_id, created_at DESC);

CREATE INDEX video_mentions_video
ON private.video_mentions (video_id);

-- Read the authenticated user's server-side mention preferences.
CREATE OR REPLACE FUNCTION public.get_my_mention_preferences()
RETURNS TABLE (
    allow_mentions boolean,
    allow_tag_notifications boolean
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
    SELECT
        COALESCE(p.allow_mentions, true),
        COALESCE(p.allow_tag_notifications, true)
    FROM (SELECT auth.uid() AS uid) cu
    LEFT JOIN private.user_mention_preferences p
      ON p.user_id = cu.uid
    WHERE cu.uid IS NOT NULL;
$function$;

-- Update only the authenticated user's preferences.
CREATE OR REPLACE FUNCTION public.set_my_mention_preferences(
    p_allow_mentions boolean,
    p_allow_tag_notifications boolean
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
    v_user_id uuid := auth.uid();
BEGIN
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    IF p_allow_mentions IS NULL OR p_allow_tag_notifications IS NULL THEN
        RAISE EXCEPTION 'Both mention preferences are required';
    END IF;

    INSERT INTO private.user_mention_preferences (
        user_id, allow_mentions, allow_tag_notifications, updated_at
    )
    VALUES (
        v_user_id, p_allow_mentions, p_allow_tag_notifications, now()
    )
    ON CONFLICT (user_id) DO UPDATE
    SET allow_mentions = EXCLUDED.allow_mentions,
        allow_tag_notifications = EXCLUDED.allow_tag_notifications,
        updated_at = now();
END;
$function$;

-- Replace the complete structured mention set for an owned public video.
CREATE OR REPLACE FUNCTION public.set_video_mentions(
    p_video_id uuid,
    p_mentioned_user_ids uuid[]
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
    v_actor_id uuid := auth.uid();
    v_video_owner uuid;
    v_visibility text;
    v_target_id uuid;
    v_count integer;
BEGIN
    IF v_actor_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    IF p_video_id IS NULL THEN
        RAISE EXCEPTION 'Video ID is required';
    END IF;

    SELECT v.user_id, v.visibility
    INTO v_video_owner, v_visibility
    FROM public.videos v
    WHERE v.id = p_video_id;

    IF v_video_owner IS NULL OR v_video_owner <> v_actor_id THEN
        RAISE EXCEPTION 'Video not found or not owned by current user';
    END IF;

    IF v_visibility <> 'public' THEN
        RAISE EXCEPTION 'Only public videos can contain mentions';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public."Profiles" actor_profile
        WHERE actor_profile.id = v_actor_id
    ) THEN
        RAISE EXCEPTION 'Your account profile is unavailable';
    END IF;

    IF p_mentioned_user_ids IS NULL THEN
        RAISE EXCEPTION 'Mention user list is required';
    END IF;

    v_count := cardinality(p_mentioned_user_ids);

    IF v_count > 20 THEN
        RAISE EXCEPTION 'A video can mention at most 20 accounts';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM unnest(p_mentioned_user_ids) AS requested(user_id)
        WHERE requested.user_id IS NULL
    ) THEN
        RAISE EXCEPTION 'Mention user IDs cannot be null';
    END IF;

    IF v_count <> (
        SELECT count(DISTINCT requested.user_id)
        FROM unnest(p_mentioned_user_ids) AS requested(user_id)
    ) THEN
        RAISE EXCEPTION 'Duplicate mention user IDs are not allowed';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM unnest(p_mentioned_user_ids) AS requested(user_id)
        WHERE requested.user_id = v_actor_id
    ) THEN
        RAISE EXCEPTION 'You cannot mention your own account';
    END IF;

    -- Validate every target before changing any existing mention.
    FOREACH v_target_id IN ARRAY p_mentioned_user_ids
    LOOP
        IF NOT EXISTS (
            SELECT 1
            FROM public."Profiles" p
            WHERE p.id = v_target_id
        ) THEN
            RAISE EXCEPTION 'A selected account does not exist';
        END IF;

        IF private.users_are_blocked(v_actor_id, v_target_id) THEN
            RAISE EXCEPTION 'Mentions between blocked accounts are not allowed';
        END IF;

        IF NOT private.can_user_view_creator_content(v_actor_id, v_target_id) THEN
            RAISE EXCEPTION 'You cannot mention an account whose profile is not visible to you';
        END IF;

        IF NOT private.can_user_view_creator_content(v_target_id, v_actor_id) THEN
            RAISE EXCEPTION 'A mentioned account cannot view your profile';
        END IF;

        IF EXISTS (
            SELECT 1
            FROM private.user_mention_preferences pref
            WHERE pref.user_id = v_target_id
              AND pref.allow_mentions = false
        ) THEN
            RAISE EXCEPTION 'A selected account does not allow mentions';
        END IF;
    END LOOP;

    DELETE FROM private.video_mentions
    WHERE video_id = p_video_id
      AND mentioned_by_user_id = v_actor_id
      AND NOT (mentioned_user_id = ANY(p_mentioned_user_ids));

    INSERT INTO private.video_mentions (
        video_id, mentioned_user_id, mentioned_by_user_id
    )
    SELECT p_video_id, requested.user_id, v_actor_id
    FROM unnest(p_mentioned_user_ids) AS requested(user_id)
    ON CONFLICT (video_id, mentioned_user_id) DO NOTHING;
END;
$function$;

-- Create a durable notification for each permitted mention.
CREATE OR REPLACE FUNCTION private.notify_video_mention()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
    v_video_owner uuid;
    v_actor_name text;
    v_notifications_enabled boolean;
BEGIN
    SELECT v.user_id
    INTO v_video_owner
    FROM public.videos v
    WHERE v.id = NEW.video_id
      AND v.visibility = 'public';

    IF v_video_owner IS NULL
       OR NEW.mentioned_user_id = NEW.mentioned_by_user_id
       OR private.users_are_blocked(
            NEW.mentioned_user_id, NEW.mentioned_by_user_id
       )
       OR NOT private.can_user_view_creator_content(
            NEW.mentioned_user_id, v_video_owner
       ) THEN
        RETURN NEW;
    END IF;

    SELECT COALESCE(pref.allow_tag_notifications, true)
    INTO v_notifications_enabled
    FROM (SELECT NEW.mentioned_user_id AS uid) recipient
    LEFT JOIN private.user_mention_preferences pref
      ON pref.user_id = recipient.uid;

    IF NOT COALESCE(v_notifications_enabled, true) THEN
        RETURN NEW;
    END IF;

    SELECT COALESCE(
        NULLIF(BTRIM(p.username), ''),
        NULLIF(BTRIM(p.display_name), ''),
        'Someone'
    )
    INTO v_actor_name
    FROM public."Profiles" p
    WHERE p.id = NEW.mentioned_by_user_id;

    IF v_actor_name IS NULL THEN
        RAISE EXCEPTION 'Mentioning account profile is unavailable';
    END IF;

    INSERT INTO public.vibe_notifications (
        recipient_user_id, event_id, event_type, title, message
    )
    VALUES (
        NEW.mentioned_user_id,
        'social:mention:' || NEW.id::text,
        'mention',
        'You were mentioned',
        '@' || v_actor_name || ' mentioned you in a video.'
    )
    ON CONFLICT (event_id) DO NOTHING;

    RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION private.notify_video_mention()
FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER video_mentions_notification
AFTER INSERT ON private.video_mentions
FOR EACH ROW
EXECUTE FUNCTION private.notify_video_mention();

-- Resolve a mention notification only for its intended recipient.
CREATE OR REPLACE FUNCTION public.get_video_mention_notification(
    p_mention_id uuid
)
RETURNS TABLE (
    video_id uuid,
    actor_id uuid
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
    SELECT m.video_id, m.mentioned_by_user_id
    FROM private.video_mentions m
    JOIN public.videos v ON v.id = m.video_id
    WHERE m.id = p_mention_id
      AND m.mentioned_user_id = auth.uid()
      AND v.visibility = 'public'
      AND NOT private.users_are_blocked(
          auth.uid(), m.mentioned_by_user_id
      )
      AND private.can_user_view_creator_content(
          auth.uid(), v.user_id
      );
$function$;

REVOKE ALL ON FUNCTION public.get_my_mention_preferences()
FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.set_my_mention_preferences(boolean, boolean)
FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.set_video_mentions(uuid, uuid[])
FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_video_mention_notification(uuid)
FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION public.get_my_mention_preferences()
TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_my_mention_preferences(boolean, boolean)
TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_video_mentions(uuid, uuid[])
TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_video_mention_notification(uuid)
TO authenticated;

COMMIT;
