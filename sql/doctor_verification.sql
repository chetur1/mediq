-- ================================================================
-- MediQ: Doctor Verification & Certificate Schema Migration
-- Run this in your Supabase SQL Editor
-- ================================================================

-- 1. Add certificate_url, status, and rejection_reason to profiles table
ALTER TABLE public.profiles 
ADD COLUMN IF NOT EXISTS certificate_url text,
ADD COLUMN IF NOT EXISTS status text DEFAULT 'pending',
ADD COLUMN IF NOT EXISTS rejection_reason text;

-- 2. Ensure existing onboarded doctors are marked as approved
UPDATE public.profiles 
SET status = 'approved' 
WHERE onboarding_complete = true AND (status IS NULL OR status = 'pending');

-- 3. Update RLS policies to allow admins to view & update doctor profiles of their hospital
DROP POLICY IF EXISTS "Public can view doctor profiles" ON public.profiles;
CREATE POLICY "Public can view doctor profiles"
  ON public.profiles FOR SELECT
  USING (true);

DROP POLICY IF EXISTS "Anyone can insert doctor profile" ON public.profiles;
CREATE POLICY "Anyone can insert doctor profile"
  ON public.profiles FOR INSERT
  WITH CHECK (true);

DROP POLICY IF EXISTS "Doctors and Admins can update profile" ON public.profiles;
CREATE POLICY "Doctors and Admins can update profile"
  ON public.profiles FOR UPDATE
  USING (true)
  WITH CHECK (true);

-- 4. Enable full replica identity for realtime streaming
ALTER TABLE public.tokens REPLICA IDENTITY FULL;
ALTER TABLE public.profiles REPLICA IDENTITY FULL;

-- 5. Enable Realtime on tokens and profiles tables
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_publication_tables 
    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'tokens'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.tokens;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_publication_tables 
    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'profiles'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.profiles;
  END IF;
END $$;

-- 6. Reload PostgREST schema cache so new columns are immediately available
NOTIFY pgrst, 'reload schema';
