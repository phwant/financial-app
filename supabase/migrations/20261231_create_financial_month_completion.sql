-- Shared monthly completion status for Expense, Income, and Deduction.
-- Entry mutations invalidate affected month/type status in the same transaction.
-- 2026-12-31

BEGIN;

CREATE TABLE IF NOT EXISTS public.financial_month_completion (
  month_start date NOT NULL,
  financial_type text NOT NULL,
  completed_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT financial_month_completion_pkey
    PRIMARY KEY (month_start, financial_type),
  CONSTRAINT financial_month_completion_month_start_check
    CHECK (
      EXTRACT(DAY FROM month_start) = 1
      AND month_start >= DATE '2025-01-01'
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

CREATE OR REPLACE FUNCTION public.mark_financial_month_completed(
  p_month_start date,
  p_financial_type text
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

  v_current_month := date_trunc(
    'month',
    now() AT TIME ZONE 'Asia/Bangkok'
  )::date;

  IF p_month_start > v_current_month THEN
    RAISE EXCEPTION 'Future months cannot be completed'
      USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.financial_month_completion (
    month_start,
    financial_type,
    completed_at
  )
  VALUES (
    p_month_start,
    v_type,
    now()
  )
  ON CONFLICT (month_start, financial_type)
  DO UPDATE SET completed_at = EXCLUDED.completed_at
  RETURNING completed_at INTO v_completed_at;

  RETURN v_completed_at;
END;
$function$;

REVOKE ALL
  ON FUNCTION public.mark_financial_month_completed(date, text)
  FROM PUBLIC;

GRANT EXECUTE
  ON FUNCTION public.mark_financial_month_completed(date, text)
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
BEGIN
  IF TG_OP IN ('UPDATE', 'DELETE') THEN
    v_old_type := CASE lower(btrim(coalesce(OLD.financial_type, '')))
      WHEN 'expense' THEN 'Expense'
      WHEN 'income' THEN 'Income'
      WHEN 'deduction' THEN 'Deduction'
      ELSE NULL
    END;

    IF v_old_type IS NOT NULL THEN
      DELETE FROM public.financial_month_completion
      WHERE month_start = date_trunc('month', OLD.entry_date::timestamp)::date
        AND financial_type = v_old_type;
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
      DELETE FROM public.financial_month_completion
      WHERE month_start = date_trunc('month', NEW.entry_date::timestamp)::date
        AND financial_type = v_new_type;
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
  'Completion state per calendar month and financial type. Missing rows mean not completed; completed empty months are valid zero months.';

COMMENT ON FUNCTION public.mark_financial_month_completed(date, text) IS
  'Marks one supported current or past month/type as completed. Future months are rejected.';

COMMENT ON FUNCTION public.invalidate_financial_month_completion() IS
  'Atomically clears completion for the old and/or new month/type whenever a financial entry is inserted, updated, or deleted.';

COMMIT;
