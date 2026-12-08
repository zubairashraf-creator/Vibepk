\set ON_ERROR_STOP on

CREATE FUNCTION pg_temp.assert_true(p_value boolean, p_label text)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_value IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'D7-4 TEST FAILED: %', p_label;
    END IF;
END;
$$;

-- Anonymous users retain public reads.
SELECT pg_temp.assert_true(
    has_table_privilege('anon', 'public."Profiles"', 'SELECT')
    AND has_table_privilege('anon', 'public.videos', 'SELECT'),
    'anonymous public SELECT preserved'
);

-- Anonymous table-level write and structural privileges denied.
SELECT pg_temp.assert_true(
    NOT has_table_privilege('anon', 'public."Profiles"', 'INSERT')
    AND NOT has_table_privilege('anon', 'public."Profiles"', 'UPDATE')
    AND NOT has_table_privilege('anon', 'public."Profiles"', 'DELETE')
    AND NOT has_table_privilege('anon', 'public."Profiles"', 'TRUNCATE')
    AND NOT has_table_privilege('anon', 'public."Profiles"', 'REFERENCES')
    AND NOT has_table_privilege('anon', 'public."Profiles"', 'TRIGGER')
    AND NOT has_table_privilege('anon', 'public."Profiles"', 'MAINTAIN')
    AND NOT has_table_privilege('anon', 'public.videos', 'INSERT')
    AND NOT has_table_privilege('anon', 'public.videos', 'UPDATE')
    AND NOT has_table_privilege('anon', 'public.videos', 'DELETE')
    AND NOT has_table_privilege('anon', 'public.videos', 'TRUNCATE')
    AND NOT has_table_privilege('anon', 'public.videos', 'REFERENCES')
    AND NOT has_table_privilege('anon', 'public.videos', 'TRIGGER')
    AND NOT has_table_privilege('anon', 'public.videos', 'MAINTAIN'),
    'anonymous table-level write and structural privileges denied'
);

-- Check every column, including columns added in future migrations.
SELECT pg_temp.assert_true(
    NOT EXISTS (
        SELECT 1
        FROM information_schema.columns c
        WHERE c.table_schema = 'public'
          AND c.table_name IN ('Profiles', 'videos')
          AND (
              has_column_privilege(
                  'anon',
                  format('%I.%I', c.table_schema, c.table_name),
                  c.column_name,
                  'INSERT'
              )
              OR has_column_privilege(
                  'anon',
                  format('%I.%I', c.table_schema, c.table_name),
                  c.column_name,
                  'UPDATE'
              )
              OR has_column_privilege(
                  'anon',
                  format('%I.%I', c.table_schema, c.table_name),
                  c.column_name,
                  'REFERENCES'
              )
          )
    ),
    'anonymous column-level write and references privileges denied'
);

-- Signed-in users retain normal CRUD.
SELECT pg_temp.assert_true(
    has_table_privilege('authenticated', 'public."Profiles"', 'SELECT')
    AND has_table_privilege('authenticated', 'public."Profiles"', 'INSERT')
    AND has_table_privilege('authenticated', 'public."Profiles"', 'UPDATE')
    AND has_table_privilege('authenticated', 'public."Profiles"', 'DELETE')
    AND has_table_privilege('authenticated', 'public.videos', 'SELECT')
    AND has_table_privilege('authenticated', 'public.videos', 'INSERT')
    AND has_table_privilege('authenticated', 'public.videos', 'UPDATE')
    AND has_table_privilege('authenticated', 'public.videos', 'DELETE'),
    'authenticated CRUD preserved'
);

SELECT pg_temp.assert_true(
    NOT has_table_privilege('authenticated', 'public."Profiles"', 'TRUNCATE')
    AND NOT has_table_privilege('authenticated', 'public."Profiles"', 'REFERENCES')
    AND NOT has_table_privilege('authenticated', 'public."Profiles"', 'TRIGGER')
    AND NOT has_table_privilege('authenticated', 'public."Profiles"', 'MAINTAIN')
    AND NOT has_table_privilege('authenticated', 'public.videos', 'TRUNCATE')
    AND NOT has_table_privilege('authenticated', 'public.videos', 'REFERENCES')
    AND NOT has_table_privilege('authenticated', 'public.videos', 'TRIGGER')
    AND NOT has_table_privilege('authenticated', 'public.videos', 'MAINTAIN'),
    'authenticated table-level structural privileges denied'
);

SELECT pg_temp.assert_true(
    NOT EXISTS (
        SELECT 1
        FROM information_schema.columns c
        WHERE c.table_schema = 'public'
          AND c.table_name IN ('Profiles', 'videos')
          AND has_column_privilege(
              'authenticated',
              format('%I.%I', c.table_schema, c.table_name),
              c.column_name,
              'REFERENCES'
          )
    ),
    'authenticated column-level references privileges denied'
);

\echo 'D7-4 PUBLIC TABLE ACL TESTS PASSED'
