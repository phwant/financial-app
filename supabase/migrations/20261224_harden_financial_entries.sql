
-- Security hardening for public.financial_entries
-- 2026-12-24

BEGIN;

-- Remove column-level privileges.
DO $$
DECLARE
  r RECORD;
BEGIN
  FOR r IN
    SELECT DISTINCT grantee, column_name, privilege_type
    FROM information_schema.column_privileges
    WHERE table_schema = 'public'
      AND table_name = 'financial_entries'
      AND grantee IN ('anon', 'authenticated')
  LOOP
    EXECUTE format(
      'REVOKE %s (%I) ON TABLE public.financial_entries FROM %I',
      r.privilege_type,
      r.column_name,
      r.grantee
    );
  END LOOP;
END;
$$;

-- Read-only table access.
REVOKE ALL PRIVILEGES
ON TABLE public.financial_entries
FROM anon, authenticated;

GRANT SELECT
ON TABLE public.financial_entries
TO anon, authenticated;

-- Remove direct sequence access.
REVOKE ALL PRIVILEGES
ON SEQUENCE public.financial_entries_id_seq
FROM anon, authenticated;

-- Remove direct-write policies.
DROP POLICY IF EXISTS "Allow public insert access"
ON public.financial_entries;

DROP POLICY IF EXISTS "Allow public update access"
ON public.financial_entries;

DROP POLICY IF EXISTS "Allow public delete access"
ON public.financial_entries;

-- Read access for both API roles.
DROP POLICY IF EXISTS "Allow public read access"
ON public.financial_entries;

CREATE POLICY "Allow public read access"
ON public.financial_entries
FOR SELECT
TO anon, authenticated
USING (true);

COMMIT;
