\set ON_ERROR_STOP on

-- D10 isolated PostgreSQL 17 fixture.
-- Synthetic identities only. NEVER run against Production.

\ir d7_2_blocked_accounts_fixture.sql

-- Simulate legacy trigger names from the original social notification migration.
-- D09 must remove these before installing its canonical handlers.
CREATE SCHEMA d09_legacy_test;

CREATE FUNCTION d09_legacy_test.noop_trigger()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    RETURN NEW;
END;
$$;

CREATE TRIGGER notify_social_like_after_insert
AFTER INSERT ON public.likes
FOR EACH ROW
EXECUTE FUNCTION d09_legacy_test.noop_trigger();

CREATE TRIGGER notify_social_follow_after_insert
AFTER INSERT ON public.follows
FOR EACH ROW
EXECUTE FUNCTION d09_legacy_test.noop_trigger();

CREATE TRIGGER notify_social_comment_after_insert
AFTER INSERT ON public.comments
FOR EACH ROW
EXECUTE FUNCTION d09_legacy_test.noop_trigger();

-- Reproduce the D7-4 private-profile column required by D09.
ALTER TABLE public."Profiles"
ADD COLUMN is_private boolean NOT NULL DEFAULT false;

-- Minimal production-compatible notification table for D09 and D10.
CREATE TABLE public.vibe_notifications (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    recipient_user_id uuid NOT NULL
        REFERENCES auth.users(id) ON DELETE CASCADE,
    event_id text NOT NULL UNIQUE,
    event_type text NOT NULL,
    title text NOT NULL,
    message text NOT NULL,
    is_read boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX vibe_notifications_recipient_history
ON public.vibe_notifications(recipient_user_id, created_at DESC);

ALTER TABLE public.vibe_notifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.vibe_notifications FORCE ROW LEVEL SECURITY;

CREATE POLICY "Users can read own notifications"
ON public.vibe_notifications
FOR SELECT TO authenticated
USING (recipient_user_id = (SELECT auth.uid()));

CREATE POLICY "Users can update own notification read state"
ON public.vibe_notifications
FOR UPDATE TO authenticated
USING (recipient_user_id = (SELECT auth.uid()))
WITH CHECK (recipient_user_id = (SELECT auth.uid()));

REVOKE ALL ON TABLE public.vibe_notifications
FROM PUBLIC, anon, authenticated, service_role;

GRANT SELECT ON TABLE public.vibe_notifications TO authenticated;
GRANT UPDATE (is_read) ON TABLE public.vibe_notifications TO authenticated;

-- D10 migration and tests use the real D7-2/D09 security helpers.
