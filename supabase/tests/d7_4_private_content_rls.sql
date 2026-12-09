\set ON_ERROR_STOP on

CREATE FUNCTION pg_temp.assert_true(p_value boolean, p_label text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF p_value IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'PRIVATE CONTENT RLS TEST FAILED: %', p_label;
    END IF;
END;
$$;

-- Reset synthetic block state left by earlier suites.
DELETE FROM public.blocked_users
WHERE blocker_id IN (
    '00000000-0000-4000-8000-000000000001',
    '00000000-0000-4000-8000-000000000002',
    '00000000-0000-4000-8000-000000000003',
    '00000000-0000-4000-8000-000000000004'
)
OR blocked_id IN (
    '00000000-0000-4000-8000-000000000001',
    '00000000-0000-4000-8000-000000000002',
    '00000000-0000-4000-8000-000000000003',
    '00000000-0000-4000-8000-000000000004'
);

UPDATE public."Profiles"
SET is_private = true
WHERE id = '00000000-0000-4000-8000-000000000003';

-- User 1 is approved; user 4 has no follow relationship (pending
-- requests are deliberately not represented in follows).
INSERT INTO public.follows ("follower-id", "following-id")
VALUES (
    '00000000-0000-4000-8000-000000000001',
    '00000000-0000-4000-8000-000000000003'
)
ON CONFLICT ("follower-id", "following-id") DO NOTHING;

-- Seed a trusted moderation decision. Normal inserts cannot assign the
-- reserved moderation_hidden visibility; the moderation trigger enforces it.
INSERT INTO public.videos (id, user_id, caption, visibility)
VALUES (
    '10000000-0000-4000-8000-000000000004',
    '00000000-0000-4000-8000-000000000003',
    'D7 moderation-hidden video',
    'public'
)
ON CONFLICT (id) DO NOTHING;

WITH report AS (
    INSERT INTO public.content_reports (
        reporter_user_id, target_type, target_id, target_owner_user_id,
        reason, status, reviewed_by, reviewed_at
    )
    VALUES (
        '00000000-0000-4000-8000-000000000002',
        'video',
        '10000000-0000-4000-8000-000000000004',
        '00000000-0000-4000-8000-000000000003',
        'other',
        'actioned',
        '00000000-0000-4000-8000-000000000001',
        now()
    )
    RETURNING id
)
INSERT INTO private.video_moderation (
    video_id, report_id, previous_visibility, status, moderated_by
)
SELECT
    '10000000-0000-4000-8000-000000000004',
    id,
    'public',
    'removed',
    '00000000-0000-4000-8000-000000000001'
FROM report;

-- The moderation trigger must enforce the reserved hidden state.
UPDATE public.videos
SET visibility = 'public'
WHERE id = '10000000-0000-4000-8000-000000000004';

SELECT pg_temp.assert_true(
    (SELECT visibility = 'moderation_hidden'
     FROM public.videos
     WHERE id = '10000000-0000-4000-8000-000000000004'),
    'trusted moderation state enforces hidden visibility'
);

SELECT pg_temp.assert_true(
    has_function_privilege(
        'authenticated',
        'private.can_view_creator_content(uuid)',
        'EXECUTE'
    )
    AND has_function_privilege(
        'anon',
        'private.can_view_creator_content(uuid)',
        'EXECUTE'
    ),
    'creator authorization helper is callable by content readers'
);

-- Anonymous users cannot see private creator content but retain public feed.
SET ROLE anon;
SELECT pg_temp.assert_true(
    (SELECT count(*) = 1 FROM public.videos
     WHERE user_id = '00000000-0000-4000-8000-000000000004'),
    'anonymous users retain public video access'
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 0 FROM public.videos
     WHERE user_id = '00000000-0000-4000-8000-000000000003'),
    'anonymous users cannot see private creator videos'
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 0 FROM public.photo_posts),
    'anonymous users cannot see private creator photos'
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 0 FROM public.comments),
    'anonymous users cannot see private creator comments'
);
RESET ROLE;

-- Approved follower sees public-visibility content, not owner-only video.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000001', false
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 1 FROM public.videos
     WHERE id = '10000000-0000-4000-8000-000000000001'),
    'approved follower can see private creator public video'
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 0 FROM public.videos
     WHERE id = '10000000-0000-4000-8000-000000000002'),
    'approved follower cannot see owner-only private video'
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 1 FROM public.photo_posts),
    'approved follower can see private creator photo'
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 1 FROM public.comments),
    'approved follower can see private creator comment'
);

-- Approved follower may comment on the creator's public video.
INSERT INTO public.comments ("user-id", "video-id", content)
VALUES (
    '00000000-0000-4000-8000-000000000001',
    '10000000-0000-4000-8000-000000000001',
    'Approved follower comment'
);
RESET ROLE;

-- Pending/unrelated requester cannot see the private creator content.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000004', false
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 0 FROM public.videos
     WHERE user_id = '00000000-0000-4000-8000-000000000003'),
    'pending requester cannot see private creator videos'
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 0 FROM public.photo_posts),
    'pending requester cannot see private creator photos'
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 0 FROM public.comments),
    'pending requester cannot see private creator comments'
);

DO $$
BEGIN
    BEGIN
        INSERT INTO public.comments ("user-id", "video-id", content)
        VALUES (
            auth.uid(),
            '10000000-0000-4000-8000-000000000001',
            'Unauthorized pending comment'
        );
        RAISE EXCEPTION 'pending requester comment unexpectedly succeeded';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
    END;
END;
$$;
RESET ROLE;

-- Owner sees own normal content, but moderation-hidden remains hidden.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000003', false
);
-- Temporary CI diagnostic: inspect owner authorization before assertion.
SELECT
    current_setting('request.jwt.claim.sub', true)::uuid
        AS current_auth_uid,
    current_setting('request.jwt.claim.sub', true) AS jwt_subject,
    (SELECT p.is_private FROM public."Profiles" p
     WHERE p.id = '00000000-0000-4000-8000-000000000003') AS creator_is_private,
    private.current_user_has_block_relationship(
        '00000000-0000-4000-8000-000000000003'
    ) AS owner_has_block_relationship,
    private.can_view_creator_content(
        '00000000-0000-4000-8000-000000000003'
    ) AS helper_allows_owner,
    (SELECT count(*) FROM public.videos
     WHERE user_id = '00000000-0000-4000-8000-000000000003') AS visible_video_count,
    (SELECT count(*) FROM public.videos
     WHERE user_id = '00000000-0000-4000-8000-000000000003'
       AND visibility = 'public') AS visible_public_count,
    (SELECT count(*) FROM public.videos
     WHERE user_id = '00000000-0000-4000-8000-000000000003'
       AND visibility = 'private') AS visible_private_count,
    (SELECT count(*) FROM public.videos
     WHERE user_id = '00000000-0000-4000-8000-000000000003'
       AND visibility = 'moderation_hidden') AS visible_moderation_hidden_count,
    (SELECT count(*) FROM public.videos
     WHERE user_id = '00000000-0000-4000-8000-000000000003'
       AND visibility IN ('public', 'private')) AS visible_normal_count;

SELECT pg_temp.assert_true(
    (SELECT count(*) = 2 FROM public.videos
     WHERE user_id = '00000000-0000-4000-8000-000000000003'
       AND visibility IN ('public', 'private')),
    'owner sees own public and private videos'
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 0 FROM public.videos
     WHERE visibility = 'moderation_hidden'),
    'moderation-hidden videos remain hidden from owner'
);
RESET ROLE;

-- Block in either direction removes content access for the approved follower.
INSERT INTO public.blocked_users (blocker_id, blocked_id)
VALUES (
    '00000000-0000-4000-8000-000000000003',
    '00000000-0000-4000-8000-000000000001'
);

SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000001', false
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 0 FROM public.videos
     WHERE user_id = '00000000-0000-4000-8000-000000000003'),
    'creator blocking follower prevents video access'
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 0 FROM public.photo_posts),
    'creator blocking follower prevents photo access'
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 0 FROM public.comments),
    'creator blocking follower prevents comment access'
);
RESET ROLE;

DELETE FROM public.blocked_users
WHERE blocker_id = '00000000-0000-4000-8000-000000000003'
  AND blocked_id = '00000000-0000-4000-8000-000000000001';

INSERT INTO public.blocked_users (blocker_id, blocked_id)
VALUES (
    '00000000-0000-4000-8000-000000000001',
    '00000000-0000-4000-8000-000000000003'
);

SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000001', false
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 0 FROM public.videos
     WHERE user_id = '00000000-0000-4000-8000-000000000003'),
    'follower blocking creator prevents video access'
);
RESET ROLE;

DELETE FROM public.blocked_users
WHERE blocker_id = '00000000-0000-4000-8000-000000000001'
  AND blocked_id = '00000000-0000-4000-8000-000000000003';

-- A private-profile user may comment on a public creator's video.
INSERT INTO public.photo_posts (id, user_id, photo_url, caption)
VALUES (
    '20000000-0000-4000-8000-000000000002',
    '00000000-0000-4000-8000-000000000004',
    'fixture/photo-public-creator-4.jpg',
    'D7 public creator photo'
);

INSERT INTO public.comments (id, "user-id", "video-id", content)
VALUES (
    '30000000-0000-4000-8000-000000000002',
    '00000000-0000-4000-8000-000000000003',
    '10000000-0000-4000-8000-000000000003',
    'Private-profile user comments on public video'
);

-- Public creator behavior remains unchanged.
SET ROLE authenticated;
SELECT set_config(
    'request.jwt.claim.sub',
    '00000000-0000-4000-8000-000000000002', false
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 1 FROM public.videos
     WHERE user_id = '00000000-0000-4000-8000-000000000004'),
    'unrelated user still sees public creator video'
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 1 FROM public.photo_posts
     WHERE id = '20000000-0000-4000-8000-000000000002'),
    'unrelated user still sees public creator photo'
);
SELECT pg_temp.assert_true(
    (SELECT count(*) = 1 FROM public.comments
     WHERE id = '30000000-0000-4000-8000-000000000002'),
    'unrelated user sees private-profile comment on public video'
);
RESET ROLE;

\echo 'D7-4 PRIVATE CONTENT RLS TESTS PASSED'
