\set ON_ERROR_STOP on

-- D7-2 Block/Unblock regression tests.
-- Run ONLY against the isolated PostgreSQL 17 fixture.

DO $$
BEGIN
  IF has_function_privilege('anon', 'public.block_user(uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.unblock_user(uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.list_blocked_accounts()', 'EXECUTE')
  THEN
    RAISE EXCEPTION 'D7-2 FAIL: anon has Block/Unblock RPC access';
  END IF;

  IF NOT has_function_privilege('authenticated', 'public.block_user(uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.unblock_user(uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.list_blocked_accounts()', 'EXECUTE')
  THEN
    RAISE EXCEPTION 'D7-2 FAIL: authenticated RPC grant missing';
  END IF;
END
$$;


-- Verify the UPDATE policy independently in PostgreSQL's policy catalog.
DO $$
DECLARE
  update_using text;
  update_check text;
BEGIN
  SELECT
    pg_get_expr(pol.polqual, pol.polrelid),
    pg_get_expr(pol.polwithcheck, pol.polrelid)
  INTO update_using, update_check
  FROM pg_policy AS pol
  WHERE pol.polrelid = 'public.comment_reactions'::regclass
    AND pol.polname = 'Blocked accounts restrict comment reaction updates'
    AND pol.polcmd = 'w';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'D7-2 FAIL: comment reaction UPDATE policy missing';
  END IF;

  IF position('can_view_comment_reaction' IN coalesce(update_using, '')) = 0
     OR position('can_view_comment_reaction' IN coalesce(update_check, '')) = 0
  THEN
    RAISE EXCEPTION 'D7-2 FAIL: UPDATE policy USING/WITH CHECK helper mismatch';
  END IF;
END
$$;

-- Reporter blocks creator.
SET ROLE authenticated;
SELECT set_config(
  'request.jwt.claim.sub',
  '00000000-0000-4000-8000-000000000002',
  false
);

DO $$
BEGIN
  PERFORM public.block_user('00000000-0000-4000-8000-000000000003');

  IF NOT private.current_user_has_block_relationship(
    '00000000-0000-4000-8000-000000000003'
  ) THEN
    RAISE EXCEPTION 'D7-2 FAIL: block relationship not detected';
  END IF;

  IF (SELECT count(*) FROM public.list_blocked_accounts()) <> 1 THEN
    RAISE EXCEPTION 'D7-2 FAIL: blocked account missing from caller list';
  END IF;

  -- Duplicate block must remain idempotent.
  PERFORM public.block_user('00000000-0000-4000-8000-000000000003');

  IF (SELECT count(*) FROM public.blocked_users
      WHERE blocker_id = auth.uid()
        AND blocked_id = '00000000-0000-4000-8000-000000000003') <> 1
  THEN
    RAISE EXCEPTION 'D7-2 FAIL: duplicate block created duplicate row';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.follows
    WHERE ("follower-id" = auth.uid()
       AND "following-id" = '00000000-0000-4000-8000-000000000003')
       OR
       ("follower-id" = '00000000-0000-4000-8000-000000000003'
       AND "following-id" = auth.uid())
  ) THEN
    RAISE EXCEPTION 'D7-2 FAIL: mutual follow records were not removed';
  END IF;

  -- Caller must not be able to block itself.
  BEGIN
    PERFORM public.block_user(auth.uid());
    RAISE EXCEPTION 'D7-2 FAIL: self-block unexpectedly succeeded';
  EXCEPTION
    WHEN OTHERS THEN
      IF SQLERRM LIKE 'D7-2 FAIL:%' THEN
        RAISE;
      END IF;
  END;
END
$$;

RESET ROLE;

-- Insert a follow row as fixture owner after block.
-- This lets the SELECT restrictive policy be tested independently
-- from block_user's mutual-follow cleanup.
INSERT INTO public.follows ("follower-id", "following-id")
VALUES (
  '00000000-0000-4000-8000-000000000002',
  '00000000-0000-4000-8000-000000000003'
);

-- Verify blocked creator's content/activity is hidden from reporter.
SET ROLE authenticated;
SELECT set_config(
  'request.jwt.claim.sub',
  '00000000-0000-4000-8000-000000000002',
  false
);

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public."Profiles"
             WHERE id = '00000000-0000-4000-8000-000000000003') THEN
    RAISE EXCEPTION 'D7-2 FAIL: blocked profile is visible';
  END IF;

  IF EXISTS (SELECT 1 FROM public.videos
             WHERE id = '10000000-0000-4000-8000-000000000001') THEN
    RAISE EXCEPTION 'D7-2 FAIL: blocked creator video is visible';
  END IF;

  IF EXISTS (SELECT 1 FROM public.comments
             WHERE id = '20000000-0000-4000-8000-000000000001') THEN
    RAISE EXCEPTION 'D7-2 FAIL: blocked creator comment is visible';
  END IF;

  IF EXISTS (SELECT 1 FROM public.follows
             WHERE "following-id" = '00000000-0000-4000-8000-000000000003') THEN
    RAISE EXCEPTION 'D7-2 FAIL: blocked follow activity is visible';
  END IF;

  IF EXISTS (SELECT 1 FROM public.likes
             WHERE "user-id" = '00000000-0000-4000-8000-000000000003') THEN
    RAISE EXCEPTION 'D7-2 FAIL: blocked like activity is visible';
  END IF;

  IF EXISTS (SELECT 1 FROM public.comment_reactions
             WHERE user_id = '00000000-0000-4000-8000-000000000003') THEN
    RAISE EXCEPTION 'D7-2 FAIL: blocked comment reaction is visible';
  END IF;

  IF EXISTS (SELECT 1 FROM public.photo_posts
             WHERE user_id = '00000000-0000-4000-8000-000000000003') THEN
    RAISE EXCEPTION 'D7-2 FAIL: blocked photo post is visible';
  END IF;

  IF EXISTS (SELECT 1 FROM public."Notification"
             WHERE "actor-id" = '00000000-0000-4000-8000-000000000003') THEN
    RAISE EXCEPTION 'D7-2 FAIL: blocked actor notification is visible';
  END IF;

  -- Saves remain private to their owner.
  IF (SELECT count(*) FROM public.saves) <> 1 THEN
    RAISE EXCEPTION 'D7-2 FAIL: own save should remain visible';
  END IF;
END
$$;

-- Blocked creator interactions must be rejected by restrictive INSERT policies.
DO $$
DECLARE
  affected_rows integer;
BEGIN
  BEGIN
    INSERT INTO public.follows ("follower-id", "following-id")
    VALUES (
      auth.uid(),
      '00000000-0000-4000-8000-000000000003'
    );
    RAISE EXCEPTION 'D7-2 FAIL: follow to blocked user unexpectedly succeeded';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;

  BEGIN
    INSERT INTO public.comments ("user-id", "video-id", content)
    VALUES (
      auth.uid(),
      '10000000-0000-4000-8000-000000000001',
      'Blocked creator comment attempt'
    );
    RAISE EXCEPTION 'D7-2 FAIL: comment on blocked video unexpectedly succeeded';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;

  BEGIN
    INSERT INTO public.likes ("user-id", "video-id")
    VALUES (
      auth.uid(),
      '10000000-0000-4000-8000-000000000001'
    );
    RAISE EXCEPTION 'D7-2 FAIL: like on blocked video unexpectedly succeeded';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;

  BEGIN
    INSERT INTO public.comment_reactions (comment_id, user_id, reaction)
    VALUES (
      '20000000-0000-4000-8000-000000000001',
      auth.uid(),
      'like'
    );
    RAISE EXCEPTION 'D7-2 FAIL: reaction on blocked comment unexpectedly succeeded';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
  -- Reporter must not update a blocked creator's reaction.
  UPDATE public.comment_reactions
  SET reaction = 'heart'
  WHERE comment_id = '20000000-0000-4000-8000-000000000001'
    AND user_id = '00000000-0000-4000-8000-000000000003';

  GET DIAGNOSTICS affected_rows = ROW_COUNT;

  IF affected_rows <> 0 THEN
    RAISE EXCEPTION 'D7-2 FAIL: blocked creator reaction was updated';
  END IF;
END
$$;

-- Unblock must remove only the caller's own block relationship.
SELECT public.unblock_user('00000000-0000-4000-8000-000000000003');

DO $$
BEGIN
  IF private.current_user_has_block_relationship(
    '00000000-0000-4000-8000-000000000003'
  ) THEN
    RAISE EXCEPTION 'D7-2 FAIL: unblock did not remove relationship';
  END IF;

  IF (SELECT count(*) FROM public.list_blocked_accounts()) <> 0 THEN
    RAISE EXCEPTION 'D7-2 FAIL: unblocked account remains in caller list';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public."Profiles"
                 WHERE id = '00000000-0000-4000-8000-000000000003') THEN
    RAISE EXCEPTION 'D7-2 FAIL: profile visibility not restored after unblock';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.videos
                 WHERE id = '10000000-0000-4000-8000-000000000001') THEN
    RAISE EXCEPTION 'D7-2 FAIL: video visibility not restored after unblock';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.comments
                 WHERE id = '20000000-0000-4000-8000-000000000001') THEN
    RAISE EXCEPTION 'D7-2 FAIL: comment visibility not restored after unblock';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.photo_posts
                 WHERE user_id = '00000000-0000-4000-8000-000000000003') THEN
    RAISE EXCEPTION 'D7-2 FAIL: photo visibility not restored after unblock';
  END IF;
END
$$;

RESET ROLE;

-- Opposite-direction block must not be removable by reporter.
SET ROLE authenticated;
SELECT set_config(
  'request.jwt.claim.sub',
  '00000000-0000-4000-8000-000000000003',
  false
);
SELECT public.block_user('00000000-0000-4000-8000-000000000002');
RESET ROLE;

SET ROLE authenticated;
SELECT set_config(
  'request.jwt.claim.sub',
  '00000000-0000-4000-8000-000000000002',
  false
);
SELECT public.unblock_user('00000000-0000-4000-8000-000000000003');
RESET ROLE;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.blocked_users
    WHERE blocker_id = '00000000-0000-4000-8000-000000000003'
      AND blocked_id = '00000000-0000-4000-8000-000000000002'
  ) THEN
    RAISE EXCEPTION 'D7-2 FAIL: caller removed another user block';
  END IF;
END
$$;

\echo 'D7-2 BLOCKED-ACCOUNTS REGRESSION TESTS PASSED'
