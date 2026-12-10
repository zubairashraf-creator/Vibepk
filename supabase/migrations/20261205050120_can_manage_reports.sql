BEGIN;

CREATE OR REPLACE FUNCTION public.can_manage_reports()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
    SELECT
        COALESCE(auth.jwt() ->> 'role', '') = 'authenticated'
        AND auth.uid() IS NOT NULL
        AND EXISTS (
            SELECT 1
              FROM public.platform_admins AS a
              JOIN public.platform_admin_permissions AS p
                ON p.user_id = a.user_id
             WHERE a.user_id = auth.uid()
               AND a.revoked_at IS NULL
               AND a.role IN ('platform_admin', 'super_admin')
               AND p.permission_key = 'manage_reports'
               AND p.revoked_at IS NULL
        );
$$;

REVOKE ALL ON FUNCTION public.can_manage_reports()
    FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION public.can_manage_reports()
    TO authenticated;

COMMIT;
