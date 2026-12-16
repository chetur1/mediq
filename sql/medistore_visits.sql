-- ================================================================
-- MediQ: MediStore (Online Pharmacy Redirect) Visit Log Table
-- ================================================================

CREATE TABLE IF NOT EXISTS public.medistore_visits (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  patient_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  store_name text NOT NULL DEFAULT 'Apollo Pharmacy',
  store_url text NOT NULL DEFAULT 'https://www.apollopharmacy.in/',
  visited_at timestamp with time zone NOT NULL DEFAULT timezone('utc'::text, now())
);

ALTER TABLE public.medistore_visits ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Patients can log own medistore visits" ON public.medistore_visits;
CREATE POLICY "Patients can log own medistore visits"
  ON public.medistore_visits FOR INSERT
  TO authenticated
  WITH CHECK (patient_id = auth.uid());

DROP POLICY IF EXISTS "Patients can view own medistore visits" ON public.medistore_visits;
CREATE POLICY "Patients can view own medistore visits"
  ON public.medistore_visits FOR SELECT
  TO authenticated
  USING (patient_id = auth.uid());

GRANT SELECT, INSERT ON TABLE public.medistore_visits TO authenticated;
