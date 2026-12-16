# MediQ Security Audit Report

**Audit Scope:** Full source-code inspection (`HTML`, `CSS`, `JavaScript`, `SQL`, `Supabase Edge Functions`, `Git history`) and read-only live Supabase REST verification against `https://fppxcjnewsrsyrywwvow.supabase.co`.  
**Date:** 2026-12-16  
**Methodology:** Static code review + schema/RLS inspection + live unauthenticated/authenticated REST API verification.

---

## 1. Executive Summary

MediQ currently relies heavily on **client-side filtering** and **permissive PostgreSQL Row Level Security (RLS) policies** (`USING (true)` / `WITH CHECK (true)` / `OR id IS NOT NULL`) introduced in `sql/full_schema.sql`, `sql/fix_rls_policies.sql`, `sql/doctor_verification.sql`, `sql/update_patient_feedback.sql`, and `sql/register_users_table.sql`. While `treatment_cost_estimates` and `treatment_cost_history` (`sql/treatment_cost_system.sql`) already use strict `SECURITY DEFINER` RPCs and ownership RLS, the core tables (`patients`, `tokens`, `profiles`, `hospitals`, `hospital_feedback`) and frontend services contain critical security, privacy, credential, and concurrency weaknesses.

---

## 2. Critical & High Findings

### F-01: Unrestricted Patient PII Exposure (`public.patients`) — **CRITICAL**
- **Location:** `sql/full_schema.sql` (L194–204), `sql/update_patient_feedback.sql` (L21–31), `sql/register_users_table.sql` (L23–40).
- **Root Cause:** `SELECT` policy uses `USING (true)` and `ALL` policy uses `TO authenticated, anon USING (true) WITH CHECK (true)`.
- **Impact:** Any anonymous or authenticated user can enumerate, read, modify, or delete every patient's `id`, `name`, `email`, and `phone`.

### F-02: Unrestricted Token & Queue Manipulation + PII Leak (`public.tokens`) — **CRITICAL**
- **Location:** `sql/full_schema.sql` (L207–222), `sql/fix_rls_policies.sql` (L56–70).
- **Root Cause:** `SELECT USING (true)`, `INSERT WITH CHECK (true)`, `UPDATE TO authenticated, anon USING (true) WITH CHECK (true)`.
- **Impact:**
  - Anonymous users can read all patients' names, ages, emails/phones (`patient_phone`), and token history.
  - Any user can forge `num`, hijack `patient_id`, or cancel/complete another patient's token.

### F-03: Doctor Self-Approval & Cross-Hospital Takeover (`public.profiles`) — **CRITICAL**
- **Location:** `sql/full_schema.sql` (L172–191), `sql/fix_rls_policies.sql` (L45–53), `sql/doctor_verification.sql` (L28–32).
- **Root Cause:** `UPDATE` policy includes `auth.uid() = id OR id IS NOT NULL` with `WITH CHECK (true)` (and `doctor_verification.sql` has `USING (true) WITH CHECK (true)`).
- **Impact:** Any doctor or anonymous caller can set `status = 'approved'`, `onboarding_complete = true`, or change `hospital_id` on any doctor profile. Public `SELECT` also exposes `certificate_url` and `email` to anonymous users.

### F-04: Hospital Takeover & Join-Code Exposure (`public.hospitals`) — **HIGH**
- **Location:** `sql/full_schema.sql` (L149–169), `sql/fix_rls_policies.sql` (L33–42).
- **Root Cause:** `UPDATE` policy grants `TO authenticated, anon` with `admin_id IS NULL` and `WITH CHECK (true)`. Public `SELECT *` exposes `join_code` and `hospital_email` to all callers.
- **Impact:** Unauthenticated/unauthorized users can claim or modify hospitals, and anyone can scrape `join_code` values to impersonate doctors joining a hospital.

### F-05: Hardcoded Privileged Credentials in Source & Git History — **CRITICAL**
- **Locations:**
  1. `js/services/whatsapp.js` (L14): Hardcoded Meta Graph API Bearer Token (`EAALAGWdyDag...`) in client-side JS.
  2. `supabase/functions/whatsapp-proxy/index.ts` (L4): Hardcoded Fast2SMS API Key fallback (`dNcMsuFAX7YI...`).
  3. `.env.example` (L7): Real JWT anon key from an older Supabase project committed instead of a placeholder.
- **Impact:** Anyone inspecting client JS or Git history (`6297210`, `1f24ecd`) can extract and abuse messaging API credentials. **These credentials must be rotated.**

### F-06: Non-Atomic Token Numbering Race Condition — **HIGH**
- **Location:** `portal.html` (L1263–1286).
- **Root Cause:** Frontend executes `SELECT num ... ORDER BY num DESC LIMIT 1` followed by `INSERT INTO tokens (num: nextNum)`. There is no `service_date` column or unique constraint `(doctor_id, service_date, num)`.
- **Impact:** Concurrent bookings for the same doctor on the same day produce duplicate token numbers.

### F-07: Overly Broad Table Grants & Public Storage Policies — **HIGH**
- **Location:** `sql/full_schema.sql` (L240–242), `sql/fix_rls_policies.sql` (L73–94).
- **Root Cause:** `GRANT ALL ON ALL TABLES IN SCHEMA public TO anon, authenticated;` and `storage.objects` `INSERT`/`UPDATE` policies with `WITH CHECK (true)`.
- **Impact:** Violates least-privilege; anonymous users can write/overwrite objects in public storage buckets.

### F-08: Unauthenticated Realtime Subscriptions & PII Broadcast — **MEDIUM-HIGH**
- **Location:** `portal.html` (L1200–1206), `dashboards/user.html` (L1904–1910), `dashboards/admin.html`.
- **Root Cause:** `portal.html` subscribes to `public.tokens` without authentication; `dashboards/user.html` subscribes to `public.tokens` without a `patient_id` filter. With `REPLICA IDENTITY FULL` and `SELECT USING (true)`, `postgres_changes` broadcasts full token rows (including `patient_name`, `patient_age`, `patient_phone`) to all subscribers.

### F-09: Missing `SECURITY DEFINER` Hardening & Public Feedback Spoofing — **MEDIUM**
- **Location:** `sql/register_users_table.sql` (`handle_new_user`), `sql/update_patient_feedback.sql` (`hospital_feedback` `INSERT WITH CHECK (true)`), `sql/medistore_visits.sql`.
- **Root Cause:** `handle_new_user()` lacked `SET search_path = public`. `hospital_feedback` allowed `anon` inserts with arbitrary `patient_id` / `patient_name`.

### F-10: Cross-Site Scripting (XSS) via Unescaped `innerHTML` — **MEDIUM**
- **Locations:** `portal.html`, `dashboards/admin.html`, `dashboards/doctor.html` (schedule/appointments), `dashboards/user.html` (active token/tables/hospitals).
- **Root Cause:** Database strings (`patient_name`, `doc.name`, `hosp.name`, `feedback_text`, `address`) are interpolated into `innerHTML` template literals without HTML escaping in several legacy rendering functions.

---

## 4. Final Security Review Enhancements (`sql/security_hardening_v2.sql`)

Following the initial hardening pass, a second-pass security review identified and resolved five residual hardening gaps:
1. **Doctor Token Field & Transition Control:** `protect_token_immutable_fields()` now blocks modification of `patient_name`, `patient_age`, `patient_phone`, `patient_email`, and `created_at`, and enforces valid status transitions (`pending`/`waiting` &rarr; `active` &rarr; `completed`; terminal states locked).
2. **Explicit Admin Authorization:** `is_hospital_admin()` and `hospitals` `SELECT` policy no longer accept `hospital_email` JWT matching as authorization; only explicit `h.admin_id = auth.uid()` is accepted.
3. **Feedback Privacy:** `public_hospital_feedback` omits `patient_name`, `patient_email`, and `patient_id`; raw `hospital_feedback` rows are readable only by the authoring patient or the hospital's verified admin.
4. **Private Certificate Storage & Upload Validation:** Added private bucket `doctor-certificates` (`public = false`, 5 MB limit, `jpeg/png/webp/pdf` validation, owner/admin-only read, owner-only update/delete).
5. **Join-Code Brute-Force Protection:** `verify_hospital_join_code()` now requires `auth.uid()`, enforces 6–32 character length, and rate-limits failed lookups via `public.join_code_attempts` (10 failures / 15 minutes).

- **Source-Code Inspection:** All 10 findings above are directly confirmed in repository files.
- **Live Database Verification:** Read-only REST checks confirm `hospitals`, `profiles`, `patients`, `tokens`, and `treatment_cost_estimates` are live on `fppxcjnewsrsyrywwvow.supabase.co`.
- **Automated Security & Concurrency Tests:** Implemented in `tests/` and executed against the live project in Phases 7–8; see `SECURITY_TEST_REPORT.md` for exact executed results.
