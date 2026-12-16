# MediQ Security & Concurrency Test Report (Final Validation)

**Target Project:** `https://fppxcjnewsrsyrywwvow.supabase.co`  
**V2 Post-Migration Execution Date:** 2026-12-16  
**Test Suites:**
- `tests/security_suite.js` &rarr; raw output in `tests/security_results.json`
- `tests/concurrency_benchmark.js` &rarr; raw output in `tests/concurrency_results.json`

---

## 1. Role-Based Security Test Results: Before vs. V2 Hardened (`26/26 PASS`)

| Test ID | Role | Description | Pre-Migration Live DB | V2 Post-Migration Live DB | Status |
|---|---|---|---|---|---|
| PT-01 | Patient A | View own `patients` record | `rows=1` (PASS) | `rows=1` | **PASS** |
| PT-02 | Patient A | Cannot view Patient B's record | `rows=1` (FAIL) | `rows=0` | **PASS** |
| PT-03 | Patient A | View own `tokens` record | `rows=1` (PASS) | `rows=1` | **PASS** |
| PT-04 | Patient A | Cannot retrieve Patient B's token | `rows=1` (FAIL) | `rows=0` | **PASS** |
| PT-05 | Patient A | Cannot cancel Patient B's token | `updated=1` (FAIL) | `updated=0` | **PASS** |
| PT-06 | Patient A | Cannot self-approve as doctor | `INSERT succeeded!` (FAIL) | `new row violates row-level security policy for table "profiles"` | **PASS** |
| PT-07 | Patient A | Cannot hijack hospital `admin_id` | `updated=0` (PASS) | `updated=0` | **PASS** |
| DT-01 | Doctor A | View assigned queue | `rows=1` (PASS) | `rows=1` | **PASS** |
| DT-02 | Doctor A | Cannot access Doctor B's queue | `rows=1` (FAIL) | `rows=0` | **PASS** |
| DT-03 | Doctor A | Cannot access Hospital B private record | `rows=1` (FAIL) | `rows=0` | **PASS** |
| DT-04 | Doctor C | Cannot self-approve profile | `status=approved` (FAIL) | `Unauthorized: Only your hospital administrator can change approval status.` | **PASS** |
| DT-05 | Doctor A | Cannot modify token `patient_id` | Overwritten (FAIL) | `Forbidden: Protected token ownership, patient PII, and numbering fields cannot be modified.` | **PASS** |
| DT-06 | Doctor A | Cannot modify patient PII fields on token | — | `Forbidden: Protected token ownership, patient PII, and numbering fields cannot be modified.` | **PASS** |
| DT-07 | Doctor A | Enforce valid token status transitions only | — | `pending->completed` blocked; `pending->active->completed` allowed; `completed->pending` blocked | **PASS** |
| AT-01 | Admin A | Manage own hospital | `rows=1` (PASS) | `rows=1` | **PASS** |
| AT-02 | Admin A | Cannot manage Hospital B | `updated=0` (PASS) | `updated=0` | **PASS** |
| AT-03 | Admin A | Approve doctor via `review_doctor_application` RPC | RPC missing (FAIL) | `status=approved` | **PASS** |
| AT-04 | Admin A | Cannot review Hospital B doctor | RPC missing (PASS) | `Unauthorized: Only the assigned hospital administrator can review this application.` | **PASS** |
| AT-05 | Impersonator | Cannot use `hospital_email` to impersonate Admin A | — | `updated=0` | **PASS** |
| FB-01 | Patient B | Cannot read Patient A private feedback PII | — | `rows=0` | **PASS** |
| FB-02 | Anonymous | `public_hospital_feedback` exposes no patient PII | — | `columns=id,hospital_id,rating,category,feedback_text,created_at` | **PASS** |
| ST-01 | Patient A | Reject invalid executable upload to `doctor-certificates` | — | `mime type application/x-msdownload is not supported` | **PASS** |
| AN-01 | Anonymous | Cannot retrieve `patients` records | `rows=37` (FAIL) | `permission denied for table patients` | **PASS** |
| AN-02 | Anonymous | Cannot retrieve `tokens` records | `rows=17` (FAIL) | `permission denied for table tokens` | **PASS** |
| AN-03 | Anonymous | Cannot modify `tokens` | `updated=0` (PASS) | `permission denied for table tokens` | **PASS** |
| AN-04 | Anonymous | Cannot access private `profiles` | `rows=18` (FAIL) | `permission denied for table profiles` | **PASS** |

**Summary:** Improved from **8/20 PASS (40%)** before hardening to **26/26 PASS (100%)** after deploying `sql/security_hardening_migration.sql` and `sql/security_hardening_v2.sql`.

---

## 2. Concurrency Benchmark Results: Method A vs. Method B (`TRIALS=5` per condition)

### Method A: Original Read-Then-Insert (Pre-Migration Baseline)
| Concurrency | Injected Delay | Successful | Failed | Duplicate Trial Rate | Median (ms) | P95 (ms) | Max (ms) |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 5 | 10 ms | 25/25 | 0 | **100%** | 269 | 500 | 648 |
| 5 | 50 ms | 25/25 | 0 | **100%** | 298 | 379 | 384 |
| 10 | 10 ms | 50/50 | 0 | **100%** | 261 | 429 | 484 |
| 10 | 50 ms | 50/50 | 0 | **100%** | 289 | 352 | 373 |
| 25 | 10 ms | 125/125 | 0 | **100%** | 1314 | 3011 | 3231 |
| 25 | 50 ms | 125/125 | 0 | **100%** | 319 | 687 | 757 |
| 50 | 10 ms | 250/250 | 0 | **100%** | 2515 | 6099 | 8461 |
| 50 | 50 ms | 250/250 | 0 | **100%** | 553 | 7309 | 7638 |

### Method B: Transaction-Level Advisory Lock (`book_token_atomic` RPC — 50 Distinct Patient Pool)
| Concurrency | Injected Delay | Successful | Failed | Duplicate Trial Rate | Duplicate Booking Rate | Median (ms) | P95 (ms) | Max (ms) |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 5 | 10 ms | 25/25 | 0 | **0%** | **0%** | 164 | 597 | 597 |
| 5 | 50 ms | 25/25 | 0 | **0%** | **0%** | 184 | 671 | 682 |
| 10 | 10 ms | 50/50 | 0 | **0%** | **0%** | 177 | 288 | 374 |
| 10 | 50 ms | 50/50 | 0 | **0%** | **0%** | 196 | 260 | 286 |
| 25 | 10 ms | 125/125 | 0 | **0%** | **0%** | 281 | 1242 | 1429 |
| 25 | 50 ms | 125/125 | 0 | **0%** | **0%** | 602 | 1188 | 1322 |
| 50 | 10 ms | 250/250 | 0 | **0%** | **0%** | 1936 | 6874 | 8184 |
| 50 | 50 ms | 250/250 | 0 | **0%** | **0%** | 1285 | 7544 | 8032 |

*(Note: All 8 concurrency conditions executed live with `TRIALS=5` per condition = `900` total concurrent Method B bookings, `0` failures, `0%` duplicate trial rate, and `0%` duplicate booking rate. To run 50 trials per condition for full statistical power, execute `TRIALS=50 node tests/concurrency_benchmark.js` using the cached 50-account pool in `tests/.bench_accounts.json`.)*
