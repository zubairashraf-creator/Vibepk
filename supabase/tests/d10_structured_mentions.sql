\set ON_ERROR_STOP on

-- D10 structured mentions regression suite.
-- Run ONLY in the isolated PostgreSQL 17 CI database.

CREATE FUNCTION pg_temp.assert_true(p_value boolean, p_label text)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_value IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'D10 TEST FAILED: %', p_label;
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
                'D10 TEST FAILED: %, unexpected error: %',
                p_label, v_message;
        END IF;

        RETURN;
    END;

    RAISE EXCEPTION 'D10 TEST FAILED: % (expected rejection)', p_label;
END;
$$;

-- Verify the isolated fixture.
SELECT pg_temp.assert_true(
    (SELECT count(*) = 4 FROM auth.users),
    'four original synthetic users exist'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 3 FROM public.videos),
    'three original fixture videos exist'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1 FROM public.follows
      WHERE "follower-id" = '00000000-0000-4000-8000-000000000002'
        AND "following-id" = '00000000-0000-4000-8000-000000000003'),
    'reporter follows creator for visibility tests'
);

-- Private storage tables must never be directly accessible.
SELECT pg_temp.assert_true(
    NOT has_table_privilege('anon', 'private.user_mention_preferences', 'SELECT')
    AND NOT has_table_privilege('authenticated', 'private.user_mention_preferences', 'SELECT')
    AND NOT has_table_privilege('service_role', 'private.user_mention_preferences', 'SELECT'),
    'mention preferences direct SELECT denied'
);

SELECT pg_temp.assert_true(
    NOT has_table_privilege('anon', 'private.video_mentions', 'SELECT')
    AND NOT has_table_privilege('authenticated', 'private.video_mentions', 'SELECT')
    AND NOT has_table_privilege('service_role', 'private.video_mentions', 'SELECT'),
    'structured mentions direct SELECT denied'
);

SELECT pg_temp.assert_true(
    has_function_privilege(
        'authenticated',
        'public.set_video_mentions(uuid,uuid[])',
        'EXECUTE'
    )
    AND NOT has_function_privilege(
        'anon',
        'public.set_video_mentions(uuid,uuid[])',
        'EXECUTE'
    ),
    'only authenticated users can execute mention write RPC'
);

SELECT pg_temp.assert_true(
    has_function_privilege(
        'authenticated',
        'public.set_my_mention_preferences(boolean,boolean)',
        'EXECUTE'
    )
    AND NOT has_function_privilege(
        'anon',
        'public.set_my_mention_preferences(boolean,boolean)',
        'EXECUTE'
    ),
    'only authenticated users can execute preference write RPC'
);

-- Authenticated user 3 owns public video 1.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000003',
    false
);

DO $$
DECLARE
    v_preferences record;
BEGIN
    SELECT * INTO v_preferences
    FROM public.get_my_mention_preferences();

    IF v_preferences.allow_mentions IS DISTINCT FROM true
       OR v_preferences.allow_tag_notifications IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'D10 TEST FAILED: default preferences must both be true';
    END IF;

    PERFORM public.set_video_mentions(
        '10000000-0000-4000-8000-000000000001',
        ARRAY['00000000-0000-4000-8000-000000000002'::uuid]
    );
END
$$;

RESET ROLE;

-- The mention row and its notification must be created exactly once.
SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM private.video_mentions
      WHERE video_id = '10000000-0000-4000-8000-000000000001'
        AND mentioned_user_id = '00000000-0000-4000-8000-000000000002'
        AND mentioned_by_user_id = '00000000-0000-4000-8000-000000000003'),
    'owned public video stores the structured mention'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.vibe_notifications
      WHERE recipient_user_id = '00000000-0000-4000-8000-000000000002'
        AND event_type = 'mention'
        AND event_id LIKE 'social:mention:%'),
    'new mention creates one recipient notification'
);

SELECT pg_temp.assert_true(
    (SELECT message = '@d7_creator mentioned you in a video.'
       FROM public.vibe_notifications
      WHERE recipient_user_id = '00000000-0000-4000-8000-000000000002'
        AND event_type = 'mention'),
    'notification uses actor username'
);

-- Repeating the same mention set must not create another notification.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000003',
    false
);

SELECT public.set_video_mentions(
    '10000000-0000-4000-8000-000000000001',
    ARRAY['00000000-0000-4000-8000-000000000002'::uuid]
);

RESET ROLE;

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.vibe_notifications
      WHERE recipient_user_id = '00000000-0000-4000-8000-000000000002'
        AND event_type = 'mention'),
    're-saving unchanged mentions does not duplicate notification'
);

SELECT 'D10 structured mentions initial tests passed' AS result;

-- Negative validation: all calls execute as authenticated users.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000003',
    false
);

SELECT pg_temp.expect_error(
    $$SELECT public.set_video_mentions(NULL, ARRAY[]::uuid[])$$,
    'null video ID rejected',
    'Video ID is required'
);

SELECT pg_temp.expect_error(
    $$SELECT public.set_video_mentions(
        '10000000-0000-4000-8000-000000000002',
        ARRAY[]::uuid[]
    )$$,
    'private video rejected',
    'Only public videos can contain mentions'
);

SELECT pg_temp.expect_error(
    $$SELECT public.set_video_mentions(
        '10000000-0000-4000-8000-000000000001',
        NULL::uuid[]
    )$$,
    'null mention list rejected',
    'Mention user list is required'
);

SELECT pg_temp.expect_error(
    $$SELECT public.set_video_mentions(
        '10000000-0000-4000-8000-000000000001',
        ARRAY[
            '00000000-0000-4000-8000-000000000002'::uuid,
            '00000000-0000-4000-8000-000000000002'::uuid
        ]
    )$$,
    'duplicate target rejected',
    'Duplicate mention user IDs are not allowed'
);

SELECT pg_temp.expect_error(
    $$SELECT public.set_video_mentions(
        '10000000-0000-4000-8000-000000000001',
        ARRAY[NULL::uuid]
    )$$,
    'null target rejected',
    'Mention user IDs cannot be null'
);

SELECT pg_temp.expect_error(
    $$SELECT public.set_video_mentions(
        '10000000-0000-4000-8000-000000000001',
        ARRAY['00000000-0000-4000-8000-000000000003'::uuid]
    )$$,
    'self mention rejected',
    'You cannot mention your own account'
);

SELECT pg_temp.expect_error(
    $$SELECT public.set_video_mentions(
        '10000000-0000-4000-8000-000000000001',
        ARRAY['99999999-0000-4000-8000-000000000099'::uuid]
    )$$,
    'unknown profile rejected',
    'A selected account does not exist'
);

SELECT pg_temp.expect_error(
    $$SELECT public.set_video_mentions(
        '10000000-0000-4000-8000-000000000001',
        array_fill(
            '00000000-0000-4000-8000-000000000002'::uuid,
            ARRAY[21]
        )
    )$$,
    'more than twenty targets rejected',
    'at most 20 accounts'
);

RESET ROLE;

-- A different authenticated user cannot modify another creator's video.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000004',
    false
);

SELECT pg_temp.expect_error(
    $$SELECT public.set_video_mentions(
        '10000000-0000-4000-8000-000000000001',
        ARRAY['00000000-0000-4000-8000-000000000002'::uuid]
    )$$,
    'non-owner cannot set mentions',
    'Video not found or not owned by current user'
);

RESET ROLE;

-- A recipient can independently disable mentions.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000002',
    false
);
SELECT public.set_my_mention_preferences(false, true);
RESET ROLE;

SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000003',
    false
);

SELECT pg_temp.expect_error(
    $$SELECT public.set_video_mentions(
        '10000000-0000-4000-8000-000000000001',
        ARRAY['00000000-0000-4000-8000-000000000002'::uuid]
    )$$,
    'recipient mention opt-out enforced',
    'does not allow mentions'
);

RESET ROLE;

-- Restore recipient preference for subsequent notification tests.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000002',
    false
);
SELECT public.set_my_mention_preferences(true, true);
RESET ROLE;

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM private.video_mentions
      WHERE video_id = '10000000-0000-4000-8000-000000000001'
        AND mentioned_user_id = '00000000-0000-4000-8000-000000000002'),
    'rejected updates preserve the previously saved mention'
);

SELECT 'D10 negative validation tests passed' AS result;

-- Disabling tag notifications must preserve the mention but suppress its notification.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000004',
    false
);
SELECT public.set_my_mention_preferences(true, false);
RESET ROLE;

SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000003',
    false
);
SELECT public.set_video_mentions(
    '10000000-0000-4000-8000-000000000001',
    ARRAY[
        '00000000-0000-4000-8000-000000000002'::uuid,
        '00000000-0000-4000-8000-000000000004'::uuid
    ]
);
RESET ROLE;

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM private.video_mentions
      WHERE video_id = '10000000-0000-4000-8000-000000000001'
        AND mentioned_user_id = '00000000-0000-4000-8000-000000000004'),
    'mention is saved when recipient disables tag notifications'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 0
       FROM public.vibe_notifications
      WHERE recipient_user_id = '00000000-0000-4000-8000-000000000004'
        AND event_type = 'mention'),
    'disabled tag notifications suppress recipient notification'
);

SELECT 'D10 tag notification preference tests passed' AS result;

-- Only the intended recipient can resolve a structured mention.
SELECT id AS d10_mention_id
FROM private.video_mentions
WHERE video_id = '10000000-0000-4000-8000-000000000001'
  AND mentioned_user_id = '00000000-0000-4000-8000-000000000004'
\gset

SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000004',
    false
);

SELECT count(*) AS d10_recipient_count
FROM public.get_video_mention_notification(:'d10_mention_id'::uuid)
\gset

RESET ROLE;

SELECT pg_temp.assert_true(
    :'d10_recipient_count'::integer = 1,
    'intended recipient can resolve mention notification'
);

SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000002',
    false
);

SELECT count(*) AS d10_wrong_recipient_count
FROM public.get_video_mention_notification(:'d10_mention_id'::uuid)
\gset

RESET ROLE;

SELECT pg_temp.assert_true(
    :'d10_wrong_recipient_count'::integer = 0,
    'another authenticated user cannot resolve recipient mention'
);

SELECT 'D10 recipient-only access tests passed' AS result;

-- Notification resolution must stop when the video becomes private.
UPDATE public.videos
SET visibility = 'private'
WHERE id = '10000000-0000-4000-8000-000000000001';

SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000004',
    false
);

SELECT count(*) AS d10_private_video_count
FROM public.get_video_mention_notification(:'d10_mention_id'::uuid)
\gset

RESET ROLE;

SELECT pg_temp.assert_true(
    :'d10_private_video_count'::integer = 0,
    'private video mention cannot be resolved'
);

-- Restore public visibility, then verify a later block revokes resolution.
UPDATE public.videos
SET visibility = 'public'
WHERE id = '10000000-0000-4000-8000-000000000001';

INSERT INTO public.blocked_users (blocker_id, blocked_id)
VALUES (
    '00000000-0000-4000-8000-000000000004',
    '00000000-0000-4000-8000-000000000003'
);

SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000004',
    false
);

SELECT count(*) AS d10_blocked_lookup_count
FROM public.get_video_mention_notification(:'d10_mention_id'::uuid)
\gset

RESET ROLE;

SELECT pg_temp.assert_true(
    :'d10_blocked_lookup_count'::integer = 0,
    'blocking the mention actor revokes notification resolution'
);

DELETE FROM public.blocked_users
WHERE blocker_id = '00000000-0000-4000-8000-000000000004'
  AND blocked_id = '00000000-0000-4000-8000-000000000003';

SELECT 'D10 privacy revocation tests passed' AS result;
