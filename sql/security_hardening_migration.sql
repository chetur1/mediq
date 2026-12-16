-- ============================================================================
-- MediQ Security Hardening Migration (Idempotent & Non-Destructive)
-- Target: Supabase PostgreSQL (public schema & storage.objects)
-- Preserves all existing patient, doctor, hospital, and token records.
-- ============================================================================

-- 1. ADD MISSING COLUMNS SAFELY (Non-destructive)
ALTER TABLE public.tokens
  ADD COLUMN IF NOT EXISTS service_date date DEFAULT (timezone('Asia/Kolkata', now()))::date,
  ADD COLUMN IF NOT EXISTS patient_email text;

-- Backfill service_date from created_at for existing tokens
UPDATE public.tokens
SET service_date = (timezone('Asia/Kolkata', COALESCE(created_at, now())))::date
WHERE service_date IS NULL;

-- Backfill patient_email ONLY where patient_phone contains '@' (never overwrite phones)
UPDATE public.tokens
SET patient_email = patient_phone
WHERE patient_email IS NULL
  AND patient_phone IS NOT NULL
  AND patient_phone LIKE '%@%';

-- Enforce non-null service_date & unique constraint per doctor, service_date, num
ALTER TABLE public.tokens
  ALTER COLUMN service_date SET NOT NULL;

-- Non-destructive deduplication: preserve all existing token rows,
-- re-sequencing `num` ONLY within (doctor_id, service_date) groups that have duplicates.
WITH dup_groups AS (
  SELECT DISTINCT doctor_id, service_date
  FROM public.tokens
  GROUP BY doctor_id, service_date, num
  HAVING COUNT(*) > 1
),
resequenced AS (
  SELECT
    t.id,
    ROW_NUMBER() OVER (PARTITION BY t.doctor_id, t.service_date ORDER BY t.created_at ASC, t.id ASC) AS new_num
  FROM public.tokens t
  INNER JOIN dup_groups dg
    ON dg.doctor_id = t.doctor_id AND dg.service_date = t.service_date
)
UPDATE public.tokens t
SET num = r.new_num
FROM resequenced r
WHERE t.id = r.id
  AND t.num IS DISTINCT FROM r.new_num;

CREATE UNIQUE INDEX IF NOT EXISTS uq_tokens_doctor_date_num
  ON public.tokens(doctor_id, service_date, num);

CREATE INDEX IF NOT EXISTS idx_tokens_patient_id ON public.tokens(patient_id);
CREATE INDEX IF NOT EXISTS idx_tokens_doctor_date ON public.tokens(doctor_id, service_date);
CREATE INDEX IF NOT EXISTS idx_tokens_patient_email ON public.tokens(patient_email);

-- 2. HELPER FUNCTIONS FOR HOSPITAL ISOLATION (Explicit search_path)
CREATE OR REPLACE FUNCTION public.is_hospital_admin(p_hospital_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.hospitals h
    WHERE h.id = p_hospital_id
      AND (
        h.admin_id = auth.uid()
        OR (
          COALESCE(auth.jwt() ->> 'email', '') <> ''
          AND LOWER(COALESCE(h.hospital_email, '')) = LOWER(auth.jwt() ->> 'email')
        )
      )
  );
$$;

CREATE OR REPLACE FUNCTION public.is_doctor_in_hospital(p_hospital_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE p.id = auth.uid()
      AND p.hospital_id = p_hospital_id
      AND p.status = 'approved'
  );
$$;

-- Harden auth.users -> public.patients sync trigger function
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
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
$$;

-- 3. PUBLIC ANONYMISED VIEWS (Prevent leaking join_code, certificate_url, emails)
CREATE OR REPLACE VIEW public.public_hospitals AS
SELECT
  id, name, address, created_at, photo_url, description, specialty,
  staff_count, onboarding_complete, tagline, established_year, total_beds,
  patients_per_year, hospital_type, phone, emergency_phone, city, state,
  pin_code, google_maps_location, services, about_image, infra_image,
  equipment_image, exterior_image, equipment_list, gallery_images
FROM public.hospitals;

CREATE OR REPLACE VIEW public.public_doctors AS
SELECT
  id, name, specialization, experience, diseases, description,
  photo_url, hospital_id, category, room_number, qualification
FROM public.profiles
WHERE status = 'approved';

CREATE OR REPLACE VIEW public.public_hospital_feedback AS
SELECT
  id, hospital_id, patient_name, rating, category, feedback_text, created_at
FROM public.hospital_feedback;

-- 4. SECURE RPCs (Advisory-Locked Token Booking, Join Code Check, Doctor Review, Public Queue)

-- 4A. Verify hospital join code without exposing all join codes via SELECT
CREATE OR REPLACE FUNCTION public.verify_hospital_join_code(p_join_code text)
RETURNS TABLE(id uuid, name text, city text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT h.id, h.name, h.city
  FROM public.hospitals h
  WHERE UPPER(BTRIM(h.join_code)) = UPPER(BTRIM(COALESCE(p_join_code, '')))
  LIMIT 1;
$$;

-- 4B. Anonymised public queue summary (zero patient PII)
CREATE OR REPLACE FUNCTION public.get_hospital_queue_stats(p_hospital_id uuid)
RETURNS TABLE(doctor_id uuid, serving_num integer, waiting_count bigint, total_today bigint)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    p.id AS doctor_id,
    COALESCE(MAX(CASE WHEN t.status = 'active' THEN t.num END), 0) AS serving_num,
    COUNT(CASE WHEN t.status IN ('pending', 'waiting') THEN 1 END) AS waiting_count,
    COUNT(t.id) AS total_today
  FROM public.profiles p
  LEFT JOIN public.tokens t
    ON t.doctor_id = p.id
   AND t.service_date = (timezone('Asia/Kolkata', now()))::date
  WHERE p.hospital_id = p_hospital_id
    AND p.status = 'approved'
  GROUP BY p.id;
$$;

-- 4C. Transaction-safe, advisory-locked token allocation
CREATE OR REPLACE FUNCTION public.book_token_atomic(
  p_doctor_id uuid,
  p_patient_name text,
  p_patient_age integer,
  p_patient_email text
)
RETURNS public.tokens
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_doc public.profiles%ROWTYPE;
  v_service_date date := (timezone('Asia/Kolkata', now()))::date;
  v_clean_name text := NULLIF(BTRIM(COALESCE(p_patient_name, '')), '');
  v_clean_email text := LOWER(NULLIF(BTRIM(COALESCE(p_patient_email, '')), ''));
  v_next_num integer;
  v_existing_count integer;
  v_result public.tokens%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Authentication required to book a token.';
  END IF;

  IF v_clean_name IS NULL OR LENGTH(v_clean_name) > 120 THEN
    RAISE EXCEPTION 'Invalid patient name.';
  END IF;

  IF p_patient_age IS NULL OR p_patient_age < 1 OR p_patient_age > 120 THEN
    RAISE EXCEPTION 'Invalid patient age: must be between 1 and 120.';
  END IF;

  IF v_clean_email IS NULL OR v_clean_email !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' THEN
    RAISE EXCEPTION 'Invalid email address.';
  END IF;

  SELECT * INTO v_doc
  FROM public.profiles
  WHERE id = p_doctor_id AND status = 'approved';

  IF NOT FOUND OR v_doc.hospital_id IS NULL THEN
    RAISE EXCEPTION 'Invalid doctor selection: Doctor is not approved or unavailable.';
  END IF;

  -- Transaction-level advisory lock scoped to (doctor_id, service_date)
  PERFORM pg_advisory_xact_lock(hashtext(p_doctor_id::text || ':' || v_service_date::text));

  -- Prevent duplicate active booking for same patient & doctor on same day
  SELECT COUNT(*) INTO v_existing_count
  FROM public.tokens
  WHERE doctor_id = p_doctor_id
    AND patient_id = v_uid
    AND service_date = v_service_date
    AND status IN ('pending', 'waiting', 'active');

  IF v_existing_count > 0 THEN
    RAISE EXCEPTION 'Duplicate Booking: You already have an active token with this doctor today.';
  END IF;

  SELECT COALESCE(MAX(num), 0) + 1
  INTO v_next_num
  FROM public.tokens
  WHERE doctor_id = p_doctor_id
    AND service_date = v_service_date;

  INSERT INTO public.tokens (
    doctor_id,
    patient_id,
    patient_name,
    patient_age,
    patient_phone,
    patient_email,
    num,
    status,
    service_date,
    created_at
  )
  VALUES (
    p_doctor_id,
    v_uid,
    v_clean_name,
    p_patient_age,
    v_clean_email,
    v_clean_email,
    v_next_num,
    'pending',
    v_service_date,
    timezone('utc'::text, now())
  )
  RETURNING * INTO v_result;

  RETURN v_result;
END;
$$;

-- 4D. Patient cancels only their own eligible token
CREATE OR REPLACE FUNCTION public.cancel_my_token(p_token_id bigint)
RETURNS public.tokens
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_tok public.tokens%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Authentication required.';
  END IF;

  SELECT * INTO v_tok
  FROM public.tokens
  WHERE id = p_token_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Token not found.';
  END IF;

  IF v_tok.patient_id <> v_uid THEN
    RAISE EXCEPTION 'Unauthorized: You can only cancel your own token.';
  END IF;

  IF v_tok.status NOT IN ('pending', 'waiting') THEN
    RAISE EXCEPTION 'Cannot cancel token with status %.', v_tok.status;
  END IF;

  UPDATE public.tokens
  SET status = 'cancelled'
  WHERE id = p_token_id
  RETURNING * INTO v_tok;

  RETURN v_tok;
END;
$$;

-- 4E. Hospital Admin approves or rejects a doctor belonging to their hospital
CREATE OR REPLACE FUNCTION public.review_doctor_application(
  p_doctor_id uuid,
  p_decision text,
  p_reason text DEFAULT NULL
)
RETURNS public.profiles
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_doc public.profiles%ROWTYPE;
  v_decision text := LOWER(BTRIM(COALESCE(p_decision, '')));
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Authentication required.';
  END IF;

  IF v_decision NOT IN ('approved', 'rejected') THEN
    RAISE EXCEPTION 'Invalid decision: must be approved or rejected.';
  END IF;

  SELECT * INTO v_doc
  FROM public.profiles
  WHERE id = p_doctor_id
  FOR UPDATE;

  IF NOT FOUND OR v_doc.hospital_id IS NULL THEN
    RAISE EXCEPTION 'Doctor application not found.';
  END IF;

  IF NOT public.is_hospital_admin(v_doc.hospital_id) THEN
    RAISE EXCEPTION 'Unauthorized: Only the assigned hospital administrator can review this application.';
  END IF;

  UPDATE public.profiles
  SET
    status = v_decision,
    onboarding_complete = (v_decision = 'approved'),
    rejection_reason = CASE WHEN v_decision = 'rejected' THEN NULLIF(BTRIM(COALESCE(p_reason, '')), '') ELSE NULL END,
    updated_at = timezone('utc'::text, now())
  WHERE id = p_doctor_id
  RETURNING * INTO v_doc;

  RETURN v_doc;
END;
$$;

-- 5. TRIGGERS TO PREVENT PRIVILEGE ESCALATION ON DIRECT UPDATES
CREATE OR REPLACE FUNCTION public.protect_profile_privileged_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- Allow trusted SECURITY DEFINER RPCs (where current_user is postgres/owner) or hospital admin
  IF auth.uid() IS NOT NULL AND NOT public.is_hospital_admin(COALESCE(OLD.hospital_id, NEW.hospital_id)) THEN
    -- Doctor updating own profile cannot self-approve or alter onboarding_complete
    IF OLD.status = 'approved' AND NEW.status <> 'approved' THEN
      NULL;
    ELSIF NEW.status IS DISTINCT FROM OLD.status AND NEW.status <> 'pending' THEN
      RAISE EXCEPTION 'Unauthorized: Only your hospital administrator can change approval status.';
    END IF;
    IF NEW.onboarding_complete IS DISTINCT FROM OLD.onboarding_complete AND NEW.onboarding_complete = true THEN
      RAISE EXCEPTION 'Unauthorized: Only your hospital administrator can mark onboarding complete.';
    END IF;
    IF OLD.hospital_id IS NOT NULL AND NEW.hospital_id IS DISTINCT FROM OLD.hospital_id AND OLD.status = 'approved' THEN
      RAISE EXCEPTION 'Unauthorized: Cannot reassign hospital after approval without admin action.';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_protect_profile_fields ON public.profiles;
CREATE TRIGGER trg_protect_profile_fields
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.protect_profile_privileged_fields();

CREATE OR REPLACE FUNCTION public.protect_token_immutable_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.doctor_id IS DISTINCT FROM OLD.doctor_id
     OR NEW.patient_id IS DISTINCT FROM OLD.patient_id
     OR NEW.num IS DISTINCT FROM OLD.num
     OR NEW.service_date IS DISTINCT FROM OLD.service_date THEN
    RAISE EXCEPTION 'Forbidden: Protected token ownership and numbering fields cannot be modified.';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_protect_token_fields ON public.tokens;
CREATE TRIGGER trg_protect_token_fields
  BEFORE UPDATE ON public.tokens
  FOR EACH ROW EXECUTE FUNCTION public.protect_token_immutable_fields();

-- 6. STRICT ROW LEVEL SECURITY POLICIES (Remove all permissive USING(true)/WITH CHECK(true) on sensitive tables)

-- 6A. PATIENTS
ALTER TABLE public.patients ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Public can view patients" ON public.patients;
DROP POLICY IF EXISTS "Patients can manage own record" ON public.patients;
DROP POLICY IF EXISTS "Users can insert their own record" ON public.patients;
DROP POLICY IF EXISTS "Users can update their own record" ON public.patients;
DROP POLICY IF EXISTS "Patients view own record" ON public.patients;
DROP POLICY IF EXISTS "Patients insert own record" ON public.patients;
DROP POLICY IF EXISTS "Patients update own record" ON public.patients;

CREATE POLICY "Patients view own record"
  ON public.patients FOR SELECT
  TO authenticated
  USING (id = auth.uid());

CREATE POLICY "Patients insert own record"
  ON public.patients FOR INSERT
  TO authenticated
  WITH CHECK (id = auth.uid());

CREATE POLICY "Patients update own record"
  ON public.patients FOR UPDATE
  TO authenticated
  USING (id = auth.uid())
  WITH CHECK (id = auth.uid());

-- 6B. HOSPITALS
ALTER TABLE public.hospitals ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Public can view hospitals" ON public.hospitals;
DROP POLICY IF EXISTS "Authenticated users can create hospital" ON public.hospitals;
DROP POLICY IF EXISTS "Anon users can create hospital" ON public.hospitals;
DROP POLICY IF EXISTS "Anyone can create hospital" ON public.hospitals;
DROP POLICY IF EXISTS "Admins can update their hospital" ON public.hospitals;
DROP POLICY IF EXISTS "Hospital members can view own hospital" ON public.hospitals;

CREATE POLICY "Hospital members can view own hospital"
  ON public.hospitals FOR SELECT
  TO authenticated
  USING (
    admin_id = auth.uid()
    OR (
      COALESCE(auth.jwt() ->> 'email', '') <> ''
      AND LOWER(COALESCE(hospital_email, '')) = LOWER(auth.jwt() ->> 'email')
    )
    OR public.is_doctor_in_hospital(id)
  );

CREATE POLICY "Authenticated users can create hospital"
  ON public.hospitals FOR INSERT
  TO authenticated
  WITH CHECK (admin_id = auth.uid());

CREATE POLICY "Admins can update their hospital"
  ON public.hospitals FOR UPDATE
  TO authenticated
  USING (public.is_hospital_admin(id))
  WITH CHECK (public.is_hospital_admin(id));

-- 6C. PROFILES (Doctors)
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Public can view doctor profiles" ON public.profiles;
DROP POLICY IF EXISTS "Authenticated users can create doctor profile" ON public.profiles;
DROP POLICY IF EXISTS "Anon users can create doctor profile" ON public.profiles;
DROP POLICY IF EXISTS "Anyone can create doctor profile" ON public.profiles;
DROP POLICY IF EXISTS "Anyone can insert doctor profile" ON public.profiles;
DROP POLICY IF EXISTS "Doctors can update their own profile" ON public.profiles;
DROP POLICY IF EXISTS "Doctors and Admins can update profile" ON public.profiles;
DROP POLICY IF EXISTS "Doctors and hospital admins view profiles" ON public.profiles;
DROP POLICY IF EXISTS "Doctors insert own pending profile" ON public.profiles;
DROP POLICY IF EXISTS "Doctors update own profile" ON public.profiles;

CREATE POLICY "Doctors and hospital admins view profiles"
  ON public.profiles FOR SELECT
  TO authenticated
  USING (
    id = auth.uid()
    OR public.is_hospital_admin(hospital_id)
  );

CREATE POLICY "Doctors insert own pending profile"
  ON public.profiles FOR INSERT
  TO authenticated
  WITH CHECK (
    id = auth.uid()
    AND COALESCE(status, 'pending') = 'pending'
    AND COALESCE(onboarding_complete, false) = false
  );

CREATE POLICY "Doctors update own profile"
  ON public.profiles FOR UPDATE
  TO authenticated
  USING (id = auth.uid())
  WITH CHECK (id = auth.uid());

-- 6D. TOKENS
ALTER TABLE public.tokens ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Public can view tokens" ON public.tokens;
DROP POLICY IF EXISTS "Anyone can insert tokens" ON public.tokens;
DROP POLICY IF EXISTS "Doctors and patients can update tokens" ON public.tokens;
DROP POLICY IF EXISTS "Authorized participants view tokens" ON public.tokens;
DROP POLICY IF EXISTS "Block direct token inserts" ON public.tokens;
DROP POLICY IF EXISTS "Doctors and admins update tokens" ON public.tokens;

CREATE POLICY "Authorized participants view tokens"
  ON public.tokens FOR SELECT
  TO authenticated
  USING (
    patient_id = auth.uid()
    OR doctor_id = auth.uid()
    OR EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE p.id = doctor_id AND public.is_hospital_admin(p.hospital_id)
    )
  );

-- Enforce atomic RPC booking (book_token_atomic)
CREATE POLICY "Block direct token inserts"
  ON public.tokens FOR INSERT
  TO authenticated, anon
  WITH CHECK (false);

CREATE POLICY "Doctors and admins update tokens"
  ON public.tokens FOR UPDATE
  TO authenticated
  USING (
    doctor_id = auth.uid()
    OR EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE p.id = doctor_id AND public.is_hospital_admin(p.hospital_id)
    )
  )
  WITH CHECK (
    doctor_id = auth.uid()
    OR EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE p.id = doctor_id AND public.is_hospital_admin(p.hospital_id)
    )
  );

-- 6E. HOSPITAL FEEDBACK
ALTER TABLE public.hospital_feedback ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Anyone can view feedback" ON public.hospital_feedback;
DROP POLICY IF EXISTS "Anyone can insert feedback" ON public.hospital_feedback;
DROP POLICY IF EXISTS "Authenticated users view feedback" ON public.hospital_feedback;
DROP POLICY IF EXISTS "Authenticated patients insert own feedback" ON public.hospital_feedback;

CREATE POLICY "Authenticated users view feedback"
  ON public.hospital_feedback FOR SELECT
  TO authenticated
  USING (true);

CREATE POLICY "Authenticated patients insert own feedback"
  ON public.hospital_feedback FOR INSERT
  TO authenticated
  WITH CHECK (patient_id = auth.uid());

-- 6F. STORAGE OBJECT POLICIES (Prevent anonymous overwrite/upload)
DROP POLICY IF EXISTS "Public Storage Select" ON storage.objects;
DROP POLICY IF EXISTS "Public Storage Insert" ON storage.objects;
DROP POLICY IF EXISTS "Public Storage Update" ON storage.objects;

CREATE POLICY "Public Storage Select"
  ON storage.objects FOR SELECT
  TO public
  USING (bucket_id IN ('hospital-images', 'profiles'));

CREATE POLICY "Authenticated Storage Insert"
  ON storage.objects FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id IN ('hospital-images', 'profiles')
    AND owner = auth.uid()
  );

CREATE POLICY "Authenticated Storage Update"
  ON storage.objects FOR UPDATE
  TO authenticated
  USING (owner = auth.uid())
  WITH CHECK (owner = auth.uid());

-- 7. LEAST-PRIVILEGE GRANTS
REVOKE ALL ON TABLE public.patients FROM anon;
REVOKE ALL ON TABLE public.tokens FROM anon;
REVOKE ALL ON TABLE public.profiles FROM anon;
REVOKE ALL ON TABLE public.hospitals FROM anon;
REVOKE ALL ON TABLE public.hospital_feedback FROM anon;
REVOKE ALL ON TABLE public.treatment_cost_estimates FROM anon;
REVOKE ALL ON TABLE public.treatment_cost_history FROM anon;
REVOKE ALL ON TABLE public.medistore_visits FROM anon;

GRANT SELECT ON public.public_hospitals TO anon, authenticated;
GRANT SELECT ON public.public_doctors TO anon, authenticated;
GRANT SELECT ON public.public_hospital_feedback TO anon, authenticated;

GRANT SELECT, INSERT, UPDATE ON public.patients TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.hospitals TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.profiles TO authenticated;
GRANT SELECT, UPDATE ON public.tokens TO authenticated;
GRANT SELECT, INSERT ON public.hospital_feedback TO authenticated;
GRANT SELECT ON public.treatment_cost_estimates TO authenticated;
GRANT SELECT ON public.treatment_cost_history TO authenticated;
GRANT SELECT, INSERT ON public.medistore_visits TO authenticated;

REVOKE ALL ON FUNCTION public.book_token_atomic(uuid, text, integer, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.cancel_my_token(bigint) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.review_doctor_application(uuid, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.verify_hospital_join_code(text) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.book_token_atomic(uuid, text, integer, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_my_token(bigint) TO authenticated;
GRANT EXECUTE ON FUNCTION public.review_doctor_application(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.verify_hospital_join_code(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_hospital_queue_stats(uuid) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
