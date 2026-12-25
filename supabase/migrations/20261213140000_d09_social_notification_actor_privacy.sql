BEGIN;

-- Evaluate creator visibility for the actual activity actor,
-- rather than relying on auth.uid() inside a SECURITY DEFINER trigger.
CREATE OR REPLACE FUNCTION private.can_user_view_creator_content(
    p_viewer_id uuid,
    p_creator_id uuid
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
    SELECT EXISTS (
        SELECT 1
        FROM public."Profiles" viewer
        JOIN public."Profiles" creator
          ON creator.id = p_creator_id
        WHERE viewer.id = p_viewer_id
          AND NOT private.users_are_blocked(viewer.id, creator.id)
          AND (
              viewer.id = creator.id
              OR creator.is_private = false
              OR EXISTS (
                  SELECT 1
                  FROM public.follows f
                  WHERE f."follower-id" = viewer.id
                    AND f."following-id" = creator.id
              )
          )
    );
$function$;

REVOKE ALL ON FUNCTION private.can_user_view_creator_content(uuid, uuid)
FROM PUBLIC, anon, authenticated, service_role;


CREATE OR REPLACE FUNCTION private.notify_social_like()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
    v_recipient uuid;
    v_actor_name text;
BEGIN
    SELECT v.user_id
    INTO v_recipient
    FROM public.videos v
    WHERE v.id = NEW."video-id";

    IF v_recipient IS NULL
       OR NEW."user-id" IS NULL
       OR v_recipient = NEW."user-id"
       OR NOT private.can_user_view_creator_content(
           NEW."user-id", v_recipient
       ) THEN
        RETURN NEW;
    END IF;

    SELECT COALESCE(
        NULLIF(BTRIM(p.display_name), ''),
        NULLIF(BTRIM(p.username), ''),
        'Someone'
    )
    INTO v_actor_name
    FROM public."Profiles" p
    WHERE p.id = NEW."user-id";

    IF NOT FOUND THEN
        RETURN NEW;
    END IF;

    INSERT INTO public.vibe_notifications (
        recipient_user_id, event_id, event_type, title, message
    )
    VALUES (
        v_recipient,
        'social:like:' || NEW."user-id"::text || ':' || NEW."video-id"::text,
        'like',
        'New like',
        COALESCE(v_actor_name, 'Someone') || ' liked your video.'
    )
    ON CONFLICT (event_id) DO NOTHING;

    RETURN NEW;
EXCEPTION
    WHEN OTHERS THEN
        RAISE WARNING 'VibePK social notification failed (%): %', TG_NAME, SQLERRM;
        RETURN NEW;
END;
$function$;


CREATE OR REPLACE FUNCTION private.notify_social_follow()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
    v_actor_name text;
BEGIN
    IF NEW."follower-id" IS NULL
       OR NEW."following-id" IS NULL
       OR NEW."follower-id" = NEW."following-id"
       OR NOT private.can_user_view_creator_content(
           NEW."follower-id", NEW."following-id"
       ) THEN
        RETURN NEW;
    END IF;

    -- The AFTER INSERT trigger must see the approved relationship.
    IF NOT EXISTS (
        SELECT 1
        FROM public.follows f
        WHERE f."follower-id" = NEW."follower-id"
          AND f."following-id" = NEW."following-id"
    ) THEN
        RETURN NEW;
    END IF;

    SELECT COALESCE(
        NULLIF(BTRIM(p.display_name), ''),
        NULLIF(BTRIM(p.username), ''),
        'Someone'
    )
    INTO v_actor_name
    FROM public."Profiles" p
    WHERE p.id = NEW."follower-id";

    IF NOT FOUND THEN
        RETURN NEW;
    END IF;

    INSERT INTO public.vibe_notifications (
        recipient_user_id, event_id, event_type, title, message
    )
    VALUES (
        NEW."following-id",
        'social:follow:' || NEW."follower-id"::text || ':' || NEW."following-id"::text,
        'follow',
        'New follower',
        COALESCE(v_actor_name, 'Someone') || ' started following you.'
    )
    ON CONFLICT (event_id) DO NOTHING;

    RETURN NEW;
EXCEPTION
    WHEN OTHERS THEN
        RAISE WARNING 'VibePK social notification failed (%): %', TG_NAME, SQLERRM;
        RETURN NEW;
END;
$function$;


CREATE OR REPLACE FUNCTION private.notify_social_comment()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
    v_recipient uuid;
    v_video_owner uuid;
    v_actor_name text;
    v_event_type text;
    v_title text;
    v_message text;
BEGIN
    SELECT v.user_id
    INTO v_video_owner
    FROM public.videos v
    WHERE v.id = NEW."video-id";

    IF v_video_owner IS NULL
       OR NEW."user-id" IS NULL
       OR NOT private.can_user_view_creator_content(
           NEW."user-id", v_video_owner
       ) THEN
        RETURN NEW;
    END IF;

    IF NEW."parent-comment-id" IS NULL THEN
        v_recipient := v_video_owner;
        v_event_type := 'comment';
        v_title := 'New comment';
        v_message := ' commented on your video.';
    ELSE
        SELECT c."user-id"
        INTO v_recipient
        FROM public.comments c
        WHERE c.id = NEW."parent-comment-id"
          AND c."video-id" = NEW."video-id";

        v_event_type := 'comment_reply';
        v_title := 'New reply';
        v_message := ' replied to your comment.';
    END IF;

    IF v_recipient IS NULL
       OR v_recipient = NEW."user-id"
       OR private.users_are_blocked(NEW."user-id", v_recipient)
       OR NOT private.can_user_view_creator_content(
           v_recipient, v_video_owner
       ) THEN
        RETURN NEW;
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public."Profiles" p
        WHERE p.id = NEW."user-id"
    ) OR NOT EXISTS (
        SELECT 1
        FROM public."Profiles" p
        WHERE p.id = v_recipient
    ) THEN
        RETURN NEW;
    END IF;

    SELECT COALESCE(
        NULLIF(BTRIM(p.display_name), ''),
        NULLIF(BTRIM(p.username), ''),
        'Someone'
    )
    INTO v_actor_name
    FROM public."Profiles" p
    WHERE p.id = NEW."user-id";

    INSERT INTO public.vibe_notifications (
        recipient_user_id, event_id, event_type, title, message
    )
    VALUES (
        v_recipient,
        'social:' || v_event_type || ':' || NEW.id::text,
        v_event_type,
        v_title,
        COALESCE(v_actor_name, 'Someone') || v_message
    )
    ON CONFLICT (event_id) DO NOTHING;

    RETURN NEW;
EXCEPTION
    WHEN OTHERS THEN
        RAISE WARNING 'VibePK social notification failed (%): %', TG_NAME, SQLERRM;
        RETURN NEW;
END;
$function$;

-- Remove legacy handlers to prevent duplicate notification processing.
DROP TRIGGER IF EXISTS notify_social_like_after_insert ON public.likes;
DROP TRIGGER IF EXISTS notify_social_follow_after_insert ON public.follows;
DROP TRIGGER IF EXISTS notify_social_comment_after_insert ON public.comments;

-- Attach social notification handlers to their source events.
DROP TRIGGER IF EXISTS trg_notify_social_like ON public.likes;
CREATE TRIGGER trg_notify_social_like
AFTER INSERT ON public.likes
FOR EACH ROW
EXECUTE FUNCTION private.notify_social_like();

DROP TRIGGER IF EXISTS trg_notify_social_follow ON public.follows;
CREATE TRIGGER trg_notify_social_follow
AFTER INSERT ON public.follows
FOR EACH ROW
EXECUTE FUNCTION private.notify_social_follow();

DROP TRIGGER IF EXISTS trg_notify_social_comment ON public.comments;
CREATE TRIGGER trg_notify_social_comment
AFTER INSERT ON public.comments
FOR EACH ROW
EXECUTE FUNCTION private.notify_social_comment();

REVOKE ALL ON FUNCTION private.notify_social_like()
FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION private.notify_social_follow()
FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION private.notify_social_comment()
FROM PUBLIC, anon, authenticated, service_role;

COMMIT;
