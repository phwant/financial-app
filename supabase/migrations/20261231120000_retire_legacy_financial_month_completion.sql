-- Retire the legacy financial month completion path.
-- Keep financial_month_completion_status intact as a temporary read-only backup.
-- This migration only removes the legacy trigger and RPC functions.
-- 2026-12-31

BEGIN;

-- Safety checks: never remove the legacy path unless the replacement is present.
DO $block$
BEGIN
  IF to_regclass('public.financial_month_completion') IS NULL THEN
    RAISE EXCEPTION 'Replacement table public.financial_month_completion is missing';
  END IF;

  IF to_regprocedure('public.set_financial_month_completion(date,text,boolean)') IS NULL THEN
    RAISE EXCEPTION 'Replacement RPC public.set_financial_month_completion(date,text,boolean) is missing';
  END IF;

  IF to_regprocedure('public.invalidate_financial_month_completion()') IS NULL THEN
    RAISE EXCEPTION 'Replacement trigger function public.invalidate_financial_month_completion() is missing';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_trigger AS trigger_row
    JOIN pg_class AS table_row
      ON table_row.oid = trigger_row.tgrelid
    JOIN pg_namespace AS schema_row
      ON schema_row.oid = table_row.relnamespace
    WHERE schema_row.nspname = 'public'
      AND table_row.relname = 'financial_entries'
      AND trigger_row.tgname = 'financial_entries_invalidate_month_completion'
      AND NOT trigger_row.tgisinternal
      AND (trigger_row.tgtype & 1) = 1
      AND (trigger_row.tgtype & 28) = 28
      AND (trigger_row.tgtype & 2) = 0
  ) THEN
    RAISE EXCEPTION 'Replacement AFTER ROW INSERT/UPDATE/DELETE trigger is missing or incomplete';
  END IF;
END;
$block$;

-- Remove the legacy trigger first so its trigger function is no longer dependent.
DROP TRIGGER IF EXISTS financial_entries_reset_month_completion
  ON public.financial_entries;

-- Retire the legacy RPC and trigger function.
DROP FUNCTION IF EXISTS public.mark_financial_month_completed(date, text);
DROP FUNCTION IF EXISTS public.reset_financial_month_completion_on_entry_change();

-- Intentionally retain public.financial_month_completion_status as a temporary
-- backup. Do not drop it until a separate retention/cleanup decision is approved.

COMMIT;
