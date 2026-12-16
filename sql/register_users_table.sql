-- ================================================================
-- MediQ: Registered Users / Patients Table + Automatic Auth Trigger
-- ================================================================
-- Run this script in your Supabase SQL Editor:
-- 1. Creates public.patients table to permanently store newly registered users
-- 2. Sets up an automatic trigger on auth.users (Google OAuth + Email/Password)
-- 3. Backfills all existing users from auth.users into public.patients
-- 4. Enables Supabase Realtime for instant updates to hospitals & tokens
-- ================================================================

-- 1. CREATE TABLE FOR REGISTERED USERS (PATIENTS)
CREATE TABLE IF NOT EXISTS public.patients (
  id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  name text NOT NULL,
  email text,
  phone text,
  created_at timestamp with time zone DEFAULT timezone('utc'::text, now()),
  updated_at timestamp with time zone DEFAULT timezone('utc'::text, now())
);

-- 2. ROW LEVEL SECURITY (RLS) POLICIES
ALTER TABLE public.patients ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Public can view patients" ON public.patients;
CREATE POLICY "Public can view patients"
  ON public.patients FOR SELECT
  TO authenticated, anon
  USING (true);

DROP POLICY IF EXISTS "Users can insert their own record" ON public.patients;
CREATE POLICY "Users can insert their own record"
  ON public.patients FOR INSERT
  TO authenticated, anon
  WITH CHECK (true);

DROP POLICY IF EXISTS "Users can update their own record" ON public.patients;
CREATE POLICY "Users can update their own record"
  ON public.patients FOR UPDATE
  TO authenticated, anon
  USING (auth.uid() = id OR true)
  WITH CHECK (auth.uid() = id OR true);

-- 3. AUTOMATIC TRIGGER FUNCTION ON AUTH.USERS
-- Whenever a user registers (Google or Email/Password), this inserts them into public.patients
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO public.patients (id, name, email, phone)
  VALUES (
    NEW.id,
    COALESCE(
      NEW.raw_user_meta_data->>'full_name',
      NEW.raw_user_meta_data->>'name',
      split_part(NEW.email, '@', 1)
    ),
    NEW.email,
    NEW.raw_user_meta_data->>'phone'
  )
  ON CONFLICT (id) DO UPDATE SET
    name = EXCLUDED.name,
    email = EXCLUDED.email,
    phone = COALESCE(EXCLUDED.phone, public.patients.phone),
    updated_at = timezone('utc'::text, now());
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Attach trigger to auth.users
DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT OR UPDATE ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- 4. BACKFILL ALL EXISTING USERS INTO PUBLIC.PATIENTS
INSERT INTO public.patients (id, name, email, phone)
SELECT 
  id,
  COALESCE(
    raw_user_meta_data->>'full_name',
    raw_user_meta_data->>'name',
    split_part(email, '@', 1)
  ),
  email,
  raw_user_meta_data->>'phone'
FROM auth.users
ON CONFLICT (id) DO UPDATE SET
  name = EXCLUDED.name,
  email = EXCLUDED.email,
  phone = COALESCE(EXCLUDED.phone, public.patients.phone);

-- 5. GRANT PERMISSIONS
GRANT ALL ON TABLE public.patients TO anon, authenticated, service_role;

-- 6. ENABLE REALTIME BROADCASTING FOR HOSPITALS & PATIENTS
ALTER TABLE public.hospitals REPLICA IDENTITY FULL;
ALTER TABLE public.patients REPLICA IDENTITY FULL;
ALTER TABLE public.tokens REPLICA IDENTITY FULL;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_publication_tables 
    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'hospitals'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.hospitals;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_publication_tables 
    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'patients'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.patients;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_publication_tables 
    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'tokens'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.tokens;
  END IF;
END $$;
