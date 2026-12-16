-- ================================================================
-- MediQ Hospital Ecosystem - Master Database Schema & RLS Policies
-- Run this script in your Supabase Dashboard -> SQL Editor
-- ================================================================

-- 0. CLEANUP (Remove unwanted test hospitals)
DELETE FROM public.hospitals WHERE name ILIKE '%Sangameshwar%';

-- 1. HOSPITALS TABLE
CREATE TABLE IF NOT EXISTS public.hospitals (
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  name text NOT NULL,
  address text,
  admin_id uuid,
  hospital_email text,
  created_at timestamp with time zone DEFAULT timezone('utc'::text, now()),
  photo_url text,
  description text,
  specialty text,
  staff_count integer DEFAULT 0,
  onboarding_complete boolean DEFAULT false,
  tagline text,
  established_year integer,
  total_beds integer DEFAULT 0,
  patients_per_year text,
  hospital_type text DEFAULT 'Multi Speciality'::text,
  phone text,
  emergency_phone text,
  city text,
  state text,
  pin_code text,
  google_maps_location text,
  services text[] DEFAULT '{}'::text[],
  about_image text,
  infra_image text,
  equipment_image text,
  exterior_image text,
  equipment_list jsonb DEFAULT '[]'::jsonb,
  gallery_images text[] DEFAULT '{}'::text[],
  join_code text UNIQUE DEFAULT ('HOSP-' || UPPER(SUBSTRING(MD5(RANDOM()::TEXT) FROM 1 FOR 6))),
  CONSTRAINT hospitals_pkey PRIMARY KEY (id),
  CONSTRAINT hospitals_admin_id_fkey FOREIGN KEY (admin_id) REFERENCES auth.users(id) ON DELETE SET NULL
);

-- 2. PROFILES TABLE (Doctors & Medical Staff)
CREATE TABLE IF NOT EXISTS public.profiles (
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  name text,
  specialization text,
  age integer,
  experience integer,
  diseases text,
  description text,
  photo_url text,
  updated_at timestamp with time zone DEFAULT timezone('utc'::text, now()),
  hospital_id uuid,
  email text,
  category text DEFAULT 'General',
  room_number text,
  qualification text,
  certificate_url text,
  status text DEFAULT 'pending'::text,
  rejection_reason text,
  onboarding_complete boolean DEFAULT false,
  CONSTRAINT profiles_pkey PRIMARY KEY (id),
  CONSTRAINT profiles_hospital_id_fkey FOREIGN KEY (hospital_id) REFERENCES public.hospitals(id) ON DELETE CASCADE,
  CONSTRAINT profiles_auth_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE
);

-- 3. PATIENTS TABLE (Registered Patients / Users)
CREATE TABLE IF NOT EXISTS public.patients (
  id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  name text NOT NULL,
  email text,
  phone text,
  created_at timestamp with time zone DEFAULT timezone('utc'::text, now()),
  updated_at timestamp with time zone DEFAULT timezone('utc'::text, now())
);

-- Automatic trigger function on auth.users to keep public.patients in sync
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

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT OR UPDATE ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- 4. TOKENS TABLE (Queue Management)
CREATE TABLE IF NOT EXISTS public.tokens (
  id bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
  doctor_id uuid NOT NULL,
  num integer NOT NULL,
  patient_name text NOT NULL,
  patient_age integer,
  patient_phone text,
  status text DEFAULT 'pending'::text,
  created_at timestamp with time zone DEFAULT timezone('utc'::text, now()),
  patient_id uuid,
  CONSTRAINT tokens_pkey PRIMARY KEY (id),
  CONSTRAINT tokens_doctor_id_fkey FOREIGN KEY (doctor_id) REFERENCES public.profiles(id) ON DELETE CASCADE,
  CONSTRAINT tokens_patient_id_fkey FOREIGN KEY (patient_id) REFERENCES auth.users(id) ON DELETE SET NULL
);

-- 5. HOSPITAL_FEEDBACK TABLE (Reviews & Ratings)
CREATE TABLE IF NOT EXISTS public.hospital_feedback (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  hospital_id uuid NOT NULL REFERENCES public.hospitals(id) ON DELETE CASCADE,
  patient_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  patient_name text NOT NULL,
  patient_email text,
  rating integer NOT NULL CHECK (rating >= 1 AND rating <= 5),
  category text DEFAULT 'General',
  feedback_text text NOT NULL,
  created_at timestamp with time zone DEFAULT timezone('utc'::text, now())
);

-- 6. TREATMENT COST ESTIMATES & HISTORY (Doctor-Assigned Cost & Patient Approval)
CREATE TABLE IF NOT EXISTS public.treatment_cost_estimates (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  token_id bigint NOT NULL UNIQUE REFERENCES public.tokens(id) ON DELETE CASCADE,
  doctor_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  patient_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  hospital_id uuid NOT NULL REFERENCES public.hospitals(id) ON DELETE CASCADE,
  consultation_fee numeric(12,2) NOT NULL CHECK (consultation_fee >= 0),
  estimated_treatment_cost numeric(12,2) NOT NULL DEFAULT 0 CHECK (estimated_treatment_cost >= 0),
  additional_charges numeric(12,2) NOT NULL DEFAULT 0 CHECK (additional_charges >= 0),
  total_estimated_amount numeric(12,2) NOT NULL CHECK (total_estimated_amount >= 0),
  remarks text,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'rejected', 'revised')),
  version integer NOT NULL DEFAULT 1,
  created_at timestamp with time zone NOT NULL DEFAULT timezone('utc'::text, now()),
  updated_at timestamp with time zone NOT NULL DEFAULT timezone('utc'::text, now()),
  responded_at timestamp with time zone
);

CREATE TABLE IF NOT EXISTS public.treatment_cost_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  estimate_id uuid NOT NULL REFERENCES public.treatment_cost_estimates(id) ON DELETE CASCADE,
  token_id bigint NOT NULL REFERENCES public.tokens(id) ON DELETE CASCADE,
  doctor_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  patient_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  hospital_id uuid NOT NULL REFERENCES public.hospitals(id) ON DELETE CASCADE,
  version integer NOT NULL,
  consultation_fee numeric(12,2) NOT NULL CHECK (consultation_fee >= 0),
  estimated_treatment_cost numeric(12,2) NOT NULL DEFAULT 0 CHECK (estimated_treatment_cost >= 0),
  additional_charges numeric(12,2) NOT NULL DEFAULT 0 CHECK (additional_charges >= 0),
  total_estimated_amount numeric(12,2) NOT NULL CHECK (total_estimated_amount >= 0),
  remarks text,
  status text NOT NULL CHECK (status IN ('pending', 'accepted', 'rejected', 'revised')),
  actor_role text NOT NULL CHECK (actor_role IN ('doctor', 'patient')),
  actor_id uuid NOT NULL,
  created_at timestamp with time zone NOT NULL DEFAULT timezone('utc'::text, now()),
  responded_at timestamp with time zone
);

-- 7. MEDISTORE VISITS TABLE (Online Pharmacy Redirect Logs)
CREATE TABLE IF NOT EXISTS public.medistore_visits (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  store_name text NOT NULL DEFAULT 'Apollo Pharmacy',
  store_url text NOT NULL DEFAULT 'https://www.apollopharmacy.in/',
  visited_at timestamp with time zone NOT NULL DEFAULT timezone('utc'::text, now())
);

-- ================================================================
-- ROW LEVEL SECURITY (RLS) POLICIES
-- ================================================================

ALTER TABLE public.hospitals ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.patients ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tokens ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.hospital_feedback ENABLE ROW LEVEL SECURITY;

-- HOSPITALS POLICIES
DROP POLICY IF EXISTS "Public can view hospitals" ON public.hospitals;
CREATE POLICY "Public can view hospitals"
  ON public.hospitals FOR SELECT
  USING (true);

DROP POLICY IF EXISTS "Authenticated users can create hospital" ON public.hospitals;
CREATE POLICY "Authenticated users can create hospital"
  ON public.hospitals FOR INSERT
  TO authenticated, anon
  WITH CHECK (true);

DROP POLICY IF EXISTS "Admins can update their hospital" ON public.hospitals;
CREATE POLICY "Admins can update their hospital"
  ON public.hospitals FOR UPDATE
  TO authenticated, anon
  USING (
    admin_id = auth.uid() OR
    admin_id IS NULL OR
    hospital_email = (auth.jwt() ->> 'email')
  )
  WITH CHECK (true);

-- PROFILES POLICIES
DROP POLICY IF EXISTS "Public can view doctor profiles" ON public.profiles;
CREATE POLICY "Public can view doctor profiles"
  ON public.profiles FOR SELECT
  USING (true);

DROP POLICY IF EXISTS "Authenticated users can create doctor profile" ON public.profiles;
CREATE POLICY "Authenticated users can create doctor profile"
  ON public.profiles FOR INSERT
  TO authenticated, anon
  WITH CHECK (auth.uid() = id OR id IS NOT NULL);

DROP POLICY IF EXISTS "Doctors can update their own profile" ON public.profiles;
CREATE POLICY "Doctors can update their own profile"
  ON public.profiles FOR UPDATE
  TO authenticated, anon
  USING (
    auth.uid() = id OR
    id IS NOT NULL
  )
  WITH CHECK (true);

-- PATIENTS POLICIES
DROP POLICY IF EXISTS "Public can view patients" ON public.patients;
CREATE POLICY "Public can view patients"
  ON public.patients FOR SELECT
  USING (true);

DROP POLICY IF EXISTS "Patients can manage own record" ON public.patients;
CREATE POLICY "Patients can manage own record"
  ON public.patients FOR ALL
  TO authenticated, anon
  USING (true)
  WITH CHECK (true);

-- TOKENS POLICIES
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
  TO authenticated, anon
  USING (true)
  WITH CHECK (true);

-- HOSPITAL FEEDBACK POLICIES
DROP POLICY IF EXISTS "Anyone can view feedback" ON public.hospital_feedback;
CREATE POLICY "Anyone can view feedback"
  ON public.hospital_feedback FOR SELECT
  USING (true);

DROP POLICY IF EXISTS "Anyone can insert feedback" ON public.hospital_feedback;
CREATE POLICY "Anyone can insert feedback"
  ON public.hospital_feedback FOR INSERT
  TO authenticated, anon
  WITH CHECK (true);

-- ================================================================
-- PERMISSIONS & REALTIME
-- ================================================================

GRANT USAGE ON SCHEMA public TO anon, authenticated;
GRANT ALL ON ALL TABLES IN SCHEMA public TO anon, authenticated;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO anon, authenticated;

-- Enable Realtime replication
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

  IF NOT EXISTS (
    SELECT 1 FROM pg_publication_tables 
    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'patients'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.patients;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_publication_tables 
    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'hospital_feedback'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.hospital_feedback;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_publication_tables 
    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'treatment_cost_estimates'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.treatment_cost_estimates;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_publication_tables 
    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'treatment_cost_history'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.treatment_cost_history;
  END IF;
END $$;
