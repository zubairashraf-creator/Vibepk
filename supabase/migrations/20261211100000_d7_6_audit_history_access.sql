-- D7-6: Dedicated audit-history permission and restricted read RPC.
-- Existing audit rows and actor snapshots remain unchanged.

BEGIN;

-- Extend the existing permission allowlists without rewriting prior migrations.
ALTER TABLE public.platform_admin_permissions
    DROP CONSTRAINT platform_admin_permissions_permission_key_check,
    ADD CONSTRAINT platform_admin_permissions_permission_key_check
    CHECK (permission_key IN (
        'manage_users',
        'moderate_content',
        'manage_reports',
        'manage_announcements',
        'view_analytics',
        'manage_support',
        'manage_platform_settings',
        'view_audit_logs'
    ));

ALTER TABLE public.platform_admin_audit_logs
    DROP CONSTRAINT platform_admin_audit_logs_actor_permissions_at_action_check,
    ADD CONSTRAINT platform_admin_audit_logs_actor_permissions_at_action_check
    CHECK (
        actor_permissions_at_action <@
        ARRAY[
            'manage_users',
            'moderate_content',
            'manage_reports',
            'manage_announcements',
            'view_analytics',
            'manage_support',
            'manage_platform_settings',
            'view_audit_logs'
        ]::text[]
    );

-- Extend the existing Super Admin-only grant/revoke allowlists.
DO $$
DECLARE
    v_definition text;
    v_updated text;
    v_signature regprocedure;
BEGIN
    FOREACH v_signature IN ARRAY ARRAY[
        'public.platform_admin_grant(uuid,text[],text)'::regprocedure,
        'public.platform_admin_revoke_permission(uuid,text,text)'::regprocedure
    ]
    LOOP
        SELECT pg_catalog.pg_get_functiondef(v_signature)
          INTO v_definition;

        v_updated := pg_catalog.replace(
            v_definition,
            '''manage_platform_settings''',
            '''manage_platform_settings'', ''view_audit_logs'''
        );

        IF v_updated = v_definition THEN
            RAISE EXCEPTION
                'Could not safely extend permission allowlist in %',
                v_signature;
        END IF;

        EXECUTE v_updated;
    END LOOP;
END;
$$;

-- Extend the D7-6 actor snapshot constraint as well.
-- The original trigger still captures the permission set at insertion time.
-- This is a constraint-only change; historical snapshots are not rewritten.

CREATE OR REPLACE FUNCTION public.get_platform_admin_audit_logs(
    p_limit integer DEFAULT 50,
    p_offset integer DEFAULT 0
)
RETURNS TABLE (
    id uuid,
    actor_type text,
    actor_user_id uuid,
    actor_label text,
    target_user_id uuid,
    action text,
    details jsonb,
    actor_role_at_action text,
    actor_permissions_at_action text[],
    created_at timestamptz
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
    v_actor uuid;
    v_jwt_role text;
    v_authorized boolean := false;
BEGIN
    v_jwt_role := COALESCE(auth.jwt() ->> 'role', '');

    IF v_jwt_role <> 'authenticated' THEN
        RAISE EXCEPTION 'Authenticated user required'
            USING ERRCODE = '42501';
    END IF;

    v_actor := auth.uid();

    IF v_actor IS NULL THEN
        RAISE EXCEPTION 'Authenticated user identity required'
            USING ERRCODE = '42501';
    END IF;

    IF p_limit IS NULL OR p_limit < 1 OR p_limit > 100
       OR p_offset IS NULL OR p_offset < 0 OR p_offset > 1000000 THEN
        RAISE EXCEPTION 'Invalid audit pagination; limit 1..100 and offset 0..1000000'
            USING ERRCODE = '22023';
    END IF;

    -- Super Admin access requires BOTH the singleton anchor and active role.
    SELECT EXISTS (
        SELECT 1
          FROM public.platform_admin_super_admin_anchor AS anchor
          JOIN public.platform_admins AS admin
            ON admin.user_id = anchor.user_id
         WHERE anchor.singleton IS TRUE
           AND anchor.user_id = v_actor
           AND admin.role = 'super_admin'
           AND admin.revoked_at IS NULL
    )
    INTO v_authorized;

    -- Otherwise require an active Platform Admin and dedicated permission.
    IF NOT v_authorized THEN
        SELECT EXISTS (
            SELECT 1
              FROM public.platform_admins AS admin
              JOIN public.platform_admin_permissions AS permission
                ON permission.user_id = admin.user_id
             WHERE admin.user_id = v_actor
               AND admin.role = 'platform_admin'
               AND admin.revoked_at IS NULL
               AND permission.permission_key = 'view_audit_logs'
               AND permission.revoked_at IS NULL
        )
        INTO v_authorized;
    END IF;

    IF NOT v_authorized THEN
        RAISE EXCEPTION 'Active audit-history permission required'
            USING ERRCODE = '42501';
    END IF;

    RETURN QUERY
    SELECT
        audit.id,
        audit.actor_type,
        audit.actor_user_id,
        audit.actor_label,
        audit.target_user_id,
        audit.action,
        audit.details,
        audit.actor_role_at_action,
        audit.actor_permissions_at_action,
        audit.created_at
    FROM public.platform_admin_audit_logs AS audit
    ORDER BY audit.created_at DESC, audit.id DESC
    LIMIT p_limit
    OFFSET p_offset;
END;
$function$;

REVOKE ALL ON FUNCTION
    public.get_platform_admin_audit_logs(integer, integer)
    FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION
    public.get_platform_admin_audit_logs(integer, integer)
    TO authenticated;

COMMENT ON FUNCTION
    public.get_platform_admin_audit_logs(integer, integer)
    IS 'Read-only paginated audit history for the anchored Super Admin or an active Platform Admin with view_audit_logs.';

COMMIT;
