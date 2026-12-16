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
2. Paste and run the entire contents of **`sql/security_hardening_migration.sql`**.
   - Adds `tokens.service_date` and `tokens.patient_email` safely (`ADD COLUMN IF NOT EXISTS`).
   - Backfills `service_date` from `created_at` and `patient_email` only where `patient_phone LIKE '%@%'`.
   - Creates `uq_tokens_doctor_date_num` unique index.
   - Replaces permissive `USING (true)` policies with strict ownership and hospital-isolation RLS policies.
   - Installs `book_token_atomic`, `cancel_my_token`, `review_doctor_application`, `verify_hospital_join_code`, and `get_hospital_queue_stats`.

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
