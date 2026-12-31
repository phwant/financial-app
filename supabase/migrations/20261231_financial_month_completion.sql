-- Financial Behavior month completion state
-- Each financial category is completed independently for each month.
-- Entry writes atomically invalidate the affected category/month through a trigger.

BEGIN;

CREATE TABLE IF NOT EXISTS public.financial_month_completion (
  entry_month date NOT NULL,
  financial_type text NOT NULL,
  is_completed boolean NOT NULL DEFAULT false,
  completed_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT financial_month_completion_pkey
    PRIMARY KEY (entry_month, financial_type),
  CONSTRAINT financial_month_completion_month_start
    CHECK (EXTRACT(DAY FROM entry_month) = 1),
  CONSTRAINT financial_month_completion_supported_month
    CHECK (entry_month >= DATE '2025-01-01'),
  CONSTRAINT financial_month_completion_type
    CHECK (financial_type IN ('Income', 'Expense', 'Deduction')),
  CONSTRAINT financial_month_completion_completed_at
    CHECK (
      (is_completed AND completed_at IS NOT NULL)
      OR
      (NOT is_completed AND completed_at IS NULL)
    )
);

ALTER TABLE public.financial_month_completion ENABLE ROW LEVEL SECURITY;

REVOKE ALL PRIVILEGES
ON TABLE public.financial_month_completion
FROM anon, authenticated;

GRANT SELECT
ON TABLE public.financial_month_completion
TO anon, authenticated;

DROP POLICY IF EXISTS "Allow public read access"
ON public.financial_month_completion;

CREATE POLICY "Allow public read access"
ON public.financial_month_completion
FOR SELECT
TO anon, authenticated
USING (true);

CREATE OR REPLACE FUNCTION public.set_financial_month_completion(
  p_entry_month date,
  p_financial_type text,
  p_is_completed boolean
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_type text;
  v_month date;
BEGIN
  v_type := CASE lower(trim(coalesce(p_financial_type, '')))
    WHEN 'income' THEN 'Income'
    WHEN 'expense' THEN 'Expense'
    WHEN 'deduction' THEN 'Deduction'
    ELSE NULL
  END;

  IF v_type IS NULL THEN
    RAISE EXCEPTION 'Unsupported financial type';
  END IF;

  IF p_entry_month IS NULL
     OR EXTRACT(DAY FROM p_entry_month) <> 1
     OR p_entry_month < DATE '2025-01-01' THEN
    RAISE EXCEPTION 'Invalid or unsupported entry month';
  END IF;

  v_month := date_trunc('month', CURRENT_DATE)::date;
  IF p_entry_month > v_month THEN
    RAISE EXCEPTION 'Future months cannot be completed';
  END IF;

  INSERT INTO public.financial_month_completion (
    entry_month,
    financial_type,
    is_completed,
    completed_at,
    updated_at
  )
  VALUES (
    p_entry_month,
    v_type,
    coalesce(p_is_completed, false),
    CASE WHEN coalesce(p_is_completed, false) THEN now() ELSE NULL END,
    now()
  )
  ON CONFLICT (entry_month, financial_type)
  DO UPDATE SET
    is_completed = EXCLUDED.is_completed,
    completed_at = EXCLUDED.completed_at,
    updated_at = now();

  RETURN true;
END;
$$;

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
AS $$
DECLARE
  v_old_type text;
  v_new_type text;
  v_old_month date;
  v_new_month date;
BEGIN
  IF TG_OP <> 'INSERT' THEN
    v_old_type := CASE lower(trim(coalesce(OLD.financial_type, '')))
      WHEN 'income' THEN 'Income'
      WHEN 'expense' THEN 'Expense'
      WHEN 'deduction' THEN 'Deduction'
      ELSE NULL
    END;
    v_old_month := date_trunc('month', OLD.entry_date)::date;

    IF v_old_type IS NOT NULL AND v_old_month >= DATE '2025-01-01' THEN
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

  IF TG_OP <> 'DELETE' THEN
    v_new_type := CASE lower(trim(coalesce(NEW.financial_type, '')))
      WHEN 'income' THEN 'Income'
      WHEN 'expense' THEN 'Expense'
      WHEN 'deduction' THEN 'Deduction'
      ELSE NULL
    END;
    v_new_month := date_trunc('month', NEW.entry_date)::date;

    IF v_new_type IS NOT NULL AND v_new_month >= DATE '2025-01-01'
       AND (TG_OP = 'INSERT'
            OR v_new_type IS DISTINCT FROM v_old_type
            OR v_new_month IS DISTINCT FROM v_old_month) THEN
      INSERT INTO public.financial_month_completion (
        entry_month, financial_type, is_completed, completed_at, updated_at
      )
      VALUES (v_new_month, v_new_type, false, NULL, now())
      ON CONFLICT (entry_month, financial_type)
      DO UPDATE SET
        is_completed = false,
        completed_at = NULL,
        updated_at = now();
    ELSIF TG_OP = 'UPDATE'
       AND v_new_type IS NOT NULL
       AND v_new_month >= DATE '2025-01-01' THEN
      -- Even an edit within the same month invalidates its completion state.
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

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS financial_entries_invalidate_month_completion
ON public.financial_entries;

CREATE TRIGGER financial_entries_invalidate_month_completion
AFTER INSERT OR UPDATE OR DELETE
ON public.financial_entries
FOR EACH ROW
EXECUTE FUNCTION public.invalidate_financial_month_completion();

-- A historical Fixed/Variable classification change also affects Expense
-- analysis for that effective month and every later month.
CREATE OR REPLACE FUNCTION public.invalidate_expense_completion_for_type_history()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_effective_month date;
  v_old_identity_id public.item_identity_expense_type_history.item_identity_id%TYPE;
  v_new_identity_id public.item_identity_expense_type_history.item_identity_id%TYPE;
BEGIN
  IF TG_OP <> 'INSERT' THEN
    v_old_identity_id := OLD.item_identity_id;
  END IF;
  IF TG_OP <> 'DELETE' THEN
    v_new_identity_id := NEW.item_identity_id;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    v_effective_month := LEAST(
      date_trunc('month', OLD.effective_month)::date,
      date_trunc('month', NEW.effective_month)::date
    );
  ELSIF TG_OP = 'DELETE' THEN
    v_effective_month := date_trunc('month', OLD.effective_month)::date;
  ELSE
    v_effective_month := date_trunc('month', NEW.effective_month)::date;
  END IF;

  IF v_effective_month IS NOT NULL
     AND v_effective_month >= DATE '2025-01-01' THEN
    UPDATE public.financial_month_completion AS completion
    SET
      is_completed = false,
      completed_at = NULL,
      updated_at = now()
    WHERE completion.financial_type = 'Expense'
      AND completion.entry_month >= v_effective_month
      AND completion.is_completed = true
      AND EXISTS (
        SELECT 1
        FROM public.financial_entries AS entry
        WHERE entry.financial_type = 'Expense'
          AND entry.item_identity_id IN (v_old_identity_id, v_new_identity_id)
          AND date_trunc('month', entry.entry_date)::date = completion.entry_month
      );
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS item_identity_expense_type_history_invalidate_completion
ON public.item_identity_expense_type_history;

CREATE TRIGGER item_identity_expense_type_history_invalidate_completion
AFTER INSERT OR UPDATE OR DELETE
ON public.item_identity_expense_type_history
FOR EACH ROW
EXECUTE FUNCTION public.invalidate_expense_completion_for_type_history();

COMMIT;
