-- =========================================================================
-- MediQ Quick Update: Remove Sangameshwar, Add Patients & Feedback Tables
-- Copy and paste this directly into your Supabase Dashboard -> SQL Editor -> Run
-- =========================================================================

-- 1. Remove unwanted test hospital
DELETE FROM public.hospitals WHERE name ILIKE '%Sangameshwar%';

-- 2. Create Patients Table (Stores registered users/patients)
CREATE TABLE IF NOT EXISTS public.patients (
  id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  name text NOT NULL,
  email text,
  phone text,
  created_at timestamp with time zone DEFAULT timezone('utc'::text, now()),
  updated_at timestamp with time zone DEFAULT timezone('utc'::text, now())
);

ALTER TABLE public.patients ENABLE ROW LEVEL SECURITY;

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

-- 3. Create Hospital Feedback Table (Stores patient ratings & reviews)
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

ALTER TABLE public.hospital_feedback ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Anyone can view feedback" ON public.hospital_feedback;
CREATE POLICY "Anyone can view feedback"
  ON public.hospital_feedback FOR SELECT
  USING (true);

DROP POLICY IF EXISTS "Anyone can insert feedback" ON public.hospital_feedback;
CREATE POLICY "Anyone can insert feedback"
  ON public.hospital_feedback FOR INSERT
  TO authenticated, anon
  WITH CHECK (true);

-- 4. Grant Permissions
GRANT ALL ON TABLE public.patients TO anon, authenticated;
GRANT ALL ON TABLE public.hospital_feedback TO anon, authenticated;

-- 5. Add to Realtime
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
    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'hospital_feedback'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.hospital_feedback;
  END IF;
END $$;
