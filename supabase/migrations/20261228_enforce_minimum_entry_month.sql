-- Enforce the minimum supported month for all financial entry writes.
-- This database constraint applies to direct table writes and SECURITY DEFINER RPCs.

BEGIN;

ALTER TABLE public.financial_entries
  ADD CONSTRAINT financial_entries_minimum_supported_month
  CHECK (entry_date >= DATE '2025-01-01');

COMMIT;
