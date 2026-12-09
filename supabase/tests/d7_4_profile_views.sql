\set ON_ERROR_STOP on

CREATE FUNCTION pg_temp.assert_true(p_value boolean, p_label text)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_value IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'PROFILE VIEWS TEST FAILED: %', p_label;
    END IF;
END;
$$;

SELECT pg_temp.assert_true(
    (SELECT relrowsecurity
     FROM pg_class
     WHERE oid = 'public.profile_views'::regclass),
    'profile_views has RLS enabled'
);

SELECT pg_temp.assert_true(
    NOT has_table_privilege('anon', 'public.profile_views', 'SELECT')
    AND NOT has_table_privilege('authenticated', 'public.profile_views', 'SELECT')
    AND NOT has_table_privilege('authenticated', 'public.profile_views', 'INSERT')
    AND NOT has_table_privilege('authenticated', 'public.profile_views', 'UPDATE')
    AND NOT has_table_privilege('authenticated', 'public.profile_views', 'DELETE'),
    'direct table access denied'
);

SELECT pg_temp.assert_true(
    NOT has_function_privilege('anon', 'public.record_profile_view(uuid)', 'EXECUTE')
    AND has_function_privilege('authenticated', 'public.record_profile_view(uuid)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.get_profile_view_count()', 'EXECUTE')
    AND has_function_privilege('authenticated', 'public.get_profile_view_count()', 'EXECUTE'),
    'RPC execution restricted to authenticated users'
);

-- User 1 visits creator 3.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000001', false
);
SELECT public.record_profile_view('00000000-0000-4000-8000-000000000003');
RESET ROLE;

-- Same viewer visits again: must remain one unique view.
SET ROLE authenticated;
SELECT public.record_profile_view('00000000-0000-4000-8000-000000000003');
RESET ROLE;

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
     FROM public.profile_views
     WHERE profile_id = '00000000-0000-4000-8000-000000000003'),
    'repeat visits do not inflate unique views'
);

-- Self-view must not be recorded.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000003', false
);
SELECT public.record_profile_view('00000000-0000-4000-8000-000000000003');
RESET ROLE;

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
     FROM public.profile_views
     WHERE profile_id = '00000000-0000-4000-8000-000000000003'),
    'self views excluded'
);

-- Test both block directions.
INSERT INTO public.blocked_users (blocker_id, blocked_id) VALUES
    ('00000000-0000-4000-8000-000000000004',
     '00000000-0000-4000-8000-000000000003'),
    ('00000000-0000-4000-8000-000000000003',
     '00000000-0000-4000-8000-000000000002'),
    ('00000000-0000-4000-8000-000000000003',
     '00000000-0000-4000-8000-000000000001');

-- User 4 blocked creator 3.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000004', false
);
SELECT public.record_profile_view('00000000-0000-4000-8000-000000000003');
RESET ROLE;

-- Creator 3 blocked user 2.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000002', false
);
SELECT public.record_profile_view('00000000-0000-4000-8000-000000000003');
RESET ROLE;

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
     FROM public.profile_views
     WHERE profile_id = '00000000-0000-4000-8000-000000000003'),
    'blocked relationships excluded in both directions'
);

-- Only the authenticated profile owner receives their aggregate.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000003', false
);

SELECT pg_temp.assert_true(
    public.get_profile_view_count() = 0,
    'owner aggregate excludes a previously recorded viewer after blocking'
);
RESET ROLE;

-- Unblock the original viewer before testing the 30-day refresh.
DELETE FROM public.blocked_users
WHERE blocker_id = '00000000-0000-4000-8000-000000000003'
  AND blocked_id = '00000000-0000-4000-8000-000000000001';

-- Expired unique view is refreshed on a later visit.
UPDATE public.profile_views
SET viewed_at = now() - interval '31 days'
WHERE profile_id = '00000000-0000-4000-8000-000000000003'
  AND viewer_id = '00000000-0000-4000-8000-000000000001';

SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000001', false
);
SELECT public.record_profile_view('00000000-0000-4000-8000-000000000003');
RESET ROLE;

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
     FROM public.profile_views
     WHERE profile_id = '00000000-0000-4000-8000-000000000003'
       AND viewed_at >= now() - interval '30 days'),
    'expired view refreshes after 30 days'
);

-- Keep this isolated test's synthetic block relationships from leaking
-- into later security suites that reuse the same fixture identities.
DELETE FROM public.blocked_users
WHERE (blocker_id = '00000000-0000-4000-8000-000000000004'
       AND blocked_id = '00000000-0000-4000-8000-000000000003')
   OR (blocker_id = '00000000-0000-4000-8000-000000000003'
       AND blocked_id = '00000000-0000-4000-8000-000000000002');

\echo 'D7-4 PROFILE VIEWS SECURITY TESTS PASSED'
