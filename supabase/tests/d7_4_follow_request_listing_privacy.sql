\set ON_ERROR_STOP on

CREATE FUNCTION pg_temp.assert_true(p_value boolean, p_label text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF p_value IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'FOLLOW LIST/PRIVACY TEST FAILED: %', p_label;
    END IF;
END;
$$;

SELECT pg_temp.assert_true(
    NOT has_column_privilege('authenticated', 'public."Profiles"', 'is_private', 'UPDATE')
    AND has_column_privilege('authenticated', 'public."Profiles"', 'bio', 'UPDATE')
    AND NOT has_column_privilege('anon', 'public."Profiles"', 'bio', 'UPDATE'),
    'privacy updates are denied, ordinary profile updates stay authenticated-only'
);

SELECT pg_temp.assert_true(
    has_function_privilege('authenticated',
        'public.set_account_privacy(boolean)', 'EXECUTE')
    AND has_function_privilege('authenticated',
        'public.list_follow_requests()', 'EXECUTE')
    AND NOT has_function_privilege('anon',
        'public.set_account_privacy(boolean)', 'EXECUTE')
    AND NOT has_function_privilege('anon',
        'public.list_follow_requests()', 'EXECUTE'),
    'privacy and listing RPCs are authenticated-only'
);

-- Create two pending requests for private creator 3.
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000002', false);
SELECT pg_temp.assert_true(
    public.request_follow('00000000-0000-4000-8000-000000000003') = 'requested',
    'user 2 creates pending request'
);
RESET ROLE;

SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000004', false);
SELECT pg_temp.assert_true(
    public.request_follow('00000000-0000-4000-8000-000000000003') = 'requested',
    'user 4 creates pending request'
);
RESET ROLE;

-- Requester sees only their outgoing request.
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000002', false);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
     FROM public.list_follow_requests()
     WHERE direction = 'outgoing'
       AND target_id = '00000000-0000-4000-8000-000000000003'),
    'requester sees own outgoing request'
);
SELECT pg_temp.assert_true(
    NOT EXISTS (
        SELECT 1 FROM public.list_follow_requests()
        WHERE direction = 'incoming'
    ),
    'requester cannot see unrelated incoming requests'
);
RESET ROLE;

-- Target sees both incoming requests.
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000003', false);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 2
     FROM public.list_follow_requests()
     WHERE direction = 'incoming'
       AND target_id = '00000000-0000-4000-8000-000000000003'),
    'target sees all and only own incoming requests'
);
RESET ROLE;

-- Unrelated user sees no requests.
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000001', false);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 0 FROM public.list_follow_requests()),
    'unrelated user sees no requests'
);
RESET ROLE;

-- Privacy RPC changes only the caller's own profile.
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000001', false);
SELECT pg_temp.assert_true(
    public.set_account_privacy(true),
    'user can enable own private account'
);
RESET ROLE;

SELECT pg_temp.assert_true(
    (SELECT is_private FROM public."Profiles"
     WHERE id = '00000000-0000-4000-8000-000000000001')
    AND NOT (SELECT is_private FROM public."Profiles"
     WHERE id = '00000000-0000-4000-8000-000000000002'),
    'privacy change affects only caller profile'
);

SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000001', false);
SELECT pg_temp.assert_true(
    public.set_account_privacy(false),
    'user can restore own public account'
);
RESET ROLE;

-- Direct profile UPDATE must remain denied by hardened table ACL.
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000001', false);
DO $$
BEGIN
    BEGIN
        UPDATE public."Profiles"
        SET is_private = true
        WHERE id = '00000000-0000-4000-8000-000000000001';

        RAISE EXCEPTION 'direct profile update unexpectedly succeeded';
    EXCEPTION
        WHEN insufficient_privilege THEN
            NULL;
    END;
END;
$$;
RESET ROLE;

\echo 'D7-4 FOLLOW REQUEST LISTING AND PRIVACY TESTS PASSED'
