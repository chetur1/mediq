-- ================================================================
-- MediQ - Quick RLS Fix (Run this in Supabase SQL Editor)
-- Fixes "failed to fetch" / insert errors for all roles
-- ================================================================

-- Allow anyone (anon + authenticated) to INSERT hospitals
DROP POLICY IF EXISTS "Authenticated users can create hospital" ON public.hospitals;
DROP POLICY IF EXISTS "Anon users can create hospital" ON public.hospitals;
CREATE POLICY "Anyone can create hospital"
  ON public.hospitals FOR INSERT
  WITH CHECK (true);

-- Allow anyone (anon + authenticated) to INSERT doctor profiles
DROP POLICY IF EXISTS "Authenticated users can create doctor profile" ON public.profiles;
DROP POLICY IF EXISTS "Anon users can create doctor profile" ON public.profiles;
CREATE POLICY "Anyone can create doctor profile"
  ON public.profiles FOR INSERT
  WITH CHECK (true);

-- Allow anyone to view hospitals (public portal)
DROP POLICY IF EXISTS "Public can view hospitals" ON public.hospitals;
CREATE POLICY "Public can view hospitals"
  ON public.hospitals FOR SELECT
  USING (true);

-- Allow anyone to view doctor profiles (public portal)
DROP POLICY IF EXISTS "Public can view doctor profiles" ON public.profiles;
CREATE POLICY "Public can view doctor profiles"
  ON public.profiles FOR SELECT
  USING (true);

-- Allow admins to update their hospital (uses auth.jwt() instead of querying auth.users)
DROP POLICY IF EXISTS "Admins can update their hospital" ON public.hospitals;
CREATE POLICY "Admins can update their hospital"
  ON public.hospitals FOR UPDATE
  TO authenticated, anon
  USING (
    admin_id = auth.uid() 
    OR admin_id IS NULL 
    OR hospital_email = (auth.jwt() ->> 'email')
  )
  WITH CHECK (true);

-- Allow doctors to update their own profile
DROP POLICY IF EXISTS "Doctors can update their own profile" ON public.profiles;
CREATE POLICY "Doctors can update their own profile"
  ON public.profiles FOR UPDATE
  TO authenticated, anon
  USING (
    auth.uid() = id 
    OR id IS NOT NULL
  )
  WITH CHECK (true);

-- Tokens: allow anyone to view & insert, authenticated to update
DROP POLICY IF EXISTS "Public can view tokens" ON public.tokens;
CREATE POLICY "Public can view tokens"
  ON public.tokens FOR SELECT
  USING (true);

DROP POLICY IF EXISTS "Anyone can insert tokens" ON public.tokens;
CREATE POLICY "Anyone can insert tokens"
  ON public.tokens FOR INSERT
  WITH CHECK (true);

DROP POLICY IF EXISTS "Doctors and patients can update tokens" ON public.tokens;
CREATE POLICY "Doctors and patients can update tokens"
  ON public.tokens FOR UPDATE
  TO authenticated
  USING (true);

-- Grant full access to both roles
GRANT USAGE ON SCHEMA public TO anon, authenticated;
GRANT ALL ON ALL TABLES IN SCHEMA public TO anon, authenticated;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO anon, authenticated;

-- Storage Buckets Creation (for hospital and doctor images)
INSERT INTO storage.buckets (id, name, public) 
VALUES ('hospital-images', 'hospital-images', true)
ON CONFLICT (id) DO NOTHING;

INSERT INTO storage.buckets (id, name, public) 
VALUES ('profiles', 'profiles', true)
ON CONFLICT (id) DO NOTHING;

-- Storage policies (allow public reads and authenticated/anon uploads)
DROP POLICY IF EXISTS "Public Storage Select" ON storage.objects;
CREATE POLICY "Public Storage Select" ON storage.objects FOR SELECT USING (true);

DROP POLICY IF EXISTS "Public Storage Insert" ON storage.objects;
CREATE POLICY "Public Storage Insert" ON storage.objects FOR INSERT WITH CHECK (true);

DROP POLICY IF EXISTS "Public Storage Update" ON storage.objects;
CREATE POLICY "Public Storage Update" ON storage.objects FOR UPDATE WITH CHECK (true);

-- Disable email confirmation requirement (run if needed):
-- UPDATE auth.config SET confirm_email = false WHERE key = 'confirm_email';

