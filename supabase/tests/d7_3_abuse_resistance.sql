\set ON_ERROR_STOP on

-- D7-3.6 abuse-resistance tests.
-- Run ONLY in the isolated PostgreSQL 17 CI database.

CREATE FUNCTION pg_temp.assert_true(p_value boolean, p_label text)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_value IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'D7 TEST FAILED: %', p_label;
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
                'D7 TEST FAILED: %, unexpected error: %',
                p_label, v_message;
        END IF;

        RETURN;
    END;

    RAISE EXCEPTION 'D7 TEST FAILED: % (expected rejection)', p_label;
END;
$$;

CREATE TEMP TABLE d7_test_results (
    test_key text PRIMARY KEY,
    report_id uuid
);

-- Confirm the isolated fixture and migration bootstrap.
SELECT pg_temp.assert_true(
    (SELECT count(*) = 4 FROM auth.users),
    'four synthetic users exist'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 3 FROM public.videos),
    'three fixture videos exist'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.platform_admin_super_admin_anchor
      WHERE singleton IS TRUE
        AND user_id = '00000000-0000-4000-8000-000000000001'
    ),
    'Super Admin anchor points to fixture user'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 7
       FROM public.platform_admin_permissions
      WHERE user_id = '00000000-0000-4000-8000-000000000001'
        AND revoked_at IS NULL
        AND grant_actor_type = 'operator'
        AND granted_by IS NULL
    ),
    'seven Super Admin permissions bootstrapped with operator attribution'
);

-- Direct client table access must remain revoked.
SELECT pg_temp.assert_true(
    NOT has_table_privilege('anon', 'public.platform_admins', 'SELECT')
    AND NOT has_table_privilege('authenticated', 'public.platform_admins', 'SELECT')
    AND NOT has_table_privilege('service_role', 'public.platform_admins', 'SELECT'),
    'platform_admins direct SELECT denied'
);

SELECT pg_temp.assert_true(
    NOT has_table_privilege('anon', 'public.platform_admin_permissions', 'SELECT')
    AND NOT has_table_privilege('authenticated', 'public.platform_admin_permissions', 'SELECT')
    AND NOT has_table_privilege('service_role', 'public.platform_admin_permissions', 'SELECT'),
    'platform_admin_permissions direct SELECT denied'
);

SELECT pg_temp.assert_true(
    NOT has_table_privilege('anon', 'public.platform_admin_audit_logs', 'SELECT')
    AND NOT has_table_privilege('authenticated', 'public.platform_admin_audit_logs', 'SELECT')
    AND NOT has_table_privilege('service_role', 'public.platform_admin_audit_logs', 'SELECT'),
    'platform_admin_audit_logs direct SELECT denied'
);

SELECT pg_temp.assert_true(
    NOT has_table_privilege('anon', 'public.content_reports', 'SELECT')
    AND NOT has_table_privilege('authenticated', 'public.content_reports', 'SELECT')
    AND NOT has_table_privilege('service_role', 'public.content_reports', 'SELECT'),
    'content_reports direct SELECT denied'
);

SELECT pg_temp.assert_true(
    NOT has_table_privilege('anon', 'private.video_moderation', 'SELECT')
    AND NOT has_table_privilege('authenticated', 'private.video_moderation', 'SELECT')
    AND NOT has_table_privilege('service_role', 'private.video_moderation', 'SELECT'),
    'video_moderation direct SELECT denied'
);

-- RPC execution is restricted to authenticated for report operations.
SELECT pg_temp.assert_true(
    NOT has_function_privilege('anon',
        'public.submit_content_report(text,text,text)', 'EXECUTE')
    AND has_function_privilege('authenticated',
        'public.submit_content_report(text,text,text)', 'EXECUTE')
    AND NOT has_function_privilege('service_role',
        'public.submit_content_report(text,text,text)', 'EXECUTE'),
    'submit report execute ACL'
);

SELECT pg_temp.assert_true(
    has_function_privilege('authenticated',
        'public.can_manage_reports()', 'EXECUTE')
    AND NOT has_function_privilege('anon',
        'public.can_manage_reports()', 'EXECUTE')
    AND NOT has_function_privilege('service_role',
        'public.can_manage_reports()', 'EXECUTE'),
    'can_manage_reports execute ACL'
);


-- Remaining report and platform-admin RPC execution ACLs.

SELECT pg_temp.assert_true(
    NOT has_function_privilege(
        'anon', 'public.list_content_reports(text,integer,integer)', 'EXECUTE'
    )
    AND has_function_privilege(
        'authenticated', 'public.list_content_reports(text,integer,integer)', 'EXECUTE'
    )
    AND NOT has_function_privilege(
        'service_role', 'public.list_content_reports(text,integer,integer)', 'EXECUTE'
    ),
    'list_content_reports execute ACL'
);

SELECT pg_temp.assert_true(
    to_regprocedure('public.review_content_report(uuid,text,text)') IS NULL
    AND NOT has_function_privilege(
        'anon', 'public.review_content_report(uuid,text,text,text)', 'EXECUTE'
    )
    AND has_function_privilege(
        'authenticated', 'public.review_content_report(uuid,text,text,text)', 'EXECUTE'
    )
    AND NOT has_function_privilege(
        'service_role', 'public.review_content_report(uuid,text,text,text)', 'EXECUTE'
    ),
    'review_content_report four-argument ACL and old signature removed'
);

SELECT pg_temp.assert_true(
    NOT has_function_privilege(
        'anon', 'public.list_my_content_reports(integer,integer)', 'EXECUTE'
    )
    AND has_function_privilege(
        'authenticated', 'public.list_my_content_reports(integer,integer)', 'EXECUTE'
    )
    AND NOT has_function_privilege(
        'service_role', 'public.list_my_content_reports(integer,integer)', 'EXECUTE'
    ),
    'list_my_content_reports execute ACL'
);

SELECT pg_temp.assert_true(
    NOT has_function_privilege(
        'anon', 'public.restore_moderated_video(uuid,text)', 'EXECUTE'
    )
    AND has_function_privilege(
        'authenticated', 'public.restore_moderated_video(uuid,text)', 'EXECUTE'
    )
    AND NOT has_function_privilege(
        'service_role', 'public.restore_moderated_video(uuid,text)', 'EXECUTE'
    ),
    'restore_moderated_video execute ACL'
);

SELECT pg_temp.assert_true(
    NOT has_function_privilege(
        'anon', 'public.list_content_appeals(text,integer,integer)', 'EXECUTE'
    )
    AND has_function_privilege(
        'authenticated', 'public.list_content_appeals(text,integer,integer)', 'EXECUTE'
    )
    AND NOT has_function_privilege(
        'service_role', 'public.list_content_appeals(text,integer,integer)', 'EXECUTE'
    ),
    'list_content_appeals execute ACL'
);

SELECT pg_temp.assert_true(
    NOT has_function_privilege(
        'anon', 'public.review_content_appeal(uuid,text,text)', 'EXECUTE'
    )
    AND has_function_privilege(
        'authenticated', 'public.review_content_appeal(uuid,text,text)', 'EXECUTE'
    )
    AND NOT has_function_privilege(
        'service_role', 'public.review_content_appeal(uuid,text,text)', 'EXECUTE'
    ),
    'review_content_appeal execute ACL'
);

SELECT pg_temp.assert_true(
    NOT has_function_privilege(
        'anon', 'public.platform_admin_grant(uuid,text[],text)', 'EXECUTE'
    )
    AND has_function_privilege(
        'authenticated', 'public.platform_admin_grant(uuid,text[],text)', 'EXECUTE'
    )
    AND NOT has_function_privilege(
        'service_role', 'public.platform_admin_grant(uuid,text[],text)', 'EXECUTE'
    ),
    'platform_admin_grant execute ACL'
);

SELECT pg_temp.assert_true(
    NOT has_function_privilege(
        'anon', 'public.platform_admin_revoke(uuid,text)', 'EXECUTE'
    )
    AND has_function_privilege(
        'authenticated', 'public.platform_admin_revoke(uuid,text)', 'EXECUTE'
    )
    AND NOT has_function_privilege(
        'service_role', 'public.platform_admin_revoke(uuid,text)', 'EXECUTE'
    ),
    'platform_admin_revoke execute ACL'
);

SELECT pg_temp.assert_true(
    NOT has_function_privilege(
        'anon', 'public.platform_admin_revoke_permission(uuid,text,text)', 'EXECUTE'
    )
    AND has_function_privilege(
        'authenticated', 'public.platform_admin_revoke_permission(uuid,text,text)', 'EXECUTE'
    )
    AND NOT has_function_privilege(
        'service_role', 'public.platform_admin_revoke_permission(uuid,text,text)', 'EXECUTE'
    ),
    'platform_admin_revoke_permission execute ACL'
);

-- Reporter submits a valid report.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000002","role":"authenticated"}',
    false
);

INSERT INTO d7_test_results(test_key, report_id)
VALUES (
    'primary_report',
    public.submit_content_report(
        '10000000-0000-4000-8000-000000000001',
        'spam',
        'Synthetic CI report details'
    )
);

INSERT INTO d7_test_results(test_key, report_id)
VALUES (
    'dismissed_report',
    public.submit_content_report(
        '10000000-0000-4000-8000-000000000003',
        'other',
        'Independent dismissed-outcome fixture'
    )
);

SELECT pg_temp.expect_error(
    $$SELECT public.submit_content_report(
        'not-a-uuid', 'spam', NULL
    )$$,
    'invalid target UUID',
    'Invalid video UUID'
);

SELECT pg_temp.expect_error(
    $$SELECT public.submit_content_report(
        '10000000-0000-4000-8000-000000000003',
        'not-a-reason', NULL
    )$$,
    'invalid reason',
    'Invalid report reason'
);

SELECT pg_temp.expect_error(
    format(
        'SELECT public.submit_content_report(%L, %L, %L)',
        '10000000-0000-4000-8000-000000000001',
        'spam',
        repeat('x', 1001)
    ),
    'details over 1000 characters',
    'Report details are too long'
);

SELECT pg_temp.expect_error(
    $$SELECT public.submit_content_report(
        '10000000-0000-4000-8000-000000000001',
        'spam', NULL
    )$$,
    'duplicate active report',
    'already reported'
);

SELECT pg_temp.expect_error(
    $$SELECT public.submit_content_report(
        '10000000-0000-4000-8000-000000000002',
        'spam', NULL
    )$$,
    'private video report rejected',
    'Public video not found'
);

-- Creator cannot report their own public video.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000003","role":"authenticated"}',
    false
);

SELECT pg_temp.expect_error(
    $$SELECT public.submit_content_report(
        '10000000-0000-4000-8000-000000000001',
        'spam', NULL
    )$$,
    'self-report rejected',
    'cannot report your own video'
);

-- Unauthenticated JWT role must not submit reports.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000002","role":"anon"}',
    false
);

SELECT pg_temp.expect_error(
    $$SELECT public.submit_content_report(
        '10000000-0000-4000-8000-000000000001',
        'spam', NULL
    )$$,
    'anon report submission rejected',
    'Authenticated user required'
);

-- Create ten additional public videos for an independent rate-limit actor.
INSERT INTO public.videos (id, user_id, caption, visibility)
SELECT
    ('20000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid,
    '00000000-0000-4000-8000-000000000003',
    'D7 rate limit fixture ' || n,
    'public'
FROM generate_series(1, 10) AS n;

SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000004","role":"authenticated"}',
    false
);

DO $$
DECLARE
    n integer;
    v_target text;
BEGIN
    FOR n IN 1..10 LOOP
        v_target :=
            '20000000-0000-4000-8000-' || lpad(n::text, 12, '0');

        PERFORM public.submit_content_report(v_target, 'other', 'Rate test');
    END LOOP;
END;
$$;

SELECT pg_temp.expect_error(
    $$SELECT public.submit_content_report(
        '10000000-0000-4000-8000-000000000001',
        'other', 'Eleventh report'
    )$$,
    'hourly report limit',
    'submission limit reached'
);

-- A normal user cannot access the report queue or moderation RPCs.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000002","role":"authenticated"}',
    false
);

SELECT pg_temp.expect_error(
    $$SELECT * FROM public.list_content_reports(NULL, 50, 0)$$,
    'ordinary user cannot list global reports',
    'manage_reports permission required'
);

SELECT pg_temp.expect_error(
    format(
        'SELECT public.review_content_report(%L::uuid, %L, NULL, NULL)',
        (SELECT report_id FROM d7_test_results WHERE test_key = 'primary_report'),
        'actioned'
    ),
    'ordinary user cannot review reports',
    'manage_reports permission required'
);

SELECT pg_temp.expect_error(
    $$SELECT * FROM public.list_content_appeals(NULL, 50, 0)$$,
    'ordinary user cannot list global appeals',
    'Active manage_reports permission required'
);

SELECT pg_temp.expect_error(
    $$SELECT public.review_content_appeal(
        '00000000-0000-4000-8000-000000000099'::uuid,
        'in_review',
        NULL
    )$$,
    'ordinary user cannot review appeals',
    'Active manage_reports permission required'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.list_my_content_reports(50, 0)
      WHERE target_id = '10000000-0000-4000-8000-000000000001'),
    'reporter can list own report'
);

-- Only the anchored Super Admin can grant permissions.
SELECT pg_temp.expect_error(
    $$SELECT public.platform_admin_grant(
        '00000000-0000-4000-8000-000000000004',
        ARRAY['manage_reports'],
        'CI grant attempt'
    )$$,
    'ordinary user cannot grant platform admin',
    'anchored Super Admin authorization required'
);

-- Super Admin grants manage_reports to the fourth fixture user.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000001","role":"authenticated"}',
    false
);

SELECT public.platform_admin_grant(
    '00000000-0000-4000-8000-000000000004',
    ARRAY['manage_reports'],
    'D7 isolated CI permission grant'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.platform_admin_permissions
      WHERE user_id = '00000000-0000-4000-8000-000000000004'
        AND permission_key = 'manage_reports'
        AND revoked_at IS NULL
        AND grant_actor_type = 'user'
        AND granted_by = '00000000-0000-4000-8000-000000000001'
    ),
    'permission grant attribution recorded'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 2
       FROM public.platform_admin_audit_logs
      WHERE target_user_id = '00000000-0000-4000-8000-000000000004'
        AND action IN (
            'platform_admin_role_granted_or_reactivated',
            'platform_admin_permissions_replaced'
        )),
    'grant creates role and permission audit entries'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 2
       FROM public.platform_admin_audit_logs
      WHERE target_user_id = '00000000-0000-4000-8000-000000000004'
        AND action IN (
            'platform_admin_role_granted_or_reactivated',
            'platform_admin_permissions_replaced'
        )
        AND actor_user_id = '00000000-0000-4000-8000-000000000001'
        AND actor_role_at_action = 'super_admin'
        AND actor_permissions_at_action = ARRAY[]::text[]
    ),
    'Super Admin role and permissions snapshot captured for grant audit events'
);

-- Newly granted manager can view and action the primary report.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000004","role":"authenticated"}',
    false
);

SELECT pg_temp.assert_true(
    public.can_manage_reports(),
    'granted manager passes permission helper'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.list_content_reports('pending', 100, 0)
      WHERE report_id = (
          SELECT report_id
          FROM d7_test_results
          WHERE test_key = 'primary_report'
      )),
    'authorized manager sees pending report'
);

SELECT pg_temp.expect_error(
    format(
        'SELECT public.review_content_report(%L::uuid, %L, NULL, NULL)',
        (SELECT report_id FROM d7_test_results WHERE test_key = 'primary_report'),
        'actioned'
    ),
    'closed outcome requires public summary',
    'public resolution summary'
);

SELECT pg_temp.expect_error(
    format(
        'SELECT public.review_content_report(%L::uuid, %L, NULL, %L)',
        (SELECT report_id FROM d7_test_results WHERE test_key = 'primary_report'),
        'in_review',
        'This must not be public yet'
    ),
    'in-review outcome rejects public summary',
    'only allowed for closed reports'
);

SELECT pg_temp.expect_error(
    format(
        'SELECT public.review_content_report(%L::uuid, %L, NULL, %L)',
        (SELECT report_id FROM d7_test_results WHERE test_key = 'primary_report'),
        'actioned',
        repeat('x', 501)
    ),
    'public summary over 500 characters rejected',
    '1 to 500 characters'
);

SELECT public.review_content_report(
    (SELECT report_id FROM d7_test_results WHERE test_key = 'primary_report'),
    'actioned',
    'CI moderation action',
    'The reported video was reviewed and removed for violating our content rules.'
);

SELECT public.review_content_report(
    (SELECT report_id FROM d7_test_results WHERE test_key = 'dismissed_report'),
    'dismissed',
    'Private CI review note',
    'We reviewed this report and did not find a policy violation.'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 2
       FROM public.platform_admin_audit_logs
      WHERE actor_user_id = '00000000-0000-4000-8000-000000000004'
        AND actor_role_at_action = 'platform_admin'
        AND actor_permissions_at_action @> ARRAY['manage_reports']::text[]
    ),
    'Platform Admin role and manage_reports permission snapshot captured for report reviews'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.platform_admin_audit_logs
      WHERE actor_user_id = '00000000-0000-4000-8000-000000000004'
        AND action = 'content_report_reviewed'
        AND details ->> 'report_id' = (
            SELECT report_id::text FROM d7_test_results
             WHERE test_key = 'primary_report'
        )
        AND details ->> 'resolution_summary' =
            'The reported video was reviewed and removed for violating our content rules.'
    ),
    'actioned report public resolution summary is captured in audit details'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.platform_admin_audit_logs
      WHERE actor_user_id = '00000000-0000-4000-8000-000000000004'
        AND action = 'content_report_reviewed'
        AND details ->> 'report_id' = (
            SELECT report_id::text FROM d7_test_results
             WHERE test_key = 'dismissed_report'
        )
        AND details ->> 'resolution_summary' =
            'We reviewed this report and did not find a policy violation.'
    ),
    'dismissed report public resolution summary is captured in audit details'
);

SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000002","role":"authenticated"}',
    false
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 2
       FROM public.list_my_content_reports(50, 0)),
    'reporter sees only their two submitted reports'
);

SELECT pg_temp.assert_true(
    (SELECT resolution_summary =
        'The reported video was reviewed and removed for violating our content rules.'
       FROM public.list_my_content_reports(50, 0)
      WHERE report_id = (
          SELECT report_id FROM d7_test_results WHERE test_key = 'primary_report'
      )),
    'reporter sees actioned public resolution summary'
);

SELECT pg_temp.assert_true(
    (SELECT resolution_summary =
        'We reviewed this report and did not find a policy violation.'
       FROM public.list_my_content_reports(50, 0)
      WHERE report_id = (
          SELECT report_id FROM d7_test_results WHERE test_key = 'dismissed_report'
      )),
    'reporter sees dismissed public resolution summary'
);

SELECT pg_temp.assert_true(
    position(
        'review_note' IN pg_get_function_result(
            'public.list_my_content_reports(integer,integer)'::regprocedure
        )
    ) = 0
    AND position(
        'reviewed_by' IN pg_get_function_result(
            'public.list_my_content_reports(integer,integer)'::regprocedure
        )
    ) = 0,
    'reporter RPC does not expose private review note or reviewer identity'
);

SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000002","role":"authenticated"}',
    false
);

INSERT INTO d7_test_results(test_key, report_id)
VALUES (
    'rollback_report',
    public.submit_content_report(
        '10000000-0000-4000-8000-000000000003',
        'other',
        'Audit rollback fixture'
    )
);

SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000004","role":"authenticated"}',
    false
);

CREATE OR REPLACE FUNCTION public.d7_test_reject_report_audit_insert()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.action = 'content_report_reviewed' THEN
        RAISE EXCEPTION 'D7_TEST_FORCED_AUDIT_INSERT_FAILURE';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER d7_test_reject_report_audit_insert
BEFORE INSERT ON public.platform_admin_audit_logs
FOR EACH ROW
WHEN (NEW.action = 'content_report_reviewed')
EXECUTE FUNCTION public.d7_test_reject_report_audit_insert();

SELECT pg_temp.expect_error(
    format(
        'SELECT public.review_content_report(%L::uuid, %L, %L, %L)',
        (SELECT report_id FROM d7_test_results WHERE test_key = 'rollback_report'),
        'actioned',
        'Rollback failure test',
        'This summary must not be committed because audit insert fails.'
    ),
    'report review transaction rolls back if audit insert fails',
    'D7_TEST_FORCED_AUDIT_INSERT_FAILURE'
);

SELECT pg_temp.assert_true(
    (
        SELECT status = 'pending'
           AND reviewed_at IS NULL
           AND resolution_summary IS NULL
        FROM public.content_reports
        WHERE id = (
            SELECT report_id FROM d7_test_results
            WHERE test_key = 'rollback_report'
        )
    ),
    'report update and public summary roll back when audit insert fails'
);

SELECT pg_temp.assert_true(
    NOT EXISTS (
        SELECT 1
        FROM public.platform_admin_audit_logs
        WHERE action = 'content_report_reviewed'
          AND details ->> 'report_id' = (
              SELECT report_id::text FROM d7_test_results
              WHERE test_key = 'rollback_report'
          )
    ),
    'failed report review leaves no audit record'
);

DROP TRIGGER d7_test_reject_report_audit_insert
ON public.platform_admin_audit_logs;

DROP FUNCTION public.d7_test_reject_report_audit_insert();

SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000004","role":"authenticated"}',
    false
);

SELECT pg_temp.assert_true(
    (SELECT visibility = 'moderation_hidden'
       FROM public.videos
      WHERE id = '10000000-0000-4000-8000-000000000001'),
    'actioned report hides target video'
);

UPDATE public.videos
   SET visibility = 'public'
 WHERE id = '10000000-0000-4000-8000-000000000001';

SELECT pg_temp.assert_true(
    (SELECT visibility = 'moderation_hidden'
       FROM public.videos
      WHERE id = '10000000-0000-4000-8000-000000000001'),
    'normal update cannot unhide actively moderated video'
);

SELECT pg_temp.expect_error(
    format(
        'SELECT public.review_content_report(%L::uuid, %L, NULL, %L)',
        (SELECT report_id FROM d7_test_results WHERE test_key = 'primary_report'),
        'dismissed',
        'A second closure must be rejected.'
    ),
    'closed report cannot be reviewed again',
    'already been closed'
);

SELECT pg_temp.expect_error(
    $$SELECT public.restore_moderated_video(
        '10000000-0000-4000-8000-000000000001',
        'short'
    )$$,
    'restore requires meaningful reason',
    'Valid restoration reason required'
);

SELECT public.restore_moderated_video(
    '10000000-0000-4000-8000-000000000001',
    'D7 CI verified restoration'
);

SELECT pg_temp.assert_true(
    (SELECT visibility = 'public'
       FROM public.videos
      WHERE id = '10000000-0000-4000-8000-000000000001'),
    'restoration returns original visibility'
);

SELECT pg_temp.assert_true(
    (SELECT status = 'restored'
       FROM private.video_moderation
      WHERE video_id = '10000000-0000-4000-8000-000000000001'),
    'moderation record marked restored'
);

-- The anchored Super Admin cannot revoke their own permissions.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000001","role":"authenticated"}',
    false
);

SELECT pg_temp.expect_error(
    $$SELECT public.platform_admin_revoke_permission(
        '00000000-0000-4000-8000-000000000001',
        'manage_reports',
        'D7 CI self-lockout prevention'
    )$$,
    'anchored Super Admin cannot revoke own permission',
    'Anchored Super Admin permissions cannot be revoked'
);

SELECT pg_temp.assert_true(
    (
        SELECT count(*) = 1
          FROM public.platform_admin_permissions
         WHERE user_id = '00000000-0000-4000-8000-000000000001'
           AND permission_key = 'manage_reports'
           AND revoked_at IS NULL
    ),
    'Super Admin manage_reports remains active after rejected self-revocation'
);

-- Revoke permission and verify helper fails closed.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000001","role":"authenticated"}',
    false
);

SELECT public.platform_admin_revoke_permission(
    '00000000-0000-4000-8000-000000000004',
    'manage_reports',
    'D7 CI permission revoke'
);

SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000004","role":"authenticated"}',
    false
);

SELECT pg_temp.assert_true(
    NOT public.can_manage_reports(),
    'revoked permission immediately fails helper'
);

SELECT pg_temp.expect_error(
    $$SELECT * FROM public.list_content_reports(NULL, 50, 0)$$,
    'revoked manager cannot list reports',
    'manage_reports permission required'
);

-- An active platform_admin with moderate_content must not access Appeals.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000001","role":"authenticated"}',
    false
);

SELECT public.platform_admin_grant(
    '00000000-0000-4000-8000-000000000004',
    ARRAY['moderate_content'],
    'D7 CI Appeals permission boundary'
);

SELECT pg_temp.assert_true(
    (
        SELECT count(*) = 1
          FROM public.platform_admins
         WHERE user_id = '00000000-0000-4000-8000-000000000004'
           AND role = 'platform_admin'
           AND revoked_at IS NULL
    ),
    'moderate_content actor remains an active platform_admin'
);

SELECT pg_temp.assert_true(
    (
        SELECT count(*) = 1
          FROM public.platform_admin_permissions
         WHERE user_id = '00000000-0000-4000-8000-000000000004'
           AND permission_key = 'moderate_content'
           AND revoked_at IS NULL
    ),
    'moderate_content permission is active'
);

SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000004","role":"authenticated"}',
    false
);

SELECT pg_temp.assert_true(
    NOT public.can_manage_reports(),
    'moderate_content does not imply manage_reports'
);

SELECT pg_temp.expect_error(
    $$SELECT * FROM public.list_content_appeals(NULL, 50, 0)$$,
    'moderate-only admin cannot list appeals',
    'Active manage_reports permission required'
);

SELECT pg_temp.expect_error(
    $$SELECT public.review_content_appeal(
        '00000000-0000-4000-8000-000000000099'::uuid,
        'in_review',
        NULL
    )$$,
    'moderate-only admin cannot review appeals',
    'Active manage_reports permission required'
);

-- A normal admin cannot revoke the protected Super Admin.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000004","role":"authenticated"}',
    false
);

SELECT pg_temp.expect_error(
    $$SELECT public.platform_admin_revoke(
        '00000000-0000-4000-8000-000000000001',
        'Attempt protected revoke'
    )$$,
    'non-super-admin cannot revoke Super Admin',
    'anchored Super Admin authorization required'
);

-- Anchor and audit mutation protections.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000001","role":"authenticated"}',
    false
);

SELECT pg_temp.expect_error(
    $$UPDATE public.platform_admins
         SET role = 'platform_admin'
       WHERE user_id = '00000000-0000-4000-8000-000000000001'$$,
    'anchor Super Admin cannot be downgraded',
    'cannot be downgraded'
);

SELECT pg_temp.expect_error(
    $$UPDATE public.platform_admins
         SET revoked_at = now()
       WHERE user_id = '00000000-0000-4000-8000-000000000001'$$,
    'anchor Super Admin cannot be revoked',
    'cannot be downgraded'
);

SELECT pg_temp.expect_error(
    $$DELETE FROM public.platform_admins
       WHERE user_id = '00000000-0000-4000-8000-000000000001'$$,
    'anchor Super Admin cannot be deleted',
    'cannot be deleted'
);

SELECT pg_temp.expect_error(
    $$DELETE FROM public.platform_admin_super_admin_anchor
       WHERE singleton IS TRUE$$,
    'Super Admin anchor cannot be deleted',
    'cannot be deleted'
);

SELECT pg_temp.assert_true(
    NOT has_table_privilege('anon', 'public.platform_admins', 'TRUNCATE')
    AND NOT has_table_privilege('authenticated', 'public.platform_admins', 'TRUNCATE')
    AND NOT has_table_privilege('service_role', 'public.platform_admins', 'TRUNCATE'),
    'platform_admins direct TRUNCATE denied'
);

SELECT pg_temp.assert_true(
    NOT has_table_privilege('anon', 'public.platform_admin_super_admin_anchor', 'TRUNCATE')
    AND NOT has_table_privilege('authenticated', 'public.platform_admin_super_admin_anchor', 'TRUNCATE')
    AND NOT has_table_privilege('service_role', 'public.platform_admin_super_admin_anchor', 'TRUNCATE'),
    'platform_admin_super_admin_anchor direct TRUNCATE denied'
);

SELECT pg_temp.expect_error(
    $$UPDATE public.platform_admin_audit_logs
         SET action = 'tampered'
       WHERE id = (
           SELECT id
             FROM public.platform_admin_audit_logs
            LIMIT 1
       )$$,
    'audit update blocked',
    'immutable'
);

SELECT pg_temp.expect_error(
    $$DELETE FROM public.platform_admin_audit_logs
       WHERE id = (
           SELECT id
             FROM public.platform_admin_audit_logs
            LIMIT 1
       )$$,
    'audit delete blocked',
    'immutable'
);

SELECT pg_temp.expect_error(
    $$TRUNCATE public.platform_admin_audit_logs$$,
    'audit truncate blocked',
    'immutable'
);



-- D7-6 audit-history RPC: real authenticated database-role enforcement.

SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000001","role":"authenticated"}',
    false
);

SET ROLE authenticated;

DO $$
DECLARE
    v_count integer;
BEGIN
    SELECT count(*) INTO v_count
      FROM public.get_platform_admin_audit_logs(50, 0);

    IF v_count < 1 THEN
        RAISE EXCEPTION 'D7 TEST FAILED: anchored Super Admin audit read';
    END IF;

    SELECT count(*) INTO v_count
      FROM public.get_platform_admin_audit_logs(1, 0);

    IF v_count <> 1 THEN
        RAISE EXCEPTION 'D7 TEST FAILED: audit pagination limit';
    END IF;

    SELECT count(*) INTO v_count
      FROM public.get_platform_admin_audit_logs(1, 1);

    IF v_count <> 1 THEN
        RAISE EXCEPTION 'D7 TEST FAILED: audit pagination offset';
    END IF;
END;
$$;

RESET ROLE;

-- Super Admin grants the dedicated audit permission to fixture Platform Admin.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000001","role":"authenticated"}',
    false
);

SELECT public.platform_admin_grant(
    '00000000-0000-4000-8000-000000000004',
    ARRAY['view_audit_logs'],
    'D7-6 isolated CI audit access'
);

SET ROLE authenticated;

SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000004","role":"authenticated"}',
    false
);

DO $$
DECLARE
    v_count integer;
BEGIN
    SELECT count(*) INTO v_count
      FROM public.get_platform_admin_audit_logs(50, 0);

    IF v_count < 1 THEN
        RAISE EXCEPTION 'D7 TEST FAILED: permitted Platform Admin audit read';
    END IF;
END;
$$;

RESET ROLE;

-- Ordinary authenticated user must not read audit history.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000002","role":"authenticated"}',
    false
);

SET ROLE authenticated;

DO $$
BEGIN
    PERFORM *
      FROM public.get_platform_admin_audit_logs(50, 0);

    RAISE EXCEPTION 'D7 TEST FAILED: ordinary user audit read was allowed';
EXCEPTION
    WHEN SQLSTATE '42501' THEN
        NULL;
END;
$$;

RESET ROLE;

-- Revoke the dedicated permission and verify access is immediately denied.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000001","role":"authenticated"}',
    false
);

SELECT public.platform_admin_revoke_permission(
    '00000000-0000-4000-8000-000000000004',
    'view_audit_logs',
    'D7-6 CI audit access revocation'
);

SET ROLE authenticated;

SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000004","role":"authenticated"}',
    false
);

DO $$
BEGIN
    PERFORM *
      FROM public.get_platform_admin_audit_logs(50, 0);

    RAISE EXCEPTION 'D7 TEST FAILED: revoked audit permission still allowed access';
EXCEPTION
    WHEN SQLSTATE '42501' THEN
        NULL;
END;
$$;

RESET ROLE;

-- Invalid pagination must be rejected.
SELECT set_config(
    'request.jwt.claims',
    '{"sub":"00000000-0000-4000-8000-000000000001","role":"authenticated"}',
    false
);

SET ROLE authenticated;

DO $$
BEGIN
    PERFORM *
      FROM public.get_platform_admin_audit_logs(101, 0);

    RAISE EXCEPTION 'D7 TEST FAILED: invalid audit pagination was accepted';
EXCEPTION
    WHEN SQLSTATE '22023' THEN
        NULL;
END;
$$;

RESET ROLE;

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
    'audit RPC execute ACL restricted to authenticated'
);


SELECT 'D7-3.6 ABUSE-RESISTANCE TESTS PASSED' AS result;
