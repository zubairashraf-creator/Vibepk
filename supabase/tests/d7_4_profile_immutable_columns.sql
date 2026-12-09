\set ON_ERROR_STOP on

DO $$
BEGIN
    IF has_column_privilege('authenticated', 'public."Profiles"', 'id', 'UPDATE') THEN
        RAISE EXCEPTION 'Authenticated users must not update Profiles.id';
    END IF;

    IF has_column_privilege('authenticated', 'public."Profiles"', 'created_at', 'UPDATE') THEN
        RAISE EXCEPTION 'Authenticated users must not update Profiles.created_at';
    END IF;

    IF has_column_privilege('authenticated', 'public."Profiles"', 'is_private', 'UPDATE') THEN
        RAISE EXCEPTION 'Authenticated users must not update Profiles.is_private directly';
    END IF;

    IF has_column_privilege('authenticated', 'public."Profiles"', 'username', 'UPDATE') IS NOT TRUE
       OR has_column_privilege('authenticated', 'public."Profiles"', 'display_name', 'UPDATE') IS NOT TRUE
       OR has_column_privilege('authenticated', 'public."Profiles"', 'avatar_url', 'UPDATE') IS NOT TRUE
       OR has_column_privilege('authenticated', 'public."Profiles"', 'bio', 'UPDATE') IS NOT TRUE
       OR has_column_privilege('authenticated', 'public."Profiles"', 'updated_at', 'UPDATE') IS NOT TRUE THEN
        RAISE EXCEPTION 'An intended editable profile column lost UPDATE permission';
    END IF;

    IF has_table_privilege('authenticated', 'public."Profiles"', 'UPDATE') THEN
        RAISE EXCEPTION 'Authenticated users must not have table-level UPDATE';
    END IF;
END;
$$;

\echo 'D7-4 PROFILE IMMUTABLE COLUMNS TESTS PASSED'
