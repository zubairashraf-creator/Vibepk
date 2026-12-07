BEGIN;

-- Preserve the existing authenticated-admin grant path while recording
-- whether each permission was granted by a user or trusted operator.
ALTER TABLE public.platform_admin_permissions
    ALTER COLUMN granted_by DROP NOT NULL;

ALTER TABLE public.platform_admin_permissions
    ADD COLUMN grant_actor_type text NOT NULL DEFAULT 'user'
        CHECK (grant_actor_type IN ('user', 'operator')),
    ADD COLUMN grant_actor_label text;

ALTER TABLE public.platform_admin_permissions
    ADD CONSTRAINT platform_admin_permissions_grant_actor_check
    CHECK (
        (
            grant_actor_type = 'user'
            AND granted_by IS NOT NULL
            AND grant_actor_label IS NULL
        )
        OR
        (
            grant_actor_type = 'operator'
            AND granted_by IS NULL
            AND grant_actor_label IS NOT NULL
            AND char_length(btrim(grant_actor_label)) BETWEEN 3 AND 120
        )
    );

-- Bootstrap only the active, anchored Super Admin.
-- Abort rather than silently overwrite any unexpected permission state.
DO $$
DECLARE
    v_super_admin uuid;
    v_reason text := 'Initial VibePK Super Admin permission bootstrap';
    v_operator_label text := 'Supabase trusted database operator';
    v_permissions text[] := ARRAY[
        'manage_users',
        'moderate_content',
        'manage_reports',
        'manage_announcements',
        'view_analytics',
        'manage_support',
        'manage_platform_settings'
    ];
    v_count integer;
BEGIN
    SELECT a.user_id
      INTO v_super_admin
      FROM public.platform_admin_super_admin_anchor AS a
      JOIN public.platform_admins AS pa
        ON pa.user_id = a.user_id
     WHERE a.singleton IS TRUE
       AND pa.role = 'super_admin'
       AND pa.revoked_at IS NULL
     FOR UPDATE OF a, pa;

    IF v_super_admin IS NULL THEN
        RAISE EXCEPTION 'Active anchored Super Admin not found';
    END IF;

    SELECT count(*)
      INTO v_count
      FROM public.platform_admin_permissions
     WHERE user_id = v_super_admin;

    IF v_count <> 0 THEN
        RAISE EXCEPTION
            'Expected zero existing Super Admin permission rows; found %',
            v_count;
    END IF;

    INSERT INTO public.platform_admin_permissions (
        user_id,
        permission_key,
        granted_by,
        grant_actor_type,
        grant_actor_label,
        grant_reason,
        granted_at,
        revoked_at
    )
    SELECT
        v_super_admin,
        permission_key,
        NULL,
        'operator',
        v_operator_label,
        v_reason,
        now(),
        NULL
    FROM unnest(v_permissions) AS permission_key;

    INSERT INTO public.platform_admin_audit_logs (
        actor_type,
        actor_user_id,
        actor_label,
        target_user_id,
        action,
        details
    )
    VALUES (
        'operator',
        NULL,
        v_operator_label,
        v_super_admin,
        'super_admin_permissions_bootstrapped',
        jsonb_build_object(
            'permissions', to_jsonb(v_permissions),
            'reason', v_reason
        )
    );
END;
$$;

-- Explicitly preserve user attribution in the existing grant RPC.
CREATE OR REPLACE FUNCTION public.platform_admin_grant(
    p_user_id uuid,
    p_permissions text[],
    p_reason text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_actor uuid;
    v_permission text;
    v_rows integer;
    v_revoked_permissions text[] := ARRAY[]::text[];
    v_allowed text[] := ARRAY[
        'manage_users',
        'moderate_content',
        'manage_reports',
        'manage_announcements',
        'view_analytics',
        'manage_support',
        'manage_platform_settings'
    ];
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

    IF p_permissions IS NULL
       OR cardinality(p_permissions) = 0
       OR array_position(p_permissions, NULL) IS NOT NULL
       OR NOT (p_permissions <@ v_allowed) THEN
        RAISE EXCEPTION 'Invalid or empty permission list';
    END IF;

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

    INSERT INTO public.platform_admins (
        user_id, role, granted_by, grant_reason, granted_at, revoked_at
    )
    VALUES (
        p_user_id, 'platform_admin', v_actor, btrim(p_reason), now(), NULL
    )
    ON CONFLICT (user_id) DO UPDATE
       SET role = 'platform_admin',
           granted_by = EXCLUDED.granted_by,
           grant_reason = EXCLUDED.grant_reason,
           granted_at = now(),
           revoked_at = NULL
     WHERE public.platform_admins.role = 'platform_admin';

    GET DIAGNOSTICS v_rows = ROW_COUNT;

    IF v_rows = 0 THEN
        RAISE EXCEPTION 'Target is a Super Admin; this function cannot change that role';
    END IF;

    WITH revoked AS (
        UPDATE public.platform_admin_permissions
           SET revoked_at = now()
         WHERE user_id = p_user_id
           AND revoked_at IS NULL
           AND NOT (permission_key = ANY(p_permissions))
        RETURNING permission_key
    )
    SELECT COALESCE(
        pg_catalog.array_agg(permission_key),
        ARRAY[]::text[]
    )
      INTO v_revoked_permissions
      FROM revoked;

    FOREACH v_permission IN ARRAY p_permissions LOOP
        INSERT INTO public.platform_admin_permissions (
            user_id, permission_key, granted_by, grant_actor_type,
            grant_actor_label, grant_reason, granted_at, revoked_at
        )
        VALUES (
            p_user_id, v_permission, v_actor, 'user',
            NULL, btrim(p_reason), now(), NULL
        )
        ON CONFLICT (user_id, permission_key) DO UPDATE
           SET granted_by = EXCLUDED.granted_by,
               grant_actor_type = 'user',
               grant_actor_label = NULL,
               grant_reason = EXCLUDED.grant_reason,
               granted_at = now(),
               revoked_at = NULL;
    END LOOP;

    INSERT INTO public.platform_admin_audit_logs (
        actor_type, actor_user_id, target_user_id, action, details
    )
    VALUES (
        'user',
        v_actor,
        p_user_id,
        'platform_admin_role_granted_or_reactivated',
        jsonb_build_object('reason', btrim(p_reason))
    );

    INSERT INTO public.platform_admin_audit_logs (
        actor_type, actor_user_id, target_user_id, action, details
    )
    VALUES (
        'user',
        v_actor,
        p_user_id,
        'platform_admin_permissions_replaced',
        jsonb_build_object(
            'granted_or_reactivated', to_jsonb(p_permissions),
            'revoked', to_jsonb(v_revoked_permissions),
            'reason', btrim(p_reason)
        )
    );
END;
$$;

COMMIT;
