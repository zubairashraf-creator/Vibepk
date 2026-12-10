BEGIN;

-- Existing moderation RPCs use moderation_hidden.
-- Preserve normal visibility values while allowing this reserved state.
ALTER TABLE public.videos
    DROP CONSTRAINT IF EXISTS videos_visibility_check;

ALTER TABLE public.videos
    ADD CONSTRAINT videos_visibility_check
    CHECK (visibility IN ('public', 'private', 'moderation_hidden'));

-- Restore the missing automatic moderation visibility enforcement.
DROP TRIGGER IF EXISTS enforce_video_moderation_visibility
    ON public.videos;

CREATE TRIGGER enforce_video_moderation_visibility
    BEFORE INSERT OR UPDATE OF visibility ON public.videos
    FOR EACH ROW
    EXECUTE FUNCTION private.enforce_video_moderation_visibility();


-- =========================================================
-- 1. CREATOR APPEALS
-- =========================================================

CREATE TABLE public.content_appeals (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    video_id uuid NOT NULL
        REFERENCES public.videos(id) ON DELETE CASCADE,
    creator_user_id uuid NOT NULL
        REFERENCES auth.users(id) ON DELETE CASCADE,
    moderation_at timestamptz NOT NULL,
    reason text NOT NULL
        CHECK (char_length(btrim(reason)) BETWEEN 10 AND 2000),
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'in_review', 'overturned', 'upheld')),
    decision_note text
        CHECK (decision_note IS NULL OR char_length(decision_note) <= 1000),
    reviewed_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
    reviewed_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CHECK (
        (status = 'pending'
            AND reviewed_by IS NULL AND reviewed_at IS NULL)
        OR
        (status IN ('in_review', 'overturned', 'upheld')
            AND reviewed_by IS NOT NULL AND reviewed_at IS NOT NULL)
    )
);

CREATE UNIQUE INDEX content_appeals_one_per_moderation_event
    ON public.content_appeals(video_id, moderation_at);

CREATE INDEX content_appeals_creator_history
    ON public.content_appeals(creator_user_id, created_at DESC);

CREATE INDEX content_appeals_admin_queue
    ON public.content_appeals(status, created_at DESC);

ALTER TABLE public.content_appeals ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.content_appeals FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.content_appeals
    FROM PUBLIC, anon, authenticated, service_role;


-- =========================================================
-- 2. SERVER-PERSISTED USER NOTIFICATIONS
-- =========================================================

CREATE TABLE public.vibe_notifications (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    recipient_user_id uuid NOT NULL
        REFERENCES auth.users(id) ON DELETE CASCADE,
    event_id text NOT NULL UNIQUE,
    event_type text NOT NULL,
    title text NOT NULL,
    message text NOT NULL,
    is_read boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX vibe_notifications_recipient_history
    ON public.vibe_notifications(recipient_user_id, created_at DESC);

ALTER TABLE public.vibe_notifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.vibe_notifications FORCE ROW LEVEL SECURITY;

CREATE POLICY "Users can read own notifications"
    ON public.vibe_notifications
    FOR SELECT TO authenticated
    USING (recipient_user_id = (SELECT auth.uid()));

CREATE POLICY "Users can update own notification read state"
    ON public.vibe_notifications
    FOR UPDATE TO authenticated
    USING (recipient_user_id = (SELECT auth.uid()))
    WITH CHECK (recipient_user_id = (SELECT auth.uid()));

REVOKE ALL ON TABLE public.vibe_notifications
    FROM PUBLIC, anon, authenticated, service_role;

GRANT SELECT ON TABLE public.vibe_notifications TO authenticated;
GRANT UPDATE (is_read) ON TABLE public.vibe_notifications TO authenticated;


-- =========================================================
-- 3. INTERNAL NOTIFICATION TRIGGERS
-- =========================================================

CREATE OR REPLACE FUNCTION private.notify_content_report_owner()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    IF NEW.status IN ('actioned', 'dismissed')
       AND OLD.status IS DISTINCT FROM NEW.status THEN

        INSERT INTO public.vibe_notifications (
            recipient_user_id, event_id, event_type, title, message
        )
        VALUES (
            NEW.target_owner_user_id,
            'content-report:' || NEW.id::text || ':' || NEW.status,
            'content_moderation',
            CASE WHEN NEW.status = 'actioned'
                THEN 'Your video was removed'
                ELSE 'Content report reviewed'
            END,
            CASE WHEN NEW.status = 'actioned'
                THEN 'A review found a content-policy issue with your video. You can submit an appeal.'
                ELSE 'A report about your video was reviewed. No removal action was taken.'
            END
        )
        ON CONFLICT (event_id) DO NOTHING;
    END IF;

    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.notify_content_report_owner()
    FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER notify_content_report_owner_after_review
    AFTER UPDATE OF status ON public.content_reports
    FOR EACH ROW
    EXECUTE FUNCTION private.notify_content_report_owner();


CREATE OR REPLACE FUNCTION private.notify_content_appeal_creator()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    IF NEW.status IN ('overturned', 'upheld')
       AND OLD.status IS DISTINCT FROM NEW.status THEN

        INSERT INTO public.vibe_notifications (
            recipient_user_id, event_id, event_type, title, message
        )
        VALUES (
            NEW.creator_user_id,
            'content-appeal:' || NEW.id::text || ':' || NEW.status,
            'content_appeal',
            CASE WHEN NEW.status = 'overturned'
                THEN 'Your appeal was approved'
                ELSE 'Your appeal decision is ready'
            END,
            CASE WHEN NEW.status = 'overturned'
                THEN 'Your appeal was successful. Your video has been restored.'
                ELSE 'Your appeal was reviewed. The video removal remains in effect.'
            END
        )
        ON CONFLICT (event_id) DO NOTHING;
    END IF;

    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.notify_content_appeal_creator()
    FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER notify_content_appeal_creator_after_decision
    AFTER UPDATE OF status ON public.content_appeals
    FOR EACH ROW
    EXECUTE FUNCTION private.notify_content_appeal_creator();


-- =========================================================
-- 4. CREATOR SUBMITS AN APPEAL
-- =========================================================

CREATE OR REPLACE FUNCTION public.submit_content_appeal(
    p_video_id uuid,
    p_reason text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor uuid;
    v_owner uuid;
    v_visibility text;
    v_moderation private.video_moderation%ROWTYPE;
    v_recent_count integer;
    v_appeal_id uuid;
BEGIN
    IF COALESCE(auth.jwt() ->> 'role', '') <> 'authenticated' THEN
        RAISE EXCEPTION 'Authenticated user required';
    END IF;

    v_actor := auth.uid();

    IF v_actor IS NULL OR p_video_id IS NULL
       OR p_reason IS NULL
       OR char_length(btrim(p_reason)) NOT BETWEEN 10 AND 2000 THEN
        RAISE EXCEPTION 'Valid appeal reason and video are required';
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext(v_actor::text));

    SELECT v.user_id, v.visibility
      INTO v_owner, v_visibility
      FROM public.videos AS v
     WHERE v.id = p_video_id
     FOR UPDATE;

    IF NOT FOUND OR v_owner <> v_actor THEN
        RAISE EXCEPTION 'Only the video creator can appeal this video';
    END IF;

    SELECT *
      INTO v_moderation
      FROM private.video_moderation AS m
     WHERE m.video_id = p_video_id
     FOR UPDATE;

    IF NOT FOUND OR v_moderation.status <> 'removed'
       OR v_visibility <> 'moderation_hidden' THEN
        RAISE EXCEPTION 'No active video removal is eligible for appeal';
    END IF;

    SELECT count(*)
      INTO v_recent_count
      FROM public.content_appeals AS a
     WHERE a.creator_user_id = v_actor
       AND a.created_at > now() - interval '30 days';

    IF v_recent_count >= 5 THEN
        RAISE EXCEPTION 'Appeal submission limit reached';
    END IF;

    INSERT INTO public.content_appeals (
        video_id, creator_user_id, moderation_at, reason
    )
    VALUES (
        p_video_id, v_actor, v_moderation.moderated_at, btrim(p_reason)
    )
    RETURNING id INTO v_appeal_id;

    RETURN v_appeal_id;
END;
$$;


-- =========================================================
-- 5. CREATOR APPEAL HISTORY
-- =========================================================

CREATE OR REPLACE FUNCTION public.list_my_content_appeals(
    p_limit integer DEFAULT 50,
    p_offset integer DEFAULT 0
)
RETURNS TABLE (
    appeal_id uuid,
    video_id uuid,
    reason text,
    status text,
    decision_note text,
    submitted_at timestamptz,
    reviewed_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor uuid;
BEGIN
    IF COALESCE(auth.jwt() ->> 'role', '') <> 'authenticated' THEN
        RAISE EXCEPTION 'Authenticated user required';
    END IF;

    v_actor := auth.uid();

    IF v_actor IS NULL THEN
        RAISE EXCEPTION 'Authenticated user required';
    END IF;

    RETURN QUERY
    SELECT a.id, a.video_id, a.reason, a.status,
           a.decision_note, a.created_at, a.reviewed_at
      FROM public.content_appeals AS a
     WHERE a.creator_user_id = v_actor
     ORDER BY a.created_at DESC
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 100)
    OFFSET GREATEST(COALESCE(p_offset, 0), 0);
END;
$$;


-- =========================================================
-- 6. ADMIN APPEAL QUEUE
-- =========================================================

CREATE OR REPLACE FUNCTION public.list_content_appeals(
    p_status text DEFAULT NULL,
    p_limit integer DEFAULT 50,
    p_offset integer DEFAULT 0
)
RETURNS TABLE (
    appeal_id uuid,
    video_id uuid,
    creator_user_id uuid,
    reason text,
    status text,
    decision_note text,
    submitted_at timestamptz,
    reviewed_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor uuid;
BEGIN
    IF COALESCE(auth.jwt() ->> 'role', '') <> 'authenticated' THEN
        RAISE EXCEPTION 'Authenticated user required';
    END IF;

    v_actor := auth.uid();

    IF v_actor IS NULL OR NOT EXISTS (
        SELECT 1
          FROM public.platform_admins AS a
          JOIN public.platform_admin_permissions AS p
            ON p.user_id = a.user_id
         WHERE a.user_id = v_actor
           AND a.revoked_at IS NULL
           AND a.role IN ('platform_admin', 'super_admin')
           AND p.permission_key = 'manage_reports'
           AND p.revoked_at IS NULL
    ) THEN
        RAISE EXCEPTION 'Active manage_reports permission required';
    END IF;

    IF p_status IS NOT NULL AND p_status NOT IN (
        'pending', 'in_review', 'overturned', 'upheld'
    ) THEN
        RAISE EXCEPTION 'Invalid appeal status filter';
    END IF;

    RETURN QUERY
    SELECT a.id, a.video_id, a.creator_user_id, a.reason,
           a.status, a.decision_note, a.created_at, a.reviewed_at
      FROM public.content_appeals AS a
     WHERE p_status IS NULL OR a.status = p_status
     ORDER BY a.created_at DESC
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 100)
    OFFSET GREATEST(COALESCE(p_offset, 0), 0);
END;
$$;


-- =========================================================
-- 7. ADMIN REVIEWS AN APPEAL
-- =========================================================

CREATE OR REPLACE FUNCTION public.review_content_appeal(
    p_appeal_id uuid,
    p_status text,
    p_decision_note text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor uuid;
    v_appeal public.content_appeals%ROWTYPE;
    v_video_owner uuid;
    v_current_moderated_at timestamptz;
    v_previous_visibility text;
BEGIN
    IF COALESCE(auth.jwt() ->> 'role', '') <> 'authenticated' THEN
        RAISE EXCEPTION 'Authenticated user required';
    END IF;

    v_actor := auth.uid();

    IF v_actor IS NULL OR NOT EXISTS (
        SELECT 1
          FROM public.platform_admins AS a
          JOIN public.platform_admin_permissions AS p
            ON p.user_id = a.user_id
         WHERE a.user_id = v_actor
           AND a.revoked_at IS NULL
           AND a.role IN ('platform_admin', 'super_admin')
           AND p.permission_key = 'manage_reports'
           AND p.revoked_at IS NULL
    ) THEN
        RAISE EXCEPTION 'Active manage_reports permission required';
    END IF;

    IF p_appeal_id IS NULL OR p_status IS NULL
       OR p_status NOT IN ('in_review', 'overturned', 'upheld') THEN
        RAISE EXCEPTION 'Invalid appeal review request';
    END IF;

    IF p_decision_note IS NOT NULL
       AND char_length(p_decision_note) > 1000 THEN
        RAISE EXCEPTION 'Decision note is too long';
    END IF;

    SELECT *
      INTO v_appeal
      FROM public.content_appeals AS a
     WHERE a.id = p_appeal_id
     FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Appeal not found';
    END IF;

    IF v_appeal.status IN ('overturned', 'upheld') THEN
        RAISE EXCEPTION 'Appeal has already received a final decision';
    END IF;

    SELECT v.user_id
      INTO v_video_owner
      FROM public.videos AS v
     WHERE v.id = v_appeal.video_id
     FOR UPDATE;

    IF NOT FOUND OR v_video_owner <> v_appeal.creator_user_id THEN
        RAISE EXCEPTION 'Video missing or creator mismatch';
    END IF;

    SELECT m.moderated_at
      INTO v_current_moderated_at
      FROM private.video_moderation AS m
     WHERE m.video_id = v_appeal.video_id
       AND m.status = 'removed'
     FOR UPDATE;

    IF NOT FOUND
       OR v_current_moderated_at IS DISTINCT FROM v_appeal.moderation_at THEN
        RAISE EXCEPTION 'Appeal is stale: moderation event has changed';
    END IF;

    IF p_status = 'overturned' THEN
        UPDATE private.video_moderation AS m
           SET status = 'restored',
               restored_by = v_actor,
               restored_at = now(),
               restore_reason = 'Creator appeal approved'
         WHERE m.video_id = v_appeal.video_id
           AND m.status = 'removed'
           AND m.moderated_at = v_appeal.moderation_at
        RETURNING m.previous_visibility
             INTO v_previous_visibility;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Active moderation record not found';
        END IF;

        UPDATE public.videos
           SET visibility = v_previous_visibility
         WHERE id = v_appeal.video_id
           AND user_id = v_appeal.creator_user_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Video missing or creator mismatch';
        END IF;
    END IF;

    UPDATE public.content_appeals
       SET status = p_status,
           decision_note = NULLIF(btrim(p_decision_note), ''),
           reviewed_by = v_actor,
           reviewed_at = now(),
           updated_at = now()
     WHERE id = p_appeal_id;

    INSERT INTO public.platform_admin_audit_logs (
        actor_type, actor_user_id, target_user_id, action, details
    )
    VALUES (
        'user',
        v_actor,
        v_appeal.creator_user_id,
        'content_appeal_reviewed',
        jsonb_build_object(
            'appeal_id', p_appeal_id,
            'video_id', v_appeal.video_id,
            'previous_status', v_appeal.status,
            'new_status', p_status,
            'decision_note', NULLIF(btrim(p_decision_note), '')
        )
    );

    RETURN p_appeal_id;
END;
$$;


CREATE OR REPLACE FUNCTION public.review_content_report(
    p_report_id uuid,
    p_status text,
    p_review_note text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor uuid;
    v_report public.content_reports%ROWTYPE;
    v_affected integer;
    v_locked_video_id uuid;
BEGIN
    IF COALESCE(auth.jwt() ->> 'role', '') <> 'authenticated' THEN
        RAISE EXCEPTION 'Authenticated user required';
    END IF;

    v_actor := auth.uid();

    IF v_actor IS NULL OR NOT EXISTS (
        SELECT 1
          FROM public.platform_admins AS a
          JOIN public.platform_admin_permissions AS p
            ON p.user_id = a.user_id
         WHERE a.user_id = v_actor
           AND a.revoked_at IS NULL
           AND a.role IN ('platform_admin', 'super_admin')
           AND p.permission_key = 'manage_reports'
           AND p.revoked_at IS NULL
    ) THEN
        RAISE EXCEPTION 'Active manage_reports permission required';
    END IF;

    IF p_report_id IS NULL OR p_status IS NULL OR p_status NOT IN (
        'in_review', 'actioned', 'dismissed'
    ) THEN
        RAISE EXCEPTION 'Invalid report review request';
    END IF;

    IF p_review_note IS NOT NULL AND char_length(p_review_note) > 1000 THEN
        RAISE EXCEPTION 'Review note is too long';
    END IF;

    SELECT *
      INTO v_report
      FROM public.content_reports AS r
     WHERE r.id = p_report_id
     FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Report not found';
    END IF;

    IF v_report.status IN ('actioned', 'dismissed') THEN
        RAISE EXCEPTION 'Report has already been closed';
    END IF;

    IF p_status = 'actioned' THEN
        SELECT v.id
          INTO v_locked_video_id
          FROM public.videos AS v
         WHERE v.id = v_report.target_id::uuid
           AND v.user_id = v_report.target_owner_user_id
         FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Target video missing or owner mismatch';
        END IF;

        INSERT INTO private.video_moderation AS current_moderation (
            video_id, report_id, previous_visibility,
            status, moderated_by, moderated_at
        )
        SELECT v.id, p_report_id, v.visibility,
               'removed', v_actor, now()
          FROM public.videos AS v
         WHERE v.id = v_report.target_id::uuid
           AND v.user_id = v_report.target_owner_user_id
        ON CONFLICT (video_id) DO UPDATE
           SET previous_visibility = CASE
                   WHEN current_moderation.status = 'removed'
                   THEN current_moderation.previous_visibility
                   ELSE EXCLUDED.previous_visibility
               END,
               report_id = EXCLUDED.report_id,
               status = 'removed',
               moderated_by = EXCLUDED.moderated_by,
               moderated_at = now(),
               restored_by = NULL,
               restored_at = NULL,
               restore_reason = NULL;

        UPDATE public.videos AS v
           SET visibility = 'moderation_hidden'
         WHERE v.id = v_report.target_id::uuid
           AND v.user_id = v_report.target_owner_user_id;

        GET DIAGNOSTICS v_affected = ROW_COUNT;
        IF v_affected <> 1 THEN
            RAISE EXCEPTION 'Target video missing or owner mismatch';
        END IF;
    END IF;

    UPDATE public.content_reports
       SET status = p_status,
           reviewed_by = v_actor,
           reviewed_at = now(),
           review_note = NULLIF(btrim(p_review_note), ''),
           updated_at = now()
     WHERE id = p_report_id;

    INSERT INTO public.platform_admin_audit_logs (
        actor_type, actor_user_id, target_user_id, action, details
    )
    VALUES (
        'user',
        v_actor,
        v_report.target_owner_user_id,
        'content_report_reviewed',
        jsonb_build_object(
            'report_id', p_report_id,
            'target_type', v_report.target_type,
            'target_id', v_report.target_id,
            'reason', v_report.reason,
            'previous_status', v_report.status,
            'new_status', p_status,
            'review_note', NULLIF(btrim(p_review_note), '')
        )
    );

    RETURN p_report_id;
END;
$$;


-- =========================================================
-- 7. CREATOR'S ELIGIBLE REMOVED VIDEOS
-- =========================================================

CREATE OR REPLACE FUNCTION public.list_my_appealable_videos()
RETURNS TABLE (
    video_id uuid,
    caption text,
    created_at timestamptz,
    moderated_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor uuid;
BEGIN
    IF COALESCE(auth.jwt() ->> 'role', '') <> 'authenticated' THEN
        RAISE EXCEPTION 'Authenticated user required';
    END IF;

    v_actor := auth.uid();

    IF v_actor IS NULL THEN
        RAISE EXCEPTION 'Authenticated user required';
    END IF;

    RETURN QUERY
    SELECT v.id, v.caption, v.created_at, m.moderated_at
      FROM public.videos AS v
      JOIN private.video_moderation AS m
        ON m.video_id = v.id
     WHERE v.user_id = v_actor
       AND v.visibility = 'moderation_hidden'
       AND m.status = 'removed'
       AND NOT EXISTS (
           SELECT 1
             FROM public.content_appeals AS a
            WHERE a.video_id = v.id
              AND a.moderation_at = m.moderated_at
       )
     ORDER BY m.moderated_at DESC;
END;
$$;


-- =========================================================
-- 8. RPC ACCESS
-- =========================================================

REVOKE ALL ON FUNCTION public.submit_content_appeal(uuid, text)
    FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.submit_content_appeal(uuid, text)
    TO authenticated;

REVOKE ALL ON FUNCTION public.list_my_content_appeals(integer, integer)
    FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_my_content_appeals(integer, integer)
    TO authenticated;

REVOKE ALL ON FUNCTION public.list_content_appeals(text, integer, integer)
    FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_content_appeals(text, integer, integer)
    TO authenticated;

REVOKE ALL ON FUNCTION public.review_content_appeal(uuid, text, text)
    FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.review_content_appeal(uuid, text, text)
    TO authenticated;

REVOKE ALL ON FUNCTION public.review_content_report(uuid, text, text)
    FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.review_content_report(uuid, text, text)
    TO authenticated;

REVOKE ALL ON FUNCTION public.list_my_appealable_videos()
    FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_my_appealable_videos()
    TO authenticated;

COMMIT;
