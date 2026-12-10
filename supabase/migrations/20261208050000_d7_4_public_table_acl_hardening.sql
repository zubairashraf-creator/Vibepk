BEGIN;

-- Preserve anonymous public reads, but remove table-level write/admin access.
REVOKE ALL PRIVILEGES ON TABLE public."Profiles", public.videos
FROM anon;

GRANT SELECT ON TABLE public."Profiles", public.videos
TO anon;

-- Table-level REVOKE does not remove column-level grants.
REVOKE INSERT (
    id, username, display_name, avatar_url, bio, created_at, updated_at
), UPDATE (
    id, username, display_name, avatar_url, bio, created_at, updated_at
), REFERENCES (
    id, username, display_name, avatar_url, bio, created_at, updated_at
)
ON TABLE public."Profiles"
FROM anon;

REVOKE INSERT (
    id, user_id, video_url, "thumbnail-url", caption, created_at,
    likes_count, "comments-count", views_count, "updated-at",
    visibility, storage_bucket, storage_path, category
), UPDATE (
    id, user_id, video_url, "thumbnail-url", caption, created_at,
    likes_count, "comments-count", views_count, "updated-at",
    visibility, storage_bucket, storage_path, category
), REFERENCES (
    id, user_id, video_url, "thumbnail-url", caption, created_at,
    likes_count, "comments-count", views_count, "updated-at",
    visibility, storage_bucket, storage_path, category
)
ON TABLE public.videos
FROM anon;

-- Preserve signed-in CRUD, but remove unnecessary column REFERENCES grants.
REVOKE ALL PRIVILEGES ON TABLE public."Profiles", public.videos
FROM authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE
ON TABLE public."Profiles", public.videos
TO authenticated;

REVOKE REFERENCES (
    id, username, display_name, avatar_url, bio, created_at, updated_at
)
ON TABLE public."Profiles"
FROM authenticated;

REVOKE REFERENCES (
    id, user_id, video_url, "thumbnail-url", caption, created_at,
    likes_count, "comments-count", views_count, "updated-at",
    visibility, storage_bucket, storage_path, category
)
ON TABLE public.videos
FROM authenticated;

COMMIT;
