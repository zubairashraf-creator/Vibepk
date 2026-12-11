-- D7-6: Capture the actor's Platform Admin role and permissions
-- at the time each new audit event is inserted.
-- Existing audit history remains unchanged.

BEGIN;

ALTER TABLE public.platform_admin_audit_logs
    ADD COLUMN actor_role_at_action text
        CHECK (
            actor_role_at_action IS NULL
            OR actor_role_at_action IN ('super_admin', 'platform_admin')
        ),
    ADD COLUMN actor_permissions_at_action text[]
        NOT NULL DEFAULT ARRAY[]::text[]
        CHECK (
            actor_permissions_at_action <@
            ARRAY[
                'manage_users',
                'moderate_content',
                'manage_reports',
                'manage_announcements',
                'view_analytics',
                'manage_support',
                'manage_platform_settings'
            ]::text[]
        );

CREATE OR REPLACE FUNCTION public.platform_admin_capture_audit_actor_context()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    NEW.actor_role_at_action := NULL;
    NEW.actor_permissions_at_action := ARRAY[]::text[];

    IF NEW.actor_type = 'user'
       AND NEW.actor_user_id IS NOT NULL THEN

        SELECT pa.role
          INTO NEW.actor_role_at_action
          FROM public.platform_admins AS pa
         WHERE pa.user_id = NEW.actor_user_id
           AND pa.revoked_at IS NULL;

        IF NEW.actor_role_at_action = 'platform_admin' THEN
            SELECT COALESCE(
                array_agg(p.permission_key ORDER BY p.permission_key),
                ARRAY[]::text[]
            )
              INTO NEW.actor_permissions_at_action
              FROM public.platform_admin_permissions AS p
             WHERE p.user_id = NEW.actor_user_id
               AND p.revoked_at IS NULL;
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION
    public.platform_admin_capture_audit_actor_context()
    FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER platform_admin_audit_capture_actor_context
BEFORE INSERT ON public.platform_admin_audit_logs
FOR EACH ROW
EXECUTE FUNCTION public.platform_admin_capture_audit_actor_context();

COMMENT ON COLUMN public.platform_admin_audit_logs.actor_role_at_action IS
    'Platform Admin role snapshot captured when the audit event is inserted.';

COMMENT ON COLUMN public.platform_admin_audit_logs.actor_permissions_at_action IS
    'Active Platform Admin permission snapshot captured when the audit event is inserted.';

COMMIT;
