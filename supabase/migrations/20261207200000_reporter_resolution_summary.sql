BEGIN;

ALTER TABLE public.content_reports
    ADD COLUMN resolution_summary text;

ALTER TABLE public.content_reports
    ADD CONSTRAINT content_reports_resolution_summary_check
    CHECK (
        resolution_summary IS NULL
        OR (
            char_length(btrim(resolution_summary)) BETWEEN 1 AND 500
            AND status IN ('actioned', 'dismissed')
        )
    );

DROP FUNCTION public.review_content_report(uuid, text, text);

CREATE FUNCTION public.review_content_report(
    p_report_id uuid,
    p_status text,
    p_review_note text,
    p_resolution_summary text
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
    v_public_summary text;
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

    v_public_summary := NULLIF(btrim(p_resolution_summary), '');

    IF p_status IN ('actioned', 'dismissed') THEN
        IF v_public_summary IS NULL
           OR char_length(v_public_summary) > 500 THEN
            RAISE EXCEPTION 'A public resolution summary of 1 to 500 characters is required';
        END IF;
    ELSIF v_public_summary IS NOT NULL THEN
        RAISE EXCEPTION 'Resolution summary is only allowed for closed reports';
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
           resolution_summary = v_public_summary,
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

REVOKE ALL ON FUNCTION public.review_content_report(uuid, text, text, text)
    FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.review_content_report(uuid, text, text, text)
    TO authenticated;

DROP FUNCTION public.list_my_content_reports(integer, integer);

CREATE FUNCTION public.list_my_content_reports(
    p_limit integer DEFAULT 50,
    p_offset integer DEFAULT 0
)
RETURNS TABLE (
    report_id uuid,
    target_id text,
    reason text,
    status text,
    submitted_at timestamptz,
    reviewed_at timestamptz,
    resolution_summary text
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
           r.created_at, r.reviewed_at, r.resolution_summary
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

COMMIT;
