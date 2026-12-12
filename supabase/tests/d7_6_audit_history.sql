\set ON_ERROR_STOP on

-- D7-6 restricted audit history RPC regression tests.
-- Run ONLY in the isolated synthetic PostgreSQL 17 CI database.

CREATE FUNCTION pg_temp.assert_true(p_value boolean, p_label text)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_value IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'D7-6 TEST FAILED: %', p_label;
    END IF;
END;
$$;

CREATE FUNCTION pg_temp.expect_error(
    p_sql text,
    p_label text,
    p_expected text DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    v_message text;
BEGIN
    BEGIN
        EXECUTE p_sql;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;

        IF p_expected IS NOT NULL
           AND position(p_expected IN v_message) = 0 THEN
            RAISE EXCEPTION
                'D7-6 TEST FAILED: %, unexpected error: %',
                p_label, v_message;
        END IF;

        RETURN;
    END;

    RAISE EXCEPTION 'D7-6 TEST FAILED: % (expected rejection)', p_label;
END;
$$;

-- RPC execute ACL: authenticated only.
SELECT pg_temp.assert_true(
    has_function_privilege(
        'authenticated',
        'public.get_platform_admin_audit_logs(integer,integer)',
        'EXECUTE'
    )
    AND NOT has_function_privilege(
        'anon',
        'public.get_platform_admin_audit_logs(integer,integer)',
        'EXECUTE'
    )
    AND NOT has_function_privilege(
        'service_role',
        'public.get_platform_admin_audit_logs(integer,integer)',
        'EXECUTE'
    ),
    'audit history RPC execute ACL'
);

-- Ordinary authenticated user must not read audit history.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000002","role":"authenticated"}',
    false
);

SELECT pg_temp.expect_error(
    $$SELECT * FROM public.get_platform_admin_audit_logs(10, 0)$$,
    'ordinary user audit history denied',
    'Active audit-history permission required'
);

-- Existing Platform Admin has no audit permission yet.
SELECT pg_temp.assert_true(
    NOT EXISTS (
        SELECT 1
          FROM public.platform_admin_permissions
         WHERE user_id = '00000000-0000-4000-8000-000000000004'
           AND permission_key = 'view_audit_logs'
           AND revoked_at IS NULL
    ),
    'Platform Admin starts without audit permission'
);

SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000004","role":"authenticated"}',
    false
);

SELECT pg_temp.expect_error(
    $$SELECT * FROM public.get_platform_admin_audit_logs(10, 0)$$,
    'Platform Admin without audit permission denied',
    'Active audit-history permission required'
);

-- Anchored Super Admin must have access.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000001","role":"authenticated"}',
    false
);

SELECT pg_temp.assert_true(
    (SELECT count(*) > 0
       FROM public.get_platform_admin_audit_logs(10, 0)),
    'anchored Super Admin can read audit history'
);

-- Pagination validation for an authorized actor.
SELECT pg_temp.expect_error(
    $$SELECT * FROM public.get_platform_admin_audit_logs(0, 0)$$,
    'zero page size rejected',
    'Invalid audit pagination'
);

SELECT pg_temp.expect_error(
    $$SELECT * FROM public.get_platform_admin_audit_logs(101, 0)$$,
    'page size above maximum rejected',
    'Invalid audit pagination'
);

SELECT pg_temp.expect_error(
    $$SELECT * FROM public.get_platform_admin_audit_logs(10, -1)$$,
    'negative offset rejected',
    'Invalid audit pagination'
);

SELECT pg_temp.expect_error(
    $$SELECT * FROM public.get_platform_admin_audit_logs(10, 1000001)$$,
    'offset above maximum rejected',
    'Invalid audit pagination'
);

-- Grant the dedicated permission to the synthetic Platform Admin.
SELECT public.platform_admin_grant(
    '00000000-0000-4000-8000-000000000004',
    ARRAY['view_audit_logs'],
    'D7-6 isolated CI audit history access test'
);

SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000004","role":"authenticated"}',
    false
);

SELECT pg_temp.assert_true(
    (SELECT count(*) > 0
       FROM public.get_platform_admin_audit_logs(10, 0)),
    'Platform Admin with view_audit_logs can read audit history'
);

-- Adjacent pages must return distinct records in the ordered history.
DO $$
DECLARE
    v_first uuid;
    v_second uuid;
BEGIN
    SELECT id INTO v_first
      FROM public.get_platform_admin_audit_logs(1, 0);

    SELECT id INTO v_second
      FROM public.get_platform_admin_audit_logs(1, 1);

    IF v_first IS NULL OR v_second IS NULL OR v_first = v_second THEN
        RAISE EXCEPTION
            'D7-6 TEST FAILED: pagination did not return distinct adjacent records';
    END IF;
END;
$$;

-- Super Admin revokes the dedicated permission.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000001","role":"authenticated"}',
    false
);

SELECT public.platform_admin_revoke_permission(
    '00000000-0000-4000-8000-000000000004',
    'view_audit_logs',
    'D7-6 isolated CI audit history permission revocation test'
);

SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000004","role":"authenticated"}',
    false
);

SELECT pg_temp.expect_error(
    $$SELECT * FROM public.get_platform_admin_audit_logs(10, 0)$$,
    'revoked audit permission immediately denied',
    'Active audit-history permission required'
);

-- Super Admin access remains intact after another admin is revoked.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000001","role":"authenticated"}',
    false
);

SELECT pg_temp.assert_true(
    (SELECT count(*) > 0
       FROM public.get_platform_admin_audit_logs(10, 0)),
    'Super Admin access remains after Platform Admin permission revocation'
);

SELECT 'D7-6 AUDIT HISTORY ACCESS TESTS PASSED' AS result;
