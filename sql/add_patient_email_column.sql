-- ================================================================
-- MediQ: Safe Non-Destructive Migration to Add patient_email to tokens
-- ================================================================
-- IMPORTANT: Review before executing in Supabase Dashboard -> SQL Editor.
-- This script:
--   1. Adds a nullable `patient_email` column to `public.tokens`
--   2. Backfills `patient_email` ONLY where `patient_phone` contains '@'
--      (so existing phone numbers are never overwritten or lost)
--   3. Preserves all existing records, foreign keys, and RLS policies
-- ================================================================

ALTER TABLE public.tokens
  ADD COLUMN IF NOT EXISTS patient_email text;

UPDATE public.tokens
SET patient_email = patient_phone
WHERE patient_email IS NULL
  AND patient_phone IS NOT NULL
  AND patient_phone LIKE '%@%';

CREATE INDEX IF NOT EXISTS idx_tokens_patient_email
  ON public.tokens(patient_email);
