-- VibePK Platform Admin Security
-- Additive migration. Does not modify wallet_admins or wallet migrations.
-- Super Admin membership is provisioned only by a trusted DB operator.

BEGIN;

CREATE TABLE public.platform_admins (
    user_id uuid PRIMARY KEY
        REFERENCES auth.users(id) ON DELETE RESTRICT,
    role text NOT NULL
        CHECK (role IN ('super_admin', 'platform_admin')),
    granted_by uuid
        REFERENCES auth.users(id) ON DELETE RESTRICT,
    grant_actor_type text NOT NULL DEFAULT 'user'
        CHECK (grant_actor_type IN ('user', 'operator')),
    grant_actor_label text,
    grant_reason text NOT NULL
        CHECK (char_length(btrim(grant_reason)) BETWEEN 10 AND 500),
    granted_at timestamptz NOT NULL DEFAULT now(),
    revoked_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT platform_admins_revocation_time_check
        CHECK (revoked_at IS NULL OR revoked_at >= granted_at),
    CONSTRAINT platform_admins_grant_actor_check CHECK (
        (grant_actor_type = 'user'
            AND granted_by IS NOT NULL
            AND grant_actor_label IS NULL)
        OR
        (grant_actor_type = 'operator'
            AND granted_by IS NULL
            AND grant_actor_label IS NOT NULL
            AND char_length(btrim(grant_actor_label)) BETWEEN 3 AND 120)
    )
);

CREATE INDEX platform_admins_active_role_idx
    ON public.platform_admins(role)
    WHERE revoked_at IS NULL;



-- A private singleton pointer to the one protected active Super Admin.
-- Empty only during trusted-operator bootstrap.
CREATE TABLE public.platform_admin_super_admin_anchor (
    singleton boolean PRIMARY KEY DEFAULT TRUE
        CHECK (singleton IS TRUE),
    user_id uuid NOT NULL UNIQUE
        REFERENCES public.platform_admins(user_id)
        ON UPDATE RESTRICT ON DELETE RESTRICT,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.platform_admin_permissions (
    user_id uuid NOT NULL
        REFERENCES public.platform_admins(user_id) ON DELETE RESTRICT,
    permission_key text NOT NULL
        CHECK (permission_key IN (
            'manage_users',
            'moderate_content',
            'manage_reports',
            'manage_announcements',
            'view_analytics',
            'manage_support',
            'manage_platform_settings'
        )),
    granted_by uuid NOT NULL
        REFERENCES auth.users(id) ON DELETE RESTRICT,
    grant_reason text NOT NULL
        CHECK (char_length(btrim(grant_reason)) BETWEEN 10 AND 500),
    granted_at timestamptz NOT NULL DEFAULT now(),
    revoked_at timestamptz,
    CONSTRAINT platform_admin_permissions_pk
        PRIMARY KEY (user_id, permission_key),
    CONSTRAINT platform_admin_permissions_revocation_check
        CHECK (revoked_at IS NULL OR revoked_at >= granted_at)
);

CREATE INDEX platform_admin_permissions_active_idx
    ON public.platform_admin_permissions(user_id)
    WHERE revoked_at IS NULL;

CREATE TABLE public.platform_admin_audit_logs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    actor_type text NOT NULL DEFAULT 'user'
        CHECK (actor_type IN ('user', 'operator')),
    actor_user_id uuid
        REFERENCES auth.users(id) ON DELETE RESTRICT,
    actor_label text,
    target_user_id uuid
        REFERENCES auth.users(id) ON DELETE RESTRICT,
    action text NOT NULL,
    details jsonb NOT NULL DEFAULT '{}'::jsonb
        CHECK (jsonb_typeof(details) = 'object'),
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT platform_admin_audit_actor_check CHECK (
        (actor_type = 'user'
            AND actor_user_id IS NOT NULL
            AND actor_label IS NULL)
        OR
        (actor_type = 'operator'
            AND actor_user_id IS NULL
            AND actor_label IS NOT NULL
            AND char_length(btrim(actor_label)) BETWEEN 3 AND 120)
    )
);

CREATE INDEX platform_admin_audit_logs_created_idx
    ON public.platform_admin_audit_logs(created_at DESC);

CREATE INDEX platform_admin_audit_logs_actor_idx
    ON public.platform_admin_audit_logs(
        actor_type, actor_user_id, created_at DESC
    );

-- No direct client access, including service_role table access.
ALTER TABLE public.platform_admins ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.platform_admins FORCE ROW LEVEL SECURITY;
ALTER TABLE public.platform_admin_permissions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.platform_admin_permissions FORCE ROW LEVEL SECURITY;
ALTER TABLE public.platform_admin_audit_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.platform_admin_audit_logs FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.platform_admins
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.platform_admin_permissions
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.platform_admin_audit_logs
    FROM PUBLIC, anon, authenticated, service_role;

ALTER TABLE public.platform_admin_super_admin_anchor ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.platform_admin_super_admin_anchor FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.platform_admin_super_admin_anchor
    FROM PUBLIC, anon, authenticated, service_role;



-- Acquire the singleton anchor lock before any registry row locks.
CREATE OR REPLACE FUNCTION public.platform_admin_lock_registry_anchor()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    PERFORM 1
      FROM public.platform_admin_super_admin_anchor
     WHERE singleton IS TRUE
     FOR UPDATE;

    RETURN NULL;
END;
$$;

CREATE TRIGGER platform_admin_registry_anchor_lock
BEFORE INSERT OR UPDATE OR DELETE ON public.platform_admins
FOR EACH STATEMENT
EXECUTE FUNCTION public.platform_admin_lock_registry_anchor();

-- The anchor, not a statement-snapshot count, protects the final Super Admin.
CREATE OR REPLACE FUNCTION public.platform_admin_protect_anchor_super_admin()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_anchor_user_id uuid;
BEGIN
    SELECT user_id
      INTO v_anchor_user_id
      FROM public.platform_admin_super_admin_anchor
     WHERE singleton IS TRUE;

    IF TG_OP = 'INSERT' THEN
        RETURN NEW;
    END IF;

    IF v_anchor_user_id IS NULL THEN
        RAISE EXCEPTION
            'Super Admin anchor must be initialized before registry updates or deletes';
    END IF;

    IF OLD.user_id = v_anchor_user_id THEN
        IF TG_OP = 'DELETE' THEN
            RAISE EXCEPTION
                'The anchored Super Admin cannot be deleted';
        END IF;

        IF NEW.user_id IS DISTINCT FROM OLD.user_id
           OR NEW.role IS DISTINCT FROM 'super_admin'
           OR NEW.revoked_at IS NOT NULL THEN
            RAISE EXCEPTION
                'The anchored Super Admin cannot be downgraded, revoked or replaced directly';
        END IF;
    END IF;

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER platform_admin_anchor_super_admin_guard
BEFORE UPDATE OR DELETE ON public.platform_admins
FOR EACH ROW
EXECUTE FUNCTION public.platform_admin_protect_anchor_super_admin();

-- Only a trusted operator can change the anchor (table ACL is revoked).
-- Any new anchor must point to an existing active Super Admin.
CREATE OR REPLACE FUNCTION public.platform_admin_guard_super_admin_anchor()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_is_active boolean;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Super Admin anchor cannot be deleted';
    END IF;

    IF NEW.singleton IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'Super Admin anchor singleton key is immutable';
    END IF;

    IF TG_OP = 'UPDATE'
       AND (
           NEW.singleton IS DISTINCT FROM OLD.singleton
           OR NEW.created_at IS DISTINCT FROM OLD.created_at
       ) THEN
        RAISE EXCEPTION 'Only the anchored Super Admin identity may be transferred';
    END IF;

    SELECT (role = 'super_admin' AND revoked_at IS NULL)
      INTO v_is_active
      FROM public.platform_admins
     WHERE user_id = NEW.user_id;

    IF COALESCE(v_is_active, FALSE) IS NOT TRUE THEN
        RAISE EXCEPTION
            'Anchor must reference an active Super Admin';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER platform_admin_super_admin_anchor_guard
BEFORE INSERT OR UPDATE OR DELETE
ON public.platform_admin_super_admin_anchor
FOR EACH ROW
EXECUTE FUNCTION public.platform_admin_guard_super_admin_anchor();
-- Prevent bypassing row-level protections with TRUNCATE.
CREATE OR REPLACE FUNCTION public.platform_admin_reject_registry_truncate()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    RAISE EXCEPTION 'Platform admin registry cannot be truncated';
END;
$$;

CREATE TRIGGER platform_admin_registry_no_truncate
BEFORE TRUNCATE ON public.platform_admins
FOR EACH STATEMENT
EXECUTE FUNCTION public.platform_admin_reject_registry_truncate();


CREATE TRIGGER platform_admin_super_admin_anchor_no_truncate
BEFORE TRUNCATE ON public.platform_admin_super_admin_anchor
FOR EACH STATEMENT
EXECUTE FUNCTION public.platform_admin_reject_registry_truncate();


-- Audit history is append-only.
CREATE OR REPLACE FUNCTION public.platform_admin_reject_audit_mutation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    RAISE EXCEPTION 'Platform admin audit logs are immutable';
END;
$$;

CREATE TRIGGER platform_admin_audit_no_update_delete
BEFORE UPDATE OR DELETE ON public.platform_admin_audit_logs
FOR EACH ROW
EXECUTE FUNCTION public.platform_admin_reject_audit_mutation();

CREATE TRIGGER platform_admin_audit_no_truncate
BEFORE TRUNCATE ON public.platform_admin_audit_logs
FOR EACH STATEMENT
EXECUTE FUNCTION public.platform_admin_reject_audit_mutation();

-- Grant/regrant a Platform Admin and add the explicitly supplied permissions.
-- This function cannot create or modify a Super Admin.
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

    -- Revoke previously active permissions omitted from this new set.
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
            user_id, permission_key, granted_by, grant_reason,
            granted_at, revoked_at
        )
        VALUES (
            p_user_id, v_permission, v_actor, btrim(p_reason), now(), NULL
        )
        ON CONFLICT (user_id, permission_key) DO UPDATE
           SET granted_by = EXCLUDED.granted_by,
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

-- Revoke a Platform Admin and all currently active permissions.
CREATE OR REPLACE FUNCTION public.platform_admin_revoke(
    p_user_id uuid,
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

    UPDATE public.platform_admins
       SET revoked_at = now()
     WHERE user_id = p_user_id
       AND role = 'platform_admin'
       AND revoked_at IS NULL;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Active Platform Admin not found';
    END IF;

    UPDATE public.platform_admin_permissions
       SET revoked_at = now()
     WHERE user_id = p_user_id
       AND revoked_at IS NULL;

    INSERT INTO public.platform_admin_audit_logs (
        actor_type, actor_user_id, target_user_id, action, details
    )
    VALUES (
        'user',
        v_actor,
        p_user_id,
        'platform_admin_revoked',
        jsonb_build_object('reason', btrim(p_reason))
    );
END;
$$;

-- Revoke one permission without revoking the entire Platform Admin role.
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

-- Functions are not directly executable by PUBLIC, anon or service_role.
REVOKE ALL ON FUNCTION public.platform_admin_lock_registry_anchor()
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.platform_admin_protect_anchor_super_admin()
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.platform_admin_guard_super_admin_anchor()
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.platform_admin_reject_registry_truncate()
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.platform_admin_reject_audit_mutation()
    FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.platform_admin_grant(uuid, text[], text)
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.platform_admin_revoke(uuid, text)
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.platform_admin_revoke_permission(uuid, text, text)
    FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION public.platform_admin_grant(uuid, text[], text)
    TO authenticated;
GRANT EXECUTE ON FUNCTION public.platform_admin_revoke(uuid, text)
    TO authenticated;
GRANT EXECUTE ON FUNCTION public.platform_admin_revoke_permission(uuid, text, text)
    TO authenticated;

COMMENT ON TABLE public.platform_admin_super_admin_anchor IS
    'Private singleton anchor protecting the active Super Admin identity. Trusted-operator managed.';

COMMENT ON TABLE public.platform_admins IS
    'Private platform administrator registry. Super Admin membership is trusted-operator managed.';
COMMENT ON TABLE public.platform_admin_permissions IS
    'Private granular permissions for Platform Admin accounts.';
COMMENT ON TABLE public.platform_admin_audit_logs IS
    'Append-only audit history for platform administrator actions.';

COMMIT;
