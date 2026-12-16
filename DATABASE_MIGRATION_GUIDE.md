# MediQ Database Migration & Deployment Guide

## 1. Pre-Migration Backup Procedure (Mandatory)

Before executing any SQL migration on your production Supabase project:

1. Open **Supabase Dashboard &rarr; Database &rarr; Backups** and create a manual backup (or run `pg_dump` using your database connection string):
   ```bash
   pg_dump "$DATABASE_URL" --schema=public --format=custom --file=mediq_public_backup_$(date +%Y%m%d).dump
   ```
2. Verify that all existing tables (`hospitals`, `profiles`, `patients`, `tokens`, `hospital_feedback`, `treatment_cost_estimates`, `treatment_cost_history`, `medistore_visits`) are present.

---

## 2. SQL Migration Order

If setting up a fresh database:
1. `sql/full_schema.sql`
2. `sql/treatment_cost_system.sql`
3. `sql/medistore_visits.sql`
4. `sql/security_hardening_migration.sql`

If upgrading your **existing live MediQ database** (non-destructive, preserves all existing data):
1. Open **Supabase Dashboard &rarr; SQL Editor &rarr; New Query**.
2. Paste and run **`sql/security_hardening_migration.sql`** (if not already applied).
3. Paste and run **`sql/security_hardening_v2.sql`** (Final Security Review upgrade):
   - Enforces strict `admin_id = auth.uid()` hospital admin authorization (removes email-only matching).
   - Locks `patient_name`, `patient_age`, `patient_phone`, `patient_email`, `created_at` on `tokens` and enforces a strict token status transition state machine (`pending`/`waiting` &rarr; `active` &rarr; `completed`).
   - Anonymises `public_hospital_feedback` and restricts private `hospital_feedback` reads to author/hospital admin.
   - Adds `doctor-certificates` private bucket with MIME/size/owner/delete controls.
   - Adds rate limiting (`join_code_attempts`) to `verify_hospital_join_code`.

---

## 3. Messaging Integrations
- Meta WhatsApp and Fast2SMS integrations have been completely removed from the codebase (`EmailJS` handles patient token confirmation emails).
- If you previously deployed the `whatsapp-proxy` Edge Function in Supabase, you may delete it from **Supabase Dashboard &rarr; Edge Functions** and revoke the old Fast2SMS / Meta keys in their respective dashboards.

---

## 4. Post-Deployment Verification Commands

After running `sql/security_hardening_migration.sql`, re-run the automated security and concurrency suites to confirm **20/20 PASS** and **0% duplicate tokens**:

```powershell
$env:NODE_PATH="C:\Temp\mediq-test\node_modules"
node tests/security_suite.js
$env:TRIALS="50"
node tests/concurrency_benchmark.js
```
