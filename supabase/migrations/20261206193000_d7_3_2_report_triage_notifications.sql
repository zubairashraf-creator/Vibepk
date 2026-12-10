BEGIN;

-- Notify only active platform admins with manage_reports permission.
-- Report submission must never fail because notification delivery fails.

CREATE OR REPLACE FUNCTION private.notify_report_moderators()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_priority text;
BEGIN
    v_priority := CASE NEW.reason
        WHEN 'hate_speech' THEN 'urgent'
        WHEN 'violence' THEN 'urgent'
        WHEN 'harassment' THEN 'high'
        WHEN 'nudity' THEN 'high'
        WHEN 'scam_fraud' THEN 'high'
        ELSE 'normal'
    END;

    INSERT INTO public.vibe_notifications (
        recipient_user_id,
        event_id,
        event_type,
        title,
        message
    )
    SELECT DISTINCT
        a.user_id,
        'content-report-received:' || NEW.id::text || ':' || a.user_id::text,
        'content_report_received',
        CASE v_priority
            WHEN 'urgent' THEN 'Urgent content report'
            WHEN 'high' THEN 'High-priority content report'
            ELSE 'New content report'
        END,
        'A video report (' || NEW.reason ||
        ') requires ' || upper(v_priority) ||
        ' priority human review.'
    FROM public.platform_admins AS a
    JOIN public.platform_admin_permissions AS p
      ON p.user_id = a.user_id
    WHERE a.revoked_at IS NULL
      AND a.role IN ('platform_admin', 'super_admin')
      AND p.permission_key = 'manage_reports'
      AND p.revoked_at IS NULL
    ON CONFLICT (event_id) DO NOTHING;

    RETURN NEW;

EXCEPTION
    WHEN OTHERS THEN
        RAISE WARNING
            'VibePK report moderator notification failed (%): %',
            TG_NAME, SQLERRM;
        RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.notify_report_moderators()
    FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER notify_report_moderators_after_insert
    AFTER INSERT ON public.content_reports
    FOR EACH ROW
    EXECUTE FUNCTION private.notify_report_moderators();

COMMIT;
