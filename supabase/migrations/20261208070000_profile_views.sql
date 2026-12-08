BEGIN;

CREATE TABLE public.profile_views (
    profile_id uuid NOT NULL
        REFERENCES public."Profiles"(id) ON DELETE CASCADE,
    viewer_id uuid NOT NULL
        REFERENCES auth.users(id) ON DELETE CASCADE,
    viewed_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT profile_views_pkey PRIMARY KEY (profile_id, viewer_id),
    CONSTRAINT profile_views_no_self_view CHECK (profile_id <> viewer_id)
);

CREATE INDEX profile_views_profile_viewed_at_idx
ON public.profile_views (profile_id, viewed_at DESC);

ALTER TABLE public.profile_views ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.profile_views
FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.record_profile_view(p_profile_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_viewer_id uuid := auth.uid();
BEGIN
    IF v_viewer_id IS NULL OR p_profile_id IS NULL THEN
        RETURN;
    END IF;

    IF v_viewer_id = p_profile_id THEN
        RETURN;
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public."Profiles" p
        WHERE p.id = p_profile_id
    ) THEN
        RETURN;
    END IF;

    -- A block in either direction prevents tracking.
    IF EXISTS (
        SELECT 1
        FROM public.blocked_users b
        WHERE (b.blocker_id = v_viewer_id AND b.blocked_id = p_profile_id)
           OR (b.blocker_id = p_profile_id AND b.blocked_id = v_viewer_id)
    ) THEN
        RETURN;
    END IF;

    -- One unique viewer per profile in each rolling 30-day window.
    INSERT INTO public.profile_views (profile_id, viewer_id, viewed_at)
    VALUES (p_profile_id, v_viewer_id, now())
    ON CONFLICT (profile_id, viewer_id)
    DO UPDATE SET viewed_at = EXCLUDED.viewed_at
    WHERE public.profile_views.viewed_at
          <= now() - interval '30 days';
END;
$$;

CREATE OR REPLACE FUNCTION public.get_profile_view_count()
RETURNS bigint
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
    SELECT count(*)::bigint
    FROM public.profile_views pv
    WHERE pv.profile_id = auth.uid()
      AND pv.viewed_at >= now() - interval '30 days'
      AND NOT EXISTS (
          SELECT 1
          FROM public.blocked_users b
          WHERE (b.blocker_id = pv.profile_id AND b.blocked_id = pv.viewer_id)
             OR (b.blocker_id = pv.viewer_id AND b.blocked_id = pv.profile_id)
      );
$$;

REVOKE ALL ON FUNCTION public.record_profile_view(uuid)
FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.get_profile_view_count()
FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.record_profile_view(uuid)
TO authenticated;

GRANT EXECUTE ON FUNCTION public.get_profile_view_count()
TO authenticated;

COMMIT;
