-- Financial Behavior: explicit monthly completion states.
-- One shared status per month and financial category, consistent with the
-- app's existing shared Supabase data model.

BEGIN;

CREATE TABLE IF NOT EXISTS public.financial_month_completion_status (
  entry_month date NOT NULL,
  financial_type text NOT NULL
    CHECK (financial_type IN ('Income', 'Expense', 'Deduction')),
  completed_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (entry_month, financial_type),
  CONSTRAINT financial_month_completion_first_day
    CHECK (EXTRACT(DAY FROM entry_month) = 1),
  CONSTRAINT financial_month_completion_minimum_month
    CHECK (entry_month >= DATE '2025-01-01')
);

ALTER TABLE public.financial_month_completion_status
  ENABLE ROW LEVEL SECURITY;

REVOKE ALL PRIVILEGES
ON TABLE public.financial_month_completion_status
FROM anon, authenticated;

GRANT SELECT
ON TABLE public.financial_month_completion_status
TO anon, authenticated;

DROP POLICY IF EXISTS "Allow public read completion status"
ON public.financial_month_completion_status;

CREATE POLICY "Allow public read completion status"
ON public.financial_month_completion_status
FOR SELECT
TO anon, authenticated
USING (true);

CREATE OR REPLACE FUNCTION public.mark_financial_month_completed(
  p_entry_month date,
  p_financial_type text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_entry_month IS NULL
     OR EXTRACT(DAY FROM p_entry_month) <> 1 THEN
    RAISE EXCEPTION 'A valid first day of month is required';
  END IF;

  IF p_entry_month < DATE '2025-01-01' THEN
    RAISE EXCEPTION 'Month is earlier than the supported period';
  END IF;

  IF p_entry_month > date_trunc('month', pg_catalog.timezone('Asia/Bangkok', CURRENT_TIMESTAMP))::date THEN
    RAISE EXCEPTION 'Future months cannot be marked completed';
  END IF;

  IF p_financial_type NOT IN ('Income', 'Expense', 'Deduction') THEN
    RAISE EXCEPTION 'Unsupported financial type';
  END IF;

  INSERT INTO public.financial_month_completion_status (
    entry_month,
    financial_type,
    completed_at
  )
  VALUES (
    p_entry_month,
    p_financial_type,
    now()
  )
  ON CONFLICT (entry_month, financial_type)
  DO UPDATE SET completed_at = EXCLUDED.completed_at;
END;
$$;

REVOKE ALL
ON FUNCTION public.mark_financial_month_completed(date, text)
FROM PUBLIC;

GRANT EXECUTE
ON FUNCTION public.mark_financial_month_completed(date, text)
TO anon, authenticated;

-- Any successful entry insert, edit, or delete invalidates only the
-- affected month/category. Running inside the entry transaction keeps
-- completion state and financial data consistent, including batch RPCs.
CREATE OR REPLACE FUNCTION public.reset_financial_month_completion_on_entry_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP <> 'INSERT' THEN
    IF OLD.financial_type IN ('Income', 'Expense', 'Deduction')
       AND OLD.entry_date IS NOT NULL THEN
      DELETE FROM public.financial_month_completion_status
      WHERE entry_month = date_trunc('month', OLD.entry_date)::date
        AND financial_type = OLD.financial_type;
    END IF;
  END IF;

  IF TG_OP <> 'DELETE' THEN
    IF NEW.financial_type IN ('Income', 'Expense', 'Deduction')
       AND NEW.entry_date IS NOT NULL THEN
      DELETE FROM public.financial_month_completion_status
      WHERE entry_month = date_trunc('month', NEW.entry_date)::date
        AND financial_type = NEW.financial_type;
    END IF;
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL
ON FUNCTION public.reset_financial_month_completion_on_entry_change()
FROM PUBLIC;

DROP TRIGGER IF EXISTS financial_entries_reset_month_completion
ON public.financial_entries;

CREATE TRIGGER financial_entries_reset_month_completion
AFTER INSERT OR UPDATE OR DELETE
ON public.financial_entries
FOR EACH ROW
EXECUTE FUNCTION public.reset_financial_month_completion_on_entry_change();

COMMIT;
