BEGIN;

-- D7-5: prevent permission self-lockout of the anchored Super Admin.
CREATE OR REPLACE FUNCTION public.platform_admin_revoke_permission(
    p_user_id uuid,
    p_permission_key text,
    p_reason text
)
RETURNS void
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

    IF v_actor IS NULL OR p_user_id IS NULL THEN
        RAISE EXCEPTION 'Actor and target user are required';
    END IF;

    IF p_reason IS NULL
       OR char_length(btrim(p_reason)) NOT BETWEEN 10 AND 500 THEN
        RAISE EXCEPTION 'Reason must contain 10 to 500 characters';
    END IF;

    IF p_permission_key IS NULL OR p_permission_key NOT IN (
        'manage_users',
        'moderate_content',
        'manage_reports',
        'manage_announcements',
        'view_analytics',
        'manage_support',
        'manage_platform_settings'
    ) THEN
        RAISE EXCEPTION 'Invalid permission key';
    END IF;

    -- Lock and verify the singleton anchor before locking the actor row.
    PERFORM 1
      FROM public.platform_admin_super_admin_anchor
     WHERE singleton IS TRUE
       AND user_id = v_actor
     FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Active anchored Super Admin authorization required';
    END IF;

    PERFORM 1
      FROM public.platform_admins
     WHERE user_id = v_actor
       AND role = 'super_admin'
       AND revoked_at IS NULL
     FOR SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Active Super Admin authorization required';
    END IF;

    -- The singleton anchor protects the Super Admin from self-lockout.
    IF EXISTS (
        SELECT 1
          FROM public.platform_admin_super_admin_anchor
         WHERE singleton IS TRUE
           AND user_id = p_user_id
    ) THEN
        RAISE EXCEPTION 'Anchored Super Admin permissions cannot be revoked';
    END IF;

    UPDATE public.platform_admin_permissions
       SET revoked_at = now()
     WHERE user_id = p_user_id
       AND permission_key = p_permission_key
       AND revoked_at IS NULL;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Active permission not found';
    END IF;

    INSERT INTO public.platform_admin_audit_logs (
        actor_type, actor_user_id, target_user_id, action, details
    )
    VALUES (
        'user',
        v_actor,
        p_user_id,
        'platform_admin_permission_revoked',
        jsonb_build_object(
            'permission', p_permission_key,
            'reason', btrim(p_reason)
        )
    );
END;
$$;

REVOKE ALL ON FUNCTION public.platform_admin_revoke_permission(uuid, text, text)
    FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION public.platform_admin_revoke_permission(uuid, text, text)
    TO authenticated;

COMMIT;
