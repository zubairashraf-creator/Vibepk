\set ON_ERROR_STOP on

-- D09 social notification regression suite.
-- Run ONLY in the isolated PostgreSQL CI database.

CREATE FUNCTION pg_temp.assert_true(p_value boolean, p_label text)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_value IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'D09 TEST FAILED: %', p_label;
    END IF;
END;
$$;

-- Verify all three AFTER INSERT triggers are attached.
SELECT pg_temp.assert_true(
    EXISTS (
        SELECT 1 FROM pg_trigger
        WHERE tgrelid = 'public.likes'::regclass
          AND tgname = 'trg_notify_social_like'
          AND NOT tgisinternal
    )
    AND EXISTS (
        SELECT 1 FROM pg_trigger
        WHERE tgrelid = 'public.follows'::regclass
          AND tgname = 'trg_notify_social_follow'
          AND NOT tgisinternal
    )
    AND EXISTS (
        SELECT 1 FROM pg_trigger
        WHERE tgrelid = 'public.comments'::regclass
          AND tgname = 'trg_notify_social_comment'
          AND NOT tgisinternal
    ),
    'like, follow and comment triggers are attached'
);

-- Legacy trigger names must be gone; exactly one canonical D09
-- notification trigger must remain on each source table.
SELECT pg_temp.assert_true(
    NOT EXISTS (
        SELECT 1 FROM pg_trigger
        WHERE tgrelid = 'public.likes'::regclass
          AND tgname = 'notify_social_like_after_insert'
          AND NOT tgisinternal
    )
    AND NOT EXISTS (
        SELECT 1 FROM pg_trigger
        WHERE tgrelid = 'public.follows'::regclass
          AND tgname = 'notify_social_follow_after_insert'
          AND NOT tgisinternal
    )
    AND NOT EXISTS (
        SELECT 1 FROM pg_trigger
        WHERE tgrelid = 'public.comments'::regclass
          AND tgname = 'notify_social_comment_after_insert'
          AND NOT tgisinternal
    )
    AND (
        SELECT count(*) = 1 FROM pg_trigger
        WHERE tgrelid = 'public.likes'::regclass
          AND tgname = 'trg_notify_social_like'
          AND NOT tgisinternal
    )
    AND (
        SELECT count(*) = 1 FROM pg_trigger
        WHERE tgrelid = 'public.follows'::regclass
          AND tgname = 'trg_notify_social_follow'
          AND NOT tgisinternal
    )
    AND (
        SELECT count(*) = 1 FROM pg_trigger
        WHERE tgrelid = 'public.comments'::regclass
          AND tgname = 'trg_notify_social_comment'
          AND NOT tgisinternal
    ),
    'legacy triggers removed and exactly one canonical trigger remains per table'
);

-- Like: user 2 likes creator 3's public video.
INSERT INTO public.likes ("user-id", "video-id")
VALUES (
    '00000000-0000-4000-8000-000000000002',
    '10000000-0000-4000-8000-000000000001'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.vibe_notifications
      WHERE recipient_user_id = '00000000-0000-4000-8000-000000000003'
        AND event_id = 'social:like:00000000-0000-4000-8000-000000000002:10000000-0000-4000-8000-000000000001'
        AND event_type = 'like'),
    'like creates one notification with composite event ID'
);

-- Replaying the same logical like must not duplicate its event.
DELETE FROM public.likes
WHERE "user-id" = '00000000-0000-4000-8000-000000000002'
  AND "video-id" = '10000000-0000-4000-8000-000000000001';

INSERT INTO public.likes ("user-id", "video-id")
VALUES (
    '00000000-0000-4000-8000-000000000002',
    '10000000-0000-4000-8000-000000000001'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.vibe_notifications
      WHERE event_id = 'social:like:00000000-0000-4000-8000-000000000002:10000000-0000-4000-8000-000000000001'),
    'replayed like does not duplicate notification'
);

-- Follow: user 4 follows creator 3.
INSERT INTO public.follows ("follower-id", "following-id")
VALUES (
    '00000000-0000-4000-8000-000000000004',
    '00000000-0000-4000-8000-000000000003'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.vibe_notifications
      WHERE recipient_user_id = '00000000-0000-4000-8000-000000000003'
        AND event_id = 'social:follow:00000000-0000-4000-8000-000000000004:00000000-0000-4000-8000-000000000003'
        AND event_type = 'follow'),
    'follow creates one notification with composite event ID'
);

DELETE FROM public.follows
WHERE "follower-id" = '00000000-0000-4000-8000-000000000004'
  AND "following-id" = '00000000-0000-4000-8000-000000000003';

INSERT INTO public.follows ("follower-id", "following-id")
VALUES (
    '00000000-0000-4000-8000-000000000004',
    '00000000-0000-4000-8000-000000000003'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.vibe_notifications
      WHERE event_id = 'social:follow:00000000-0000-4000-8000-000000000004:00000000-0000-4000-8000-000000000003'),
    'replayed follow does not duplicate notification'
);

-- Top-level comment: notify video owner.
INSERT INTO public.comments (
    id, "user-id", "video-id", content
)
VALUES (
    '21000000-0000-4000-8000-000000000001',
    '00000000-0000-4000-8000-000000000002',
    '10000000-0000-4000-8000-000000000001',
    'D09 top-level comment'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.vibe_notifications
      WHERE recipient_user_id = '00000000-0000-4000-8000-000000000003'
        AND event_id = 'social:comment:21000000-0000-4000-8000-000000000001'
        AND event_type = 'comment'),
    'top-level comment notifies video owner'
);

-- Replay the same top-level comment ID: notification must remain unique.
DELETE FROM public.comments
WHERE id = '21000000-0000-4000-8000-000000000001';

INSERT INTO public.comments (
    id, "user-id", "video-id", content
)
VALUES (
    '21000000-0000-4000-8000-000000000001',
    '00000000-0000-4000-8000-000000000002',
    '10000000-0000-4000-8000-000000000001',
    'D09 top-level comment replay'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.vibe_notifications
      WHERE event_id = 'social:comment:21000000-0000-4000-8000-000000000001'),
    'replayed top-level comment does not duplicate notification'
);

-- Reply: notify the parent comment author.
INSERT INTO public.comments (
    id, "user-id", "video-id", content, "parent-comment-id"
)
VALUES (
    '21000000-0000-4000-8000-000000000002',
    '00000000-0000-4000-8000-000000000004',
    '10000000-0000-4000-8000-000000000001',
    'D09 reply',
    '21000000-0000-4000-8000-000000000001'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.vibe_notifications
      WHERE recipient_user_id = '00000000-0000-4000-8000-000000000002'
        AND event_id = 'social:comment_reply:21000000-0000-4000-8000-000000000002'
        AND event_type = 'comment_reply'),
    'comment reply notifies parent author'
);

-- Replay the same reply ID: notification must remain unique.
DELETE FROM public.comments
WHERE id = '21000000-0000-4000-8000-000000000002';

INSERT INTO public.comments (
    id, "user-id", "video-id", content, "parent-comment-id"
)
VALUES (
    '21000000-0000-4000-8000-000000000002',
    '00000000-0000-4000-8000-000000000004',
    '10000000-0000-4000-8000-000000000001',
    'D09 reply replay',
    '21000000-0000-4000-8000-000000000001'
);

SELECT pg_temp.assert_true(
    (SELECT count(*) = 1
       FROM public.vibe_notifications
      WHERE event_id = 'social:comment_reply:21000000-0000-4000-8000-000000000002'),
    'replayed comment reply does not duplicate notification'
);

-- The fixture already seeds this creator self-like before triggers
-- are installed; verify it did not generate a notification.
-- Self-comment must also not notify the actor.
INSERT INTO public.comments (
    id, "user-id", "video-id", content
)
VALUES (
    '21000000-0000-4000-8000-000000000003',
    '00000000-0000-4000-8000-000000000003',
    '10000000-0000-4000-8000-000000000001',
    'D09 self comment'
);

SELECT pg_temp.assert_true(
    NOT EXISTS (
        SELECT 1 FROM public.vibe_notifications
        WHERE event_id = 'social:like:00000000-0000-4000-8000-000000000003:10000000-0000-4000-8000-000000000001'
    )
    AND NOT EXISTS (
        SELECT 1 FROM public.vibe_notifications
        WHERE event_id = 'social:comment:21000000-0000-4000-8000-000000000003'
    ),
    'self-like and self-comment do not create notifications'
);

-- A block in either direction suppresses social notifications.
INSERT INTO public.blocked_users (blocker_id, blocked_id)
VALUES (
    '00000000-0000-4000-8000-000000000004',
    '00000000-0000-4000-8000-000000000003'
);

INSERT INTO public.likes ("user-id", "video-id")
VALUES (
    '00000000-0000-4000-8000-000000000004',
    '10000000-0000-4000-8000-000000000001'
);

SELECT pg_temp.assert_true(
    NOT EXISTS (
        SELECT 1 FROM public.vibe_notifications
        WHERE event_id = 'social:like:00000000-0000-4000-8000-000000000004:10000000-0000-4000-8000-000000000001'
    ),
    'blocked actor does not create like notification'
);

-- A non-follower cannot generate activity notification for a private creator.
UPDATE public."Profiles"
SET is_private = true
WHERE id = '00000000-0000-4000-8000-000000000003';

INSERT INTO public.likes ("user-id", "video-id")
VALUES (
    '00000000-0000-4000-8000-000000000001',
    '10000000-0000-4000-8000-000000000001'
);

SELECT pg_temp.assert_true(
    NOT EXISTS (
        SELECT 1 FROM public.vibe_notifications
        WHERE event_id = 'social:like:00000000-0000-4000-8000-000000000001:10000000-0000-4000-8000-000000000001'
    ),
    'non-follower activity on private creator does not notify'
);

-- Remove the synthetic block created by this test so later suites
-- using the same isolated database start without leaked block state.
DELETE FROM public.blocked_users
WHERE blocker_id = '00000000-0000-4000-8000-000000000004'
  AND blocked_id = '00000000-0000-4000-8000-000000000003';

SELECT 'D09 social notification regression tests passed' AS result;
