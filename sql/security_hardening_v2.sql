-- ============================================================================
-- MediQ Security Hardening V2 (Incremental, Non-Destructive, Idempotent)
-- Addresses Final Security Review Findings:
--   1. Doctor token field-level immutability & strict status transition FSM
--   2. Strict hospital admin authorization (explicit admin_id = auth.uid() only)
--   3. Feedback privacy (anonymised public view + owner/admin-only table SELECT)
--   4. Storage security (private doctor-certificates bucket, MIME/size checks)
--   5. Join-code brute-force rate limiting + strict SECURITY DEFINER grants
-- ============================================================================

-- 1. STRICT HOSPITAL ADMIN AUTHORIZATION (Remove email-only matching)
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
      AND h.admin_id IS NOT NULL
      AND h.admin_id = auth.uid()
  );
$$;

DROP POLICY IF EXISTS "Hospital members can view own hospital" ON public.hospitals;
CREATE POLICY "Hospital members can view own hospital"
  ON public.hospitals FOR SELECT
  TO authenticated
  USING (
    admin_id = auth.uid()
    OR public.is_doctor_in_hospital(id)
  );

-- 2. DOCTOR TOKEN PERMISSIONS: FIELD-LEVEL LOCKING + STATUS TRANSITION FSM
CREATE OR REPLACE FUNCTION public.protect_token_immutable_fields()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_is_admin boolean := false;
BEGIN
  -- Always block modification of ownership, identity, PII, and numbering fields
  IF NEW.doctor_id IS DISTINCT FROM OLD.doctor_id
     OR NEW.patient_id IS DISTINCT FROM OLD.patient_id
     OR NEW.num IS DISTINCT FROM OLD.num
     OR NEW.service_date IS DISTINCT FROM OLD.service_date
     OR NEW.created_at IS DISTINCT FROM OLD.created_at
     OR NEW.patient_name IS DISTINCT FROM OLD.patient_name
     OR NEW.patient_age IS DISTINCT FROM OLD.patient_age
     OR NEW.patient_phone IS DISTINCT FROM OLD.patient_phone
     OR NEW.patient_email IS DISTINCT FROM OLD.patient_email THEN
    RAISE EXCEPTION 'Forbidden: Protected token ownership, patient PII, and numbering fields cannot be modified.';
  END IF;

  -- Enforce strict token status transition state machine
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    IF NEW.status NOT IN ('pending', 'waiting', 'active', 'completed', 'cancelled') THEN
      RAISE EXCEPTION 'Invalid token status: %.', NEW.status;
    END IF;

    -- Terminal states cannot transition to any other state
    IF OLD.status IN ('completed', 'cancelled') THEN
      RAISE EXCEPTION 'Invalid status transition: cannot change terminal status % to %.', OLD.status, NEW.status;
    END IF;

    -- Check if caller is hospital admin for this doctor's hospital
    SELECT EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE p.id = OLD.doctor_id AND public.is_hospital_admin(p.hospital_id)
    ) INTO v_is_admin;

    -- Doctor-initiated transitions (when caller is assigned doctor and not admin)
    IF v_uid IS NOT NULL AND OLD.doctor_id = v_uid AND NOT v_is_admin THEN
      IF OLD.status IN ('pending', 'waiting') AND NEW.status NOT IN ('active', 'waiting') THEN
        RAISE EXCEPTION 'Invalid status transition for doctor: % -> % is not permitted.', OLD.status, NEW.status;
      END IF;
      IF OLD.status = 'active' AND NEW.status <> 'completed' THEN
        RAISE EXCEPTION 'Invalid status transition for doctor: active -> % is not permitted.', NEW.status;
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_protect_token_fields ON public.tokens;
CREATE TRIGGER trg_protect_token_fields
  BEFORE UPDATE ON public.tokens
  FOR EACH ROW EXECUTE FUNCTION public.protect_token_immutable_fields();

-- 3. FEEDBACK PRIVACY (Anonymise public view; restrict raw table to author or hospital admin)
DROP VIEW IF EXISTS public.public_hospital_feedback;
CREATE VIEW public.public_hospital_feedback AS
SELECT
  id,
  hospital_id,
  rating,
  category,
  feedback_text,
  created_at
FROM public.hospital_feedback;

GRANT SELECT ON public.public_hospital_feedback TO anon, authenticated;

DROP POLICY IF EXISTS "Authenticated users view feedback" ON public.hospital_feedback;
DROP POLICY IF EXISTS "Authorized users view private feedback" ON public.hospital_feedback;
CREATE POLICY "Authorized users view private feedback"
  ON public.hospital_feedback FOR SELECT
  TO authenticated
  USING (
    patient_id = auth.uid()
    OR public.is_hospital_admin(hospital_id)
  );

-- 4. JOIN-CODE VERIFICATION ABUSE PROTECTION (Rate Limiting + Auth Check)
CREATE TABLE IF NOT EXISTS public.join_code_attempts (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  failed_count integer NOT NULL DEFAULT 0,
  window_start timestamp with time zone NOT NULL DEFAULT timezone('utc'::text, now())
);

ALTER TABLE public.join_code_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.join_code_attempts FROM anon, authenticated, PUBLIC;

CREATE OR REPLACE FUNCTION public.verify_hospital_join_code(p_join_code text)
RETURNS TABLE(id uuid, name text, city text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_code text := UPPER(BTRIM(COALESCE(p_join_code, '')));
  v_attempt public.join_code_attempts%ROWTYPE;
  v_now timestamp with time zone := timezone('utc'::text, now());
  v_hosp_id uuid;
  v_hosp_name text;
  v_hosp_city text;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Authentication required.';
  END IF;

  IF LENGTH(v_code) < 6 OR LENGTH(v_code) > 32 THEN
    RAISE EXCEPTION 'Invalid join code format.';
  END IF;

  SELECT * INTO v_attempt FROM public.join_code_attempts WHERE user_id = v_uid FOR UPDATE;
  IF FOUND THEN
    IF v_attempt.window_start > (v_now - interval '15 minutes') AND v_attempt.failed_count >= 10 THEN
      RAISE EXCEPTION 'Rate limit exceeded: Too many invalid join code attempts. Please try again in 15 minutes.';
    ELSIF v_attempt.window_start <= (v_now - interval '15 minutes') THEN
      UPDATE public.join_code_attempts SET failed_count = 0, window_start = v_now WHERE user_id = v_uid;
    END IF;
  END IF;

  SELECT h.id, h.name, h.city
  INTO v_hosp_id, v_hosp_name, v_hosp_city
  FROM public.hospitals h
  WHERE UPPER(BTRIM(h.join_code)) = v_code
  LIMIT 1;

  IF v_hosp_id IS NULL THEN
    INSERT INTO public.join_code_attempts (user_id, failed_count, window_start)
    VALUES (v_uid, 1, v_now)
    ON CONFLICT (user_id) DO UPDATE SET
      failed_count = CASE
        WHEN join_code_attempts.window_start <= (v_now - interval '15 minutes') THEN 1
        ELSE join_code_attempts.failed_count + 1
      END,
      window_start = CASE
        WHEN join_code_attempts.window_start <= (v_now - interval '15 minutes') THEN v_now
        ELSE join_code_attempts.window_start
      END;
    RETURN;
  END IF;

  -- Reset failed attempts on valid match
  DELETE FROM public.join_code_attempts WHERE user_id = v_uid;

  id := v_hosp_id;
  name := v_hosp_name;
  city := v_hosp_city;
  RETURN NEXT;
END;
$$;

-- 5. STORAGE SECURITY (Private doctor-certificates bucket + file type/size/owner/delete controls)
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'doctor-certificates',
  'doctor-certificates',
  false,
  5242880,
  ARRAY['image/jpeg', 'image/png', 'image/webp', 'application/pdf']
)
ON CONFLICT (id) DO UPDATE SET
  public = false,
  file_size_limit = 5242880,
  allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp', 'application/pdf'];

UPDATE storage.buckets
SET file_size_limit = 5242880,
    allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp']
WHERE id IN ('hospital-images', 'profiles');

DROP POLICY IF EXISTS "Public Storage Select" ON storage.objects;
DROP POLICY IF EXISTS "Authenticated Storage Insert" ON storage.objects;
DROP POLICY IF EXISTS "Authenticated Storage Update" ON storage.objects;
DROP POLICY IF EXISTS "Public Display Buckets Select" ON storage.objects;
DROP POLICY IF EXISTS "Private Certificates Select" ON storage.objects;
DROP POLICY IF EXISTS "Validated Storage Insert" ON storage.objects;
DROP POLICY IF EXISTS "Owner Storage Update" ON storage.objects;
DROP POLICY IF EXISTS "Owner Storage Delete" ON storage.objects;

-- Public read only for non-sensitive display images
CREATE POLICY "Public Display Buckets Select"
  ON storage.objects FOR SELECT
  TO public
  USING (bucket_id IN ('hospital-images', 'profiles'));

-- Private read for doctor certificates: only uploading doctor or their hospital's verified admin
CREATE POLICY "Private Certificates Select"
  ON storage.objects FOR SELECT
  TO authenticated
  USING (
    bucket_id = 'doctor-certificates'
    AND (
      owner = auth.uid()
      OR EXISTS (
        SELECT 1 FROM public.profiles p
        WHERE p.id = owner AND public.is_hospital_admin(p.hospital_id)
      )
    )
  );

-- Validated upload (owner must match auth.uid(), valid extension, <= 5MB)
CREATE POLICY "Validated Storage Insert"
  ON storage.objects FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id IN ('hospital-images', 'profiles', 'doctor-certificates')
    AND owner = auth.uid()
    AND name ~* '\.(jpe?g|png|webp|pdf)$'
    AND COALESCE((metadata->>'size')::bigint, 0) <= 5242880
  );

CREATE POLICY "Owner Storage Update"
  ON storage.objects FOR UPDATE
  TO authenticated
  USING (owner = auth.uid())
  WITH CHECK (
    owner = auth.uid()
    AND name ~* '\.(jpe?g|png|webp|pdf)$'
  );

CREATE POLICY "Owner Storage Delete"
  ON storage.objects FOR DELETE
  TO authenticated
  USING (owner = auth.uid());

-- 6. LOCK DOWN SECURITY DEFINER FUNCTION GRANTS
REVOKE ALL ON FUNCTION public.is_hospital_admin(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_doctor_in_hospital(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.verify_hospital_join_code(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.book_token_atomic(uuid, text, integer, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.cancel_my_token(bigint) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.review_doctor_application(uuid, text, text) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.is_hospital_admin(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_doctor_in_hospital(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.verify_hospital_join_code(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.book_token_atomic(uuid, text, integer, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_my_token(bigint) TO authenticated;
GRANT EXECUTE ON FUNCTION public.review_doctor_application(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_hospital_queue_stats(uuid) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
