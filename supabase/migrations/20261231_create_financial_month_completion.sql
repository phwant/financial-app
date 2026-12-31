-- Shared monthly completion status for Expense, Income, and Deduction.
-- Explicit false rows are retained; entry mutations invalidate completion atomically.
-- 2026-12-31

BEGIN;

CREATE TABLE IF NOT EXISTS public.financial_month_completion (
  entry_month date NOT NULL,
  financial_type text NOT NULL,
  is_completed boolean NOT NULL DEFAULT false,
  completed_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT financial_month_completion_pkey
    PRIMARY KEY (entry_month, financial_type),
  CONSTRAINT financial_month_completion_entry_month_check
    CHECK (
      EXTRACT(DAY FROM entry_month) = 1
      AND entry_month >= DATE '2025-01-01'
    ),
  CONSTRAINT financial_month_completion_type_check
    CHECK (financial_type IN ('Expense', 'Income', 'Deduction'))
);

ALTER TABLE public.financial_month_completion ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Allow public read access"
  ON public.financial_month_completion;

CREATE POLICY "Allow public read access"
  ON public.financial_month_completion
  FOR SELECT
  TO anon, authenticated
  USING (true);

REVOKE ALL PRIVILEGES
  ON TABLE public.financial_month_completion
  FROM PUBLIC, anon, authenticated;

GRANT SELECT
  ON TABLE public.financial_month_completion
  TO anon, authenticated;

DROP FUNCTION IF EXISTS public.set_financial_month_completion(date, text, boolean);

CREATE FUNCTION public.set_financial_month_completion(
  p_month_start date,
  p_financial_type text,
  p_is_completed boolean
)
RETURNS timestamptz
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_type text;
  v_completed_at timestamptz;
  v_current_month date;
BEGIN
  v_type := CASE lower(btrim(coalesce(p_financial_type, '')))
    WHEN 'expense' THEN 'Expense'
    WHEN 'income' THEN 'Income'
    WHEN 'deduction' THEN 'Deduction'
    ELSE NULL
  END;

  IF v_type IS NULL THEN
    RAISE EXCEPTION 'Unsupported financial type'
      USING ERRCODE = '22023';
  END IF;

  IF p_month_start IS NULL
     OR EXTRACT(DAY FROM p_month_start) <> 1
     OR p_month_start < DATE '2025-01-01' THEN
    RAISE EXCEPTION 'Invalid or unsupported month'
      USING ERRCODE = '22023';
  END IF;

  IF p_is_completed IS NULL THEN
    RAISE EXCEPTION 'Completion state is required'
      USING ERRCODE = '22023';
  END IF;

  v_current_month := date_trunc(
    'month',
    now() AT TIME ZONE 'Asia/Bangkok'
  )::date;

  IF p_month_start > v_current_month THEN
    RAISE EXCEPTION 'Future months cannot be changed'
      USING ERRCODE = '22023';
  END IF;

  IF p_is_completed THEN
    v_completed_at := now();
  ELSE
    v_completed_at := NULL;
  END IF;

  INSERT INTO public.financial_month_completion (
    entry_month,
    financial_type,
    is_completed,
    completed_at,
    updated_at
  )
  VALUES (
    p_month_start,
    v_type,
    p_is_completed,
    v_completed_at,
    now()
  )
  ON CONFLICT (entry_month, financial_type)
  DO UPDATE SET
    is_completed = EXCLUDED.is_completed,
    completed_at = EXCLUDED.completed_at,
    updated_at = EXCLUDED.updated_at
  RETURNING completed_at INTO v_completed_at;

  RETURN v_completed_at;
END;
$function$;

REVOKE ALL
  ON FUNCTION public.set_financial_month_completion(date, text, boolean)
  FROM PUBLIC;

GRANT EXECUTE
  ON FUNCTION public.set_financial_month_completion(date, text, boolean)
  TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.invalidate_financial_month_completion()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_old_type text;
  v_new_type text;
  v_old_month date;
  v_new_month date;
BEGIN
  IF TG_OP IN ('UPDATE', 'DELETE') THEN
    v_old_type := CASE lower(btrim(coalesce(OLD.financial_type, '')))
      WHEN 'expense' THEN 'Expense'
      WHEN 'income' THEN 'Income'
      WHEN 'deduction' THEN 'Deduction'
      ELSE NULL
    END;

    IF v_old_type IS NOT NULL THEN
      v_old_month := date_trunc('month', OLD.entry_date::timestamp)::date;
      INSERT INTO public.financial_month_completion (
        entry_month, financial_type, is_completed, completed_at, updated_at
      )
      VALUES (v_old_month, v_old_type, false, NULL, now())
      ON CONFLICT (entry_month, financial_type)
      DO UPDATE SET
        is_completed = false,
        completed_at = NULL,
        updated_at = now();
    END IF;
  END IF;

  IF TG_OP IN ('INSERT', 'UPDATE') THEN
    v_new_type := CASE lower(btrim(coalesce(NEW.financial_type, '')))
      WHEN 'expense' THEN 'Expense'
      WHEN 'income' THEN 'Income'
      WHEN 'deduction' THEN 'Deduction'
      ELSE NULL
    END;

    IF v_new_type IS NOT NULL THEN
      v_new_month := date_trunc('month', NEW.entry_date::timestamp)::date;
      INSERT INTO public.financial_month_completion (
        entry_month, financial_type, is_completed, completed_at, updated_at
      )
      VALUES (v_new_month, v_new_type, false, NULL, now())
      ON CONFLICT (entry_month, financial_type)
      DO UPDATE SET
        is_completed = false,
        completed_at = NULL,
        updated_at = now();
    END IF;
  END IF;

  RETURN NULL;
END;
$function$;

REVOKE ALL
  ON FUNCTION public.invalidate_financial_month_completion()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS financial_entries_invalidate_month_completion
  ON public.financial_entries;

CREATE TRIGGER financial_entries_invalidate_month_completion
AFTER INSERT OR UPDATE OR DELETE
ON public.financial_entries
FOR EACH ROW
EXECUTE FUNCTION public.invalidate_financial_month_completion();

COMMENT ON TABLE public.financial_month_completion IS
  'Completion state per calendar month and financial type. False or missing means not completed; completed empty months are valid zero months.';

COMMENT ON FUNCTION public.set_financial_month_completion(date, text, boolean) IS
  'Sets or clears completion for one supported current or past month/type. Future months are rejected.';

COMMENT ON FUNCTION public.invalidate_financial_month_completion() IS
  'Atomically marks the old and/or new month/type incomplete whenever a financial entry is inserted, updated, or deleted.';

COMMIT;
