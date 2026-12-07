-- =========================================================
-- VibePK D7-3: Social activity notifications
-- Like, Follow, Comment and Comment Reply
-- =========================================================

CREATE OR REPLACE FUNCTION private.notify_social_like()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_recipient uuid;
    v_actor_name text;
BEGIN
    SELECT v.user_id
    INTO v_recipient
    FROM public.videos AS v
    WHERE v.id = NEW."video-id";

    IF v_recipient IS NULL OR v_recipient = NEW."user-id" THEN
        RETURN NEW;
    END IF;

    SELECT COALESCE(
        NULLIF(BTRIM(p.display_name), ''),
        NULLIF(BTRIM(p.username), ''),
        'Someone'
    )
    INTO v_actor_name
    FROM public."Profiles" AS p
    WHERE p.id = NEW."user-id";

    INSERT INTO public.vibe_notifications (
        recipient_user_id, event_id, event_type, title, message
    )
    VALUES (
        v_recipient,
        'social:like:' || NEW.id::text,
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
$$;

CREATE OR REPLACE FUNCTION private.notify_social_follow()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor_name text;
BEGIN
    IF NEW."follower-id" = NEW."following-id" THEN
        RETURN NEW;
    END IF;

    SELECT COALESCE(
        NULLIF(BTRIM(p.display_name), ''),
        NULLIF(BTRIM(p.username), ''),
        'Someone'
    )
    INTO v_actor_name
    FROM public."Profiles" AS p
    WHERE p.id = NEW."follower-id";

    INSERT INTO public.vibe_notifications (
        recipient_user_id, event_id, event_type, title, message
    )
    VALUES (
        NEW."following-id",
        'social:follow:' || NEW.id::text,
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
$$;

CREATE OR REPLACE FUNCTION private.notify_social_comment()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_recipient uuid;
    v_actor_name text;
    v_event_type text;
    v_title text;
    v_message text;
BEGIN
    IF NEW."parent-comment-id" IS NULL THEN
        SELECT v.user_id
        INTO v_recipient
        FROM public.videos AS v
        WHERE v.id = NEW."video-id";

        v_event_type := 'comment';
        v_title := 'New comment';
        v_message := ' commented on your video.';
    ELSE
        SELECT c."user-id"
        INTO v_recipient
        FROM public.comments AS c
        WHERE c.id = NEW."parent-comment-id"
          AND c."video-id" = NEW."video-id";

        v_event_type := 'comment_reply';
        v_title := 'New reply';
        v_message := ' replied to your comment.';
    END IF;

    IF v_recipient IS NULL OR v_recipient = NEW."user-id" THEN
        RETURN NEW;
    END IF;

    SELECT COALESCE(
        NULLIF(BTRIM(p.display_name), ''),
        NULLIF(BTRIM(p.username), ''),
        'Someone'
    )
    INTO v_actor_name
    FROM public."Profiles" AS p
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
$$;

REVOKE ALL ON FUNCTION private.notify_social_like()
    FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION private.notify_social_follow()
    FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION private.notify_social_comment()
    FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER notify_social_like_after_insert
    AFTER INSERT ON public.likes
    FOR EACH ROW
    EXECUTE FUNCTION private.notify_social_like();

CREATE TRIGGER notify_social_follow_after_insert
    AFTER INSERT ON public.follows
    FOR EACH ROW
    EXECUTE FUNCTION private.notify_social_follow();

CREATE TRIGGER notify_social_comment_after_insert
    AFTER INSERT ON public.comments
    FOR EACH ROW
    EXECUTE FUNCTION private.notify_social_comment();
