BEGIN;

-- Remove both table-level and legacy column-level UPDATE grants.
-- Only authenticated users retain ordinary profile-field updates.
REVOKE UPDATE ON TABLE public."Profiles"
FROM PUBLIC, anon, authenticated;

REVOKE UPDATE (
    id, username, display_name, avatar_url, bio, created_at, updated_at,
    is_private
)
ON TABLE public."Profiles"
FROM PUBLIC, anon, authenticated;

GRANT UPDATE (
    id, username, display_name, avatar_url, bio, created_at, updated_at
)
ON TABLE public."Profiles" TO authenticated;

CREATE OR REPLACE FUNCTION public.set_account_privacy(p_is_private boolean)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_user_id uuid := auth.uid();
BEGIN
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    IF p_is_private IS NULL THEN
        RAISE EXCEPTION 'Privacy value is required';
    END IF;

    UPDATE public."Profiles"
    SET is_private = p_is_private,
        updated_at = now()
    WHERE id = v_user_id;

    RETURN FOUND;
END;
$$;

CREATE OR REPLACE FUNCTION public.list_follow_requests()
RETURNS TABLE (
    requester_id uuid,
    target_id uuid,
    created_at timestamptz,
    direction text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_user_id uuid := auth.uid();
BEGIN
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    RETURN QUERY
    SELECT
        fr.requester_id,
        fr.target_id,
        fr.created_at,
        CASE
            WHEN fr.requester_id = v_user_id THEN 'outgoing'
            ELSE 'incoming'
        END::text
    FROM public.follow_requests fr
    WHERE fr.status = 'pending'
      AND (
          fr.requester_id = v_user_id
          OR fr.target_id = v_user_id
      )
    ORDER BY fr.created_at DESC;
END;
$$;

REVOKE ALL ON FUNCTION public.set_account_privacy(boolean)
FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.list_follow_requests()
FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.set_account_privacy(boolean)
TO authenticated;

GRANT EXECUTE ON FUNCTION public.list_follow_requests()
TO authenticated;

COMMIT;
