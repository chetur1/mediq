-- ================================================================
-- MediQ: Doctor-Assigned Treatment Cost & Patient Approval System
-- Run this script in your Supabase Dashboard -> SQL Editor
-- ================================================================

-- 1. TREATMENT COST ESTIMATES TABLE (Latest active estimate per token)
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

CREATE INDEX IF NOT EXISTS idx_tce_doctor_id ON public.treatment_cost_estimates(doctor_id);
CREATE INDEX IF NOT EXISTS idx_tce_patient_id ON public.treatment_cost_estimates(patient_id);
CREATE INDEX IF NOT EXISTS idx_tce_hospital_id ON public.treatment_cost_estimates(hospital_id);
CREATE INDEX IF NOT EXISTS idx_tce_token_id ON public.treatment_cost_estimates(token_id);

-- 2. TREATMENT COST HISTORY TABLE (Immutable audit log of all estimates & decisions)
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

CREATE INDEX IF NOT EXISTS idx_tch_estimate_id ON public.treatment_cost_history(estimate_id);
CREATE INDEX IF NOT EXISTS idx_tch_token_id ON public.treatment_cost_history(token_id);

-- 3. ROW LEVEL SECURITY (RLS) POLICIES
ALTER TABLE public.treatment_cost_estimates ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.treatment_cost_history ENABLE ROW LEVEL SECURITY;

-- Only the assigned doctor, assigned patient, or hospital admin can view estimates
DROP POLICY IF EXISTS "Participants can view treatment cost estimates" ON public.treatment_cost_estimates;
CREATE POLICY "Participants can view treatment cost estimates"
  ON public.treatment_cost_estimates FOR SELECT
  TO authenticated
  USING (
    doctor_id = auth.uid()
    OR patient_id = auth.uid()
    OR EXISTS (
      SELECT 1 FROM public.tokens t
      WHERE t.id = token_id
        AND (t.patient_id = auth.uid() OR LOWER(t.patient_phone) = LOWER(auth.jwt() ->> 'email'))
    )
    OR EXISTS (
      SELECT 1 FROM public.hospitals h
      WHERE h.id = hospital_id AND h.admin_id = auth.uid()
    )
  );

-- Block direct client INSERT/UPDATE/DELETE; enforce verified RPCs
DROP POLICY IF EXISTS "Block direct writes to treatment cost estimates" ON public.treatment_cost_estimates;
CREATE POLICY "Block direct writes to treatment cost estimates"
  ON public.treatment_cost_estimates FOR ALL
  TO authenticated, anon
  USING (false)
  WITH CHECK (false);

-- Participants can view history
DROP POLICY IF EXISTS "Participants can view treatment cost history" ON public.treatment_cost_history;
CREATE POLICY "Participants can view treatment cost history"
  ON public.treatment_cost_history FOR SELECT
  TO authenticated
  USING (
    doctor_id = auth.uid()
    OR patient_id = auth.uid()
    OR EXISTS (
      SELECT 1 FROM public.tokens t
      WHERE t.id = token_id
        AND (t.patient_id = auth.uid() OR LOWER(t.patient_phone) = LOWER(auth.jwt() ->> 'email'))
    )
    OR EXISTS (
      SELECT 1 FROM public.hospitals h
      WHERE h.id = hospital_id AND h.admin_id = auth.uid()
    )
  );

DROP POLICY IF EXISTS "Block direct writes to treatment cost history" ON public.treatment_cost_history;
CREATE POLICY "Block direct writes to treatment cost history"
  ON public.treatment_cost_history FOR ALL
  TO authenticated, anon
  USING (false)
  WITH CHECK (false);

-- 4. SECURE BACKEND RPC: ASSIGN OR REVISE TREATMENT COST (Doctor Only)
CREATE OR REPLACE FUNCTION public.assign_treatment_cost(
  p_token_id bigint,
  p_consultation_fee numeric,
  p_estimated_treatment_cost numeric DEFAULT 0,
  p_additional_charges numeric DEFAULT 0,
  p_remarks text DEFAULT NULL
)
RETURNS public.treatment_cost_estimates
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_token public.tokens%ROWTYPE;
  v_doc public.profiles%ROWTYPE;
  v_patient_id uuid;
  v_consult numeric(12,2);
  v_treat numeric(12,2);
  v_add numeric(12,2);
  v_total numeric(12,2);
  v_clean_remarks text;
  v_existing public.treatment_cost_estimates%ROWTYPE;
  v_result public.treatment_cost_estimates%ROWTYPE;
  v_now timestamp with time zone := timezone('utc'::text, now());
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Authentication required.';
  END IF;

  -- Verify doctor profile belongs to authenticated user
  SELECT * INTO v_doc FROM public.profiles WHERE id = v_uid;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unauthorized: Only registered doctors can assign treatment costs.';
  END IF;
  IF v_doc.hospital_id IS NULL THEN
    RAISE EXCEPTION 'Invalid doctor profile: No hospital assigned.';
  END IF;

  -- Verify token exists, is not cancelled, and belongs to this doctor
  SELECT * INTO v_token FROM public.tokens WHERE id = p_token_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invalid booking: Token #% not found.', p_token_id;
  END IF;
  IF v_token.doctor_id <> v_uid THEN
    RAISE EXCEPTION 'Unauthorized: You can only set treatment costs for your own patients.';
  END IF;
  IF v_token.status = 'cancelled' THEN
    RAISE EXCEPTION 'Invalid action: Cannot assign treatment cost to a cancelled token.';
  END IF;

  -- Validate monetary values on the backend
  IF p_consultation_fee IS NULL OR p_consultation_fee < 0 OR p_consultation_fee > 10000000 THEN
    RAISE EXCEPTION 'Invalid consultation fee: Must be between 0 and 10,000,000.';
  END IF;
  IF COALESCE(p_estimated_treatment_cost, 0) < 0 OR COALESCE(p_estimated_treatment_cost, 0) > 10000000 THEN
    RAISE EXCEPTION 'Invalid estimated treatment cost: Must be between 0 and 10,000,000.';
  END IF;
  IF COALESCE(p_additional_charges, 0) < 0 OR COALESCE(p_additional_charges, 0) > 10000000 THEN
    RAISE EXCEPTION 'Invalid additional charges: Must be between 0 and 10,000,000.';
  END IF;

  v_consult := ROUND(p_consultation_fee, 2);
  v_treat := ROUND(COALESCE(p_estimated_treatment_cost, 0), 2);
  v_add := ROUND(COALESCE(p_additional_charges, 0), 2);
  v_total := ROUND(v_consult + v_treat + v_add, 2);
  v_clean_remarks := NULLIF(BTRIM(COALESCE(p_remarks, '')), '');

  -- Resolve patient_id strictly from token / patients table (never from frontend)
  v_patient_id := v_token.patient_id;
  IF v_patient_id IS NULL AND v_token.patient_phone IS NOT NULL THEN
    SELECT id INTO v_patient_id
    FROM public.patients
    WHERE LOWER(email) = LOWER(v_token.patient_phone)
    LIMIT 1;
  END IF;

  -- Check if estimate already exists for this token
  SELECT * INTO v_existing
  FROM public.treatment_cost_estimates
  WHERE token_id = p_token_id
  FOR UPDATE;

  IF NOT FOUND THEN
    INSERT INTO public.treatment_cost_estimates (
      token_id, doctor_id, patient_id, hospital_id,
      consultation_fee, estimated_treatment_cost, additional_charges, total_estimated_amount,
      remarks, status, version, created_at, updated_at, responded_at
    )
    VALUES (
      p_token_id, v_uid, v_patient_id, v_doc.hospital_id,
      v_consult, v_treat, v_add, v_total,
      v_clean_remarks, 'pending', 1, v_now, v_now, NULL
    )
    RETURNING * INTO v_result;

    INSERT INTO public.treatment_cost_history (
      estimate_id, token_id, doctor_id, patient_id, hospital_id,
      version, consultation_fee, estimated_treatment_cost, additional_charges, total_estimated_amount,
      remarks, status, actor_role, actor_id, created_at, responded_at
    )
    VALUES (
      v_result.id, p_token_id, v_uid, v_patient_id, v_doc.hospital_id,
      1, v_consult, v_treat, v_add, v_total,
      v_clean_remarks, 'pending', 'doctor', v_uid, v_now, NULL
    );
  ELSE
    UPDATE public.treatment_cost_estimates
    SET
      patient_id = COALESCE(v_patient_id, patient_id),
      consultation_fee = v_consult,
      estimated_treatment_cost = v_treat,
      additional_charges = v_add,
      total_estimated_amount = v_total,
      remarks = v_clean_remarks,
      status = 'revised',
      version = v_existing.version + 1,
      updated_at = v_now,
      responded_at = NULL
    WHERE id = v_existing.id
    RETURNING * INTO v_result;

    INSERT INTO public.treatment_cost_history (
      estimate_id, token_id, doctor_id, patient_id, hospital_id,
      version, consultation_fee, estimated_treatment_cost, additional_charges, total_estimated_amount,
      remarks, status, actor_role, actor_id, created_at, responded_at
    )
    VALUES (
      v_result.id, p_token_id, v_uid, COALESCE(v_patient_id, v_existing.patient_id), v_doc.hospital_id,
      v_result.version, v_consult, v_treat, v_add, v_total,
      v_clean_remarks, 'revised', 'doctor', v_uid, v_now, NULL
    );
  END IF;

  RETURN v_result;
END;
$$;

-- 5. SECURE BACKEND RPC: PATIENT ACCEPT / REJECT TREATMENT COST (Patient Only)
CREATE OR REPLACE FUNCTION public.respond_to_treatment_cost(
  p_estimate_id uuid,
  p_decision text
)
RETURNS public.treatment_cost_estimates
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_email text := LOWER(COALESCE(auth.jwt() ->> 'email', ''));
  v_est public.treatment_cost_estimates%ROWTYPE;
  v_token public.tokens%ROWTYPE;
  v_result public.treatment_cost_estimates%ROWTYPE;
  v_now timestamp with time zone := timezone('utc'::text, now());
  v_decision text := LOWER(BTRIM(COALESCE(p_decision, '')));
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Unauthorized: Authentication required.';
  END IF;

  IF v_decision NOT IN ('accepted', 'rejected') THEN
    RAISE EXCEPTION 'Invalid decision: Must be accepted or rejected.';
  END IF;

  SELECT * INTO v_est
  FROM public.treatment_cost_estimates
  WHERE id = p_estimate_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Treatment cost estimate not found.';
  END IF;

  SELECT * INTO v_token FROM public.tokens WHERE id = v_est.token_id;

  -- Verify authenticated user is the corresponding patient
  IF NOT (
    v_est.patient_id = v_uid
    OR (v_token.id IS NOT NULL AND (v_token.patient_id = v_uid OR (v_email <> '' AND LOWER(COALESCE(v_token.patient_phone, '')) = v_email)))
  ) THEN
    RAISE EXCEPTION 'Unauthorized: Only the corresponding patient can respond to this estimate.';
  END IF;

  -- Prevent duplicate or conflicting responses
  IF v_est.status NOT IN ('pending', 'revised') THEN
    RAISE EXCEPTION 'Response already recorded (%) for this estimate. Duplicate or conflicting responses are not allowed.', v_est.status;
  END IF;

  UPDATE public.treatment_cost_estimates
  SET
    patient_id = COALESCE(patient_id, v_uid),
    status = v_decision,
    responded_at = v_now,
    updated_at = v_now
  WHERE id = v_est.id
  RETURNING * INTO v_result;

  INSERT INTO public.treatment_cost_history (
    estimate_id, token_id, doctor_id, patient_id, hospital_id,
    version, consultation_fee, estimated_treatment_cost, additional_charges, total_estimated_amount,
    remarks, status, actor_role, actor_id, created_at, responded_at
  )
  VALUES (
    v_result.id, v_result.token_id, v_result.doctor_id, v_result.patient_id, v_result.hospital_id,
    v_result.version, v_result.consultation_fee, v_result.estimated_treatment_cost, v_result.additional_charges, v_result.total_estimated_amount,
    v_result.remarks, v_decision, 'patient', v_uid, v_now, v_now
  );

  RETURN v_result;
END;
$$;

-- 6. PERMISSIONS & REALTIME
GRANT SELECT ON TABLE public.treatment_cost_estimates TO authenticated;
GRANT SELECT ON TABLE public.treatment_cost_history TO authenticated;
GRANT EXECUTE ON FUNCTION public.assign_treatment_cost(bigint, numeric, numeric, numeric, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.respond_to_treatment_cost(uuid, text) TO authenticated;

ALTER TABLE public.treatment_cost_estimates REPLICA IDENTITY FULL;
ALTER TABLE public.treatment_cost_history REPLICA IDENTITY FULL;

DO $$
BEGIN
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
