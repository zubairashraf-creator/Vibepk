BEGIN;

ALTER TABLE public."Profiles"
ADD COLUMN IF NOT EXISTS is_private boolean NOT NULL DEFAULT false;

CREATE TABLE public.follow_requests (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    requester_id uuid NOT NULL
        REFERENCES public."Profiles"(id) ON DELETE CASCADE,
    target_id uuid NOT NULL
        REFERENCES public."Profiles"(id) ON DELETE CASCADE,
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'accepted', 'rejected', 'cancelled')),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT follow_requests_no_self CHECK (requester_id <> target_id),
    CONSTRAINT follow_requests_pair_unique UNIQUE (requester_id, target_id)
);

CREATE INDEX follow_requests_target_pending_idx
ON public.follow_requests (target_id, created_at DESC)
WHERE status = 'pending';

-- Existing clients may still have direct INSERT permission on follows.
-- This restrictive policy prevents them from bypassing private-account approval.
DROP POLICY IF EXISTS "D7-4 private profiles require follow approval"
ON public.follows;

CREATE POLICY "D7-4 private profiles require follow approval"
ON public.follows
AS RESTRICTIVE
FOR INSERT
TO authenticated
WITH CHECK (
    NOT EXISTS (
        SELECT 1
        FROM public."Profiles" p
        WHERE p.id = "following-id"
          AND p.is_private = true
    )
);

ALTER TABLE public.follow_requests ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.follow_requests
FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.request_follow(p_target_id uuid)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_requester_id uuid := auth.uid();
    v_is_private boolean;
BEGIN
    IF v_requester_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    IF p_target_id IS NULL OR p_target_id = v_requester_id THEN
        RAISE EXCEPTION 'Invalid follow target';
    END IF;

    SELECT p.is_private
    INTO v_is_private
    FROM public."Profiles" p
    WHERE p.id = p_target_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Target profile not found';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.blocked_users b
        WHERE (b.blocker_id = v_requester_id AND b.blocked_id = p_target_id)
           OR (b.blocker_id = p_target_id AND b.blocked_id = v_requester_id)
    ) THEN
        RAISE EXCEPTION 'Follow unavailable';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.follows f
        WHERE f."follower-id" = v_requester_id
          AND f."following-id" = p_target_id
    ) THEN
        RETURN 'following';
    END IF;

    IF NOT v_is_private THEN
        INSERT INTO public.follows ("follower-id", "following-id")
        VALUES (v_requester_id, p_target_id)
        ON CONFLICT ("follower-id", "following-id") DO NOTHING;

        RETURN 'following';
    END IF;

    INSERT INTO public.follow_requests (requester_id, target_id, status)
    VALUES (v_requester_id, p_target_id, 'pending')
    ON CONFLICT (requester_id, target_id)
    DO UPDATE SET
        status = 'pending',
        created_at = now(),
        updated_at = now()
    WHERE public.follow_requests.status IN ('rejected', 'accepted', 'cancelled');

    RETURN 'requested';
END;
$$;

CREATE OR REPLACE FUNCTION public.approve_follow_request(p_requester_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_target_id uuid := auth.uid();
    v_request public.follow_requests%ROWTYPE;
BEGIN
    IF v_target_id IS NULL OR p_requester_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    SELECT *
    INTO v_request
    FROM public.follow_requests fr
    WHERE fr.requester_id = p_requester_id
      AND fr.target_id = v_target_id
      AND fr.status = 'pending'
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN false;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.blocked_users b
        WHERE (b.blocker_id = v_target_id AND b.blocked_id = p_requester_id)
           OR (b.blocker_id = p_requester_id AND b.blocked_id = v_target_id)
    ) THEN
        RAISE EXCEPTION 'Follow request unavailable';
    END IF;

    INSERT INTO public.follows ("follower-id", "following-id")
    VALUES (p_requester_id, v_target_id)
    ON CONFLICT ("follower-id", "following-id") DO NOTHING;

    UPDATE public.follow_requests
    SET status = 'accepted', updated_at = now()
    WHERE id = v_request.id;

    RETURN true;
END;
$$;

CREATE OR REPLACE FUNCTION public.reject_follow_request(p_requester_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_target_id uuid := auth.uid();
BEGIN
    IF v_target_id IS NULL OR p_requester_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    UPDATE public.follow_requests
    SET status = 'rejected', updated_at = now()
    WHERE requester_id = p_requester_id
      AND target_id = v_target_id
      AND status = 'pending';

    RETURN FOUND;
END;
$$;

CREATE OR REPLACE FUNCTION public.cancel_follow_request(p_target_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_requester_id uuid := auth.uid();
BEGIN
    IF v_requester_id IS NULL OR p_target_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    UPDATE public.follow_requests
    SET status = 'cancelled', updated_at = now()
    WHERE requester_id = v_requester_id
      AND target_id = p_target_id
      AND status = 'pending';

    RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.request_follow(uuid)
FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.approve_follow_request(uuid)
FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.reject_follow_request(uuid)
FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cancel_follow_request(uuid)
FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.request_follow(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.approve_follow_request(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.reject_follow_request(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_follow_request(uuid) TO authenticated;

COMMIT;
