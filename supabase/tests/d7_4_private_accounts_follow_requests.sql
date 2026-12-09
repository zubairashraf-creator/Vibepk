\set ON_ERROR_STOP on

CREATE FUNCTION pg_temp.assert_true(p_value boolean, p_label text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF p_value IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'PRIVATE FOLLOW TEST FAILED: %', p_label;
    END IF;
END;
$$;

SELECT pg_temp.assert_true(
    (SELECT is_private = false
     FROM public."Profiles"
     WHERE id = '00000000-0000-4000-8000-000000000003'),
    'existing profiles default to public'
);

SELECT pg_temp.assert_true(
    (SELECT relrowsecurity
     FROM pg_class
     WHERE oid = 'public.follow_requests'::regclass),
    'follow_requests has RLS enabled'
);

SELECT pg_temp.assert_true(
    NOT has_table_privilege('anon', 'public.follow_requests', 'SELECT')
    AND NOT has_table_privilege('authenticated', 'public.follow_requests', 'SELECT')
    AND NOT has_table_privilege('authenticated', 'public.follow_requests', 'INSERT')
    AND NOT has_table_privilege('authenticated', 'public.follow_requests', 'UPDATE')
    AND NOT has_table_privilege('authenticated', 'public.follow_requests', 'DELETE'),
    'direct follow request table access is denied'
);

SELECT pg_temp.assert_true(
    has_function_privilege('authenticated', 'public.request_follow(uuid)', 'EXECUTE')
    AND has_function_privilege('authenticated', 'public.approve_follow_request(uuid)', 'EXECUTE')
    AND has_function_privilege('authenticated', 'public.reject_follow_request(uuid)', 'EXECUTE')
    AND has_function_privilege('authenticated', 'public.cancel_follow_request(uuid)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.request_follow(uuid)', 'EXECUTE'),
    'follow lifecycle RPCs are authenticated-only'
);

-- Make creator 3 private.
UPDATE public."Profiles"
SET is_private = true
WHERE id = '00000000-0000-4000-8000-000000000003';

-- User 1 requests creator 3: pending, not a follow.
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000001', false);
SELECT pg_temp.assert_true(
    public.request_follow('00000000-0000-4000-8000-000000000003') = 'requested',
    'private profile creates a pending request'
);
RESET ROLE;

SELECT pg_temp.assert_true(
    EXISTS (
        SELECT 1 FROM public.follow_requests
        WHERE requester_id = '00000000-0000-4000-8000-000000000001'
          AND target_id = '00000000-0000-4000-8000-000000000003'
          AND status = 'pending'
    )
    AND NOT EXISTS (
        SELECT 1 FROM public.follows
        WHERE "follower-id" = '00000000-0000-4000-8000-000000000001'
          AND "following-id" = '00000000-0000-4000-8000-000000000003'
    ),
    'pending request does not create a follow row'
);

-- Only target 3 can approve.
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000003', false);
SELECT pg_temp.assert_true(
    public.approve_follow_request('00000000-0000-4000-8000-000000000001'),
    'profile owner approves request'
);
RESET ROLE;

SELECT pg_temp.assert_true(
    EXISTS (
        SELECT 1 FROM public.follows
        WHERE "follower-id" = '00000000-0000-4000-8000-000000000001'
          AND "following-id" = '00000000-0000-4000-8000-000000000003'
    )
    AND EXISTS (
        SELECT 1 FROM public.follow_requests
        WHERE requester_id = '00000000-0000-4000-8000-000000000001'
          AND target_id = '00000000-0000-4000-8000-000000000003'
          AND status = 'accepted'
    ),
    'approval creates follow and marks request accepted'
);

-- Public profile 2 remains an immediate follow.
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000001', false);
SELECT pg_temp.assert_true(
    public.request_follow('00000000-0000-4000-8000-000000000002') = 'following',
    'public profile follow remains immediate'
);
RESET ROLE;

-- User 4 requests private creator 3; owner rejects; requester can retry and cancel.
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000004', false);
SELECT pg_temp.assert_true(
    public.request_follow('00000000-0000-4000-8000-000000000003') = 'requested',
    'second user can create a separate request'
);
RESET ROLE;

SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000003', false);
SELECT pg_temp.assert_true(
    public.reject_follow_request('00000000-0000-4000-8000-000000000004'),
    'target can reject request'
);
RESET ROLE;

SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000004', false);
SELECT pg_temp.assert_true(
    public.request_follow('00000000-0000-4000-8000-000000000003') = 'requested',
    'rejected request can be submitted again'
);
SELECT pg_temp.assert_true(
    public.cancel_follow_request('00000000-0000-4000-8000-000000000003'),
    'requester can cancel pending request'
);
RESET ROLE;

SELECT pg_temp.assert_true(
    (SELECT status = 'cancelled'
     FROM public.follow_requests
     WHERE requester_id = '00000000-0000-4000-8000-000000000004'
       AND target_id = '00000000-0000-4000-8000-000000000003'),
    'cancelled request has its own status'
);

-- A requester can submit a fresh request after cancelling the previous one.
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000004', false);
SELECT pg_temp.assert_true(
    public.request_follow('00000000-0000-4000-8000-000000000003') = 'requested',
    'cancelled request can be submitted again'
);
SELECT pg_temp.assert_true(
    public.cancel_follow_request('00000000-0000-4000-8000-000000000003'),
    'resubmitted request can be cancelled again'
);
RESET ROLE;

-- Legacy direct INSERT must not bypass private-account approval.
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000004', false);
DO $$
BEGIN
    BEGIN
        INSERT INTO public.follows ("follower-id", "following-id")
        VALUES (
            '00000000-0000-4000-8000-000000000004',
            '00000000-0000-4000-8000-000000000003'
        );

        RAISE EXCEPTION USING
            ERRCODE = 'P0001',
            MESSAGE = 'direct private follow unexpectedly succeeded';
    EXCEPTION
        WHEN insufficient_privilege THEN
            NULL; -- Expected RLS denial (SQLSTATE 42501).
    END;
END;
$$;
RESET ROLE;

-- Either direction of a block prevents a new request.
INSERT INTO public.blocked_users (blocker_id, blocked_id)
VALUES (
    '00000000-0000-4000-8000-000000000004',
    '00000000-0000-4000-8000-000000000003'
);

SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000004', false);
DO $$
BEGIN
    PERFORM public.request_follow('00000000-0000-4000-8000-000000000003');
    RAISE EXCEPTION 'blocked follow unexpectedly succeeded';
EXCEPTION
    WHEN raise_exception THEN
        IF SQLERRM <> 'Follow unavailable' THEN
            RAISE;
        END IF;
END;
$$;
RESET ROLE;

\echo 'D7-4 PRIVATE ACCOUNTS FOLLOW REQUEST TESTS PASSED'
