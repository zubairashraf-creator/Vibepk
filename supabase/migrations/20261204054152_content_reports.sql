BEGIN;

CREATE TABLE public.content_reports (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    reporter_user_id uuid NOT NULL
        REFERENCES auth.users(id) ON DELETE RESTRICT,
    target_type text NOT NULL CHECK (target_type = 'video'),
    target_id text NOT NULL
        CHECK (char_length(btrim(target_id)) BETWEEN 1 AND 128),
    target_owner_user_id uuid NOT NULL
        REFERENCES auth.users(id) ON DELETE RESTRICT,
    reason text NOT NULL CHECK (reason IN (
        'spam', 'harassment', 'hate_speech', 'nudity',
        'violence', 'misinformation', 'scam_fraud', 'other'
    )),
    details text CHECK (details IS NULL OR char_length(details) <= 1000),
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'in_review', 'actioned', 'dismissed')),
    reviewed_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
    reviewed_at timestamptz,
    review_note text CHECK (
        review_note IS NULL OR char_length(review_note) <= 1000
    ),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX content_reports_queue_idx
    ON public.content_reports(status, created_at DESC);

CREATE INDEX content_reports_target_idx
    ON public.content_reports(target_type, target_id);

CREATE UNIQUE INDEX content_reports_active_duplicate_idx
    ON public.content_reports(reporter_user_id, target_type, target_id)
    WHERE status IN ('pending', 'in_review');

ALTER TABLE public.content_reports ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.content_reports FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.content_reports
    FROM PUBLIC, anon, authenticated, service_role;

COMMENT ON TABLE public.content_reports IS
    'Private user reports; access is restricted to SECURITY DEFINER RPCs.';

CREATE TABLE private.video_moderation (
    video_id uuid PRIMARY KEY
        REFERENCES public.videos(id) ON DELETE CASCADE,
    report_id uuid NOT NULL
        REFERENCES public.content_reports(id) ON DELETE RESTRICT,
    previous_visibility text NOT NULL,
    status text NOT NULL CHECK (status IN ('removed', 'restored')),
    moderated_by uuid NOT NULL
        REFERENCES auth.users(id) ON DELETE RESTRICT,
    moderated_at timestamptz NOT NULL DEFAULT now(),
    restored_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
    restored_at timestamptz,
    restore_reason text CHECK (
        restore_reason IS NULL OR char_length(restore_reason) <= 500
    ),
    CHECK (
        (status = 'removed'
            AND restored_by IS NULL
            AND restored_at IS NULL
            AND restore_reason IS NULL)
        OR
        (status = 'restored'
            AND restored_by IS NOT NULL
            AND restored_at IS NOT NULL
            AND restore_reason IS NOT NULL)
    )
);

ALTER TABLE private.video_moderation ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.video_moderation FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE private.video_moderation
    FROM PUBLIC, anon, authenticated, service_role;

COMMENT ON TABLE private.video_moderation IS
    'Private, admin-controlled video moderation state.';

CREATE OR REPLACE FUNCTION private.enforce_video_moderation_visibility()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF EXISTS (
            SELECT 1
              FROM private.video_moderation AS m
             WHERE m.video_id = OLD.id
               AND m.status = 'removed'
        ) THEN
            NEW.visibility := 'moderation_hidden';
        ELSIF NEW.visibility = 'moderation_hidden' THEN
            RAISE EXCEPTION 'Reserved video visibility value';
        END IF;
    ELSIF NEW.visibility = 'moderation_hidden' THEN
        RAISE EXCEPTION 'Reserved video visibility value';
    END IF;

    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.enforce_video_moderation_visibility()
    FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER enforce_video_moderation_visibility
    BEFORE INSERT OR UPDATE OF visibility ON public.videos
    FOR EACH ROW
    EXECUTE FUNCTION private.enforce_video_moderation_visibility();

CREATE POLICY "Moderated videos are hidden"
    ON public.videos
    AS RESTRICTIVE
    FOR SELECT
    TO public
    USING (visibility <> 'moderation_hidden');

CREATE OR REPLACE FUNCTION public.submit_content_report(
    p_target_id text,
    p_reason text,
    p_details text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor uuid;
    v_owner uuid;
    v_target_id uuid;
    v_report_id uuid;
    v_recent_count integer;
    v_details text;
BEGIN
    IF COALESCE(auth.jwt() ->> 'role', '') <> 'authenticated' THEN
        RAISE EXCEPTION 'Authenticated user required';
    END IF;

    v_actor := auth.uid();

    IF v_actor IS NULL THEN
        RAISE EXCEPTION 'Authenticated user required';
    END IF;

    IF p_target_id IS NULL
       OR btrim(p_target_id) !~*
          '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        RAISE EXCEPTION 'Invalid video UUID';
    END IF;

    v_target_id := btrim(p_target_id)::uuid;

    IF p_reason IS NULL OR p_reason NOT IN (
        'spam', 'harassment', 'hate_speech', 'nudity',
        'violence', 'misinformation', 'scam_fraud', 'other'
    ) THEN
        RAISE EXCEPTION 'Invalid report reason';
    END IF;

    IF p_details IS NOT NULL AND char_length(p_details) > 1000 THEN
        RAISE EXCEPTION 'Report details are too long';
    END IF;

    v_details := NULLIF(btrim(p_details), '');

    PERFORM pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtext(v_actor::text)
    );

    SELECT count(*)::integer
      INTO v_recent_count
      FROM public.content_reports AS r
     WHERE r.reporter_user_id = v_actor
       AND r.created_at > now() - interval '1 hour';

    IF v_recent_count >= 10 THEN
        RAISE EXCEPTION 'Report submission limit reached';
    END IF;

    SELECT v.user_id
      INTO v_owner
      FROM public.videos AS v
     WHERE v.id = v_target_id
       AND v.visibility::text = 'public'
     LIMIT 1;

    IF NOT FOUND OR v_owner IS NULL THEN
        RAISE EXCEPTION 'Public video not found';
    END IF;

    IF v_owner = v_actor THEN
        RAISE EXCEPTION 'You cannot report your own video';
    END IF;

    INSERT INTO public.content_reports (
        reporter_user_id,
        target_type,
        target_id,
        target_owner_user_id,
        reason,
        details
    )
    VALUES (
        v_actor,
        'video',
        v_target_id::text,
        v_owner,
        p_reason,
        v_details
    )
    RETURNING id INTO v_report_id;

    RETURN v_report_id;

EXCEPTION
    WHEN unique_violation THEN
        RAISE EXCEPTION 'You have already reported this video';
END;
$$;

CREATE OR REPLACE FUNCTION public.list_content_reports(
    p_status text DEFAULT NULL,
    p_limit integer DEFAULT 50,
    p_offset integer DEFAULT 0
)
RETURNS TABLE (
    report_id uuid,
    reporter_user_id uuid,
    target_type text,
    target_id text,
    target_owner_user_id uuid,
    reason text,
    details text,
    status text,
    created_at timestamptz,
    reviewed_by uuid,
    reviewed_at timestamptz,
    review_note text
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
        'pending', 'in_review', 'actioned', 'dismissed'
    ) THEN
        RAISE EXCEPTION 'Invalid report status filter';
    END IF;

    RETURN QUERY
    SELECT r.id, r.reporter_user_id, r.target_type, r.target_id,
           r.target_owner_user_id, r.reason, r.details, r.status,
           r.created_at, r.reviewed_by, r.reviewed_at, r.review_note
      FROM public.content_reports AS r
     WHERE p_status IS NULL OR r.status = p_status
     ORDER BY r.created_at DESC
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 100)
    OFFSET GREATEST(COALESCE(p_offset, 0), 0);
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


CREATE OR REPLACE FUNCTION public.list_my_content_reports(
    p_limit integer DEFAULT 50,
    p_offset integer DEFAULT 0
)
RETURNS TABLE (
    report_id uuid,
    target_id text,
    reason text,
    status text,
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
    SELECT r.id, r.target_id, r.reason, r.status,
           r.created_at, r.reviewed_at
      FROM public.content_reports AS r
     WHERE r.reporter_user_id = v_actor
     ORDER BY r.created_at DESC
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 100)
    OFFSET GREATEST(COALESCE(p_offset, 0), 0);
END;
$$;

REVOKE ALL ON FUNCTION public.list_my_content_reports(integer, integer)
    FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_my_content_reports(integer, integer)
    TO authenticated;

CREATE OR REPLACE FUNCTION public.restore_moderated_video(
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
    v_report_id uuid;
    v_owner uuid;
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

    IF p_video_id IS NULL OR p_reason IS NULL
       OR char_length(btrim(p_reason)) NOT BETWEEN 10 AND 500 THEN
        RAISE EXCEPTION 'Valid restoration reason required';
    END IF;

    UPDATE private.video_moderation
       SET status = 'restored',
           restored_by = v_actor,
           restored_at = now(),
           restore_reason = btrim(p_reason)
     WHERE video_id = p_video_id
       AND status = 'removed'
    RETURNING report_id, previous_visibility
         INTO v_report_id, v_previous_visibility;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No active moderation record found';
    END IF;

    UPDATE public.videos
       SET visibility = v_previous_visibility
     WHERE id = p_video_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Moderated video no longer exists';
    END IF;

    SELECT r.target_owner_user_id
      INTO v_owner
      FROM public.content_reports AS r
     WHERE r.id = v_report_id;

    INSERT INTO public.platform_admin_audit_logs (
        actor_type, actor_user_id, target_user_id, action, details
    )
    VALUES (
        'user', v_actor, v_owner, 'video_moderation_restored',
        jsonb_build_object(
            'video_id', p_video_id,
            'report_id', v_report_id,
            'reason', btrim(p_reason)
        )
    );

    RETURN p_video_id;
END;
$$;

REVOKE ALL ON FUNCTION public.restore_moderated_video(uuid, text)
    FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.restore_moderated_video(uuid, text)
    TO authenticated;

REVOKE ALL ON FUNCTION public.submit_content_report(text, text, text)
    FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.submit_content_report(text, text, text)
    TO authenticated;

REVOKE ALL ON FUNCTION public.list_content_reports(text, integer, integer)
    FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_content_reports(text, integer, integer)
    TO authenticated;

REVOKE ALL ON FUNCTION public.review_content_report(uuid, text, text)
    FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.review_content_report(uuid, text, text)
    TO authenticated;

COMMIT;
