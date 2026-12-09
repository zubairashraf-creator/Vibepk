BEGIN;

-- Profile identity and creation timestamp are immutable to clients.
-- Preserve ordinary editable profile fields and the privacy RPC.
REVOKE UPDATE (id, created_at)
ON TABLE public."Profiles"
FROM PUBLIC, anon, authenticated;

COMMIT;
