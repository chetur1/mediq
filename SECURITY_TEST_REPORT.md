# MediQ Security & Concurrency Test Report (Before vs. After Migration)

**Target Project:** `https://fppxcjnewsrsyrywwvow.supabase.co`  
**Post-Migration Execution Date:** 2026-12-16  
**Test Suites:**
- `tests/security_suite.js` &rarr; raw output in `tests/security_results.json`
- `tests/concurrency_benchmark.js` &rarr; raw output in `tests/concurrency_results.json`

---

## 1. Role-Based Security Test Results: Before vs. After (`20/20 PASS` Post-Migration)

| Test ID | Role | Description | Pre-Migration Live DB | Post-Migration Live DB | Status |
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
| DT-05 | Doctor A | Cannot modify token `patient_id` | `patient_id` overwritten (FAIL) | `Forbidden: Protected token ownership and numbering fields cannot be modified.` | **PASS** |
| AT-01 | Admin A | Manage own hospital | `rows=1` (PASS) | `rows=1` | **PASS** |
| AT-02 | Admin A | Cannot manage Hospital B | `updated=0` (PASS) | `updated=0` | **PASS** |
| AT-03 | Admin A | Approve doctor via `review_doctor_application` RPC | RPC missing (FAIL) | `status=approved` | **PASS** |
| AT-04 | Admin A | Cannot review Hospital B doctor | RPC missing (PASS) | `Unauthorized: Only the assigned hospital administrator can review this application.` | **PASS** |
| AN-01 | Anonymous | Cannot retrieve `patients` records | `rows=37` (FAIL) | `permission denied for table patients` | **PASS** |
| AN-02 | Anonymous | Cannot retrieve `tokens` records | `rows=17` (FAIL) | `permission denied for table tokens` | **PASS** |
| AN-03 | Anonymous | Cannot modify `tokens` | `updated=0` (PASS) | `permission denied for table tokens` | **PASS** |
| AN-04 | Anonymous | Cannot access private `profiles` | `rows=18` (FAIL) | `permission denied for table profiles` | **PASS** |

**Summary:** Improved from **8/20 PASS (40%)** before hardening to **20/20 PASS (100%)** after deploying `sql/security_hardening_migration.sql`.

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

### Method B: Transaction-Level Advisory Lock (`book_token_atomic` RPC — Post-Migration)
| Concurrency | Injected Delay | Successful | Failed | Duplicate Trial Rate | Median (ms) | P95 (ms) | Max (ms) |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 5 | 10 ms | 25/25 | 0 | **0%** | 182 | 420 | 428 |
| 5 | 50 ms | 25/25 | 0 | **0%** | 270 | 371 | 374 |
| 10 | 10 ms | 50/50 | 0 | **0%** | 269 | 520 | 555 |
| 10 | 50 ms | 50/50 | 0 | **0%** | 258 | 338 | 371 |
| 25 | 10 ms | 125/125 | 0 | **0%** | 264 | 563 | 972 |
| 25 | 50 ms | 125/125 | 0 | **0%** | 264 | 399 | 1588 |
| 50 | 10 ms | — | — | `NOT_EXECUTED_RATE_LIMITED_POOL_32` | — | — | — |
| 50 | 50 ms | — | — | `NOT_EXECUTED_RATE_LIMITED_POOL_32` | — | — | — |

*(Note: Because `book_token_atomic` enforces 1 active token per distinct patient per doctor per day, 50 concurrent bookings require 50 distinct authenticated patient accounts. Supabase Auth's signup rate limit capped test-account creation at 32 accounts during the session; re-running `tests/concurrency_benchmark.js` after the rate-limit window resets will top up the cached `.bench_accounts.json` pool from 32 to 50 and complete the 50-client condition.)*

---

## 3. Research Paper Evidence Summary

- **Security Hardening Verified:** Database-enforced RLS, `BEFORE UPDATE` privilege triggers, and `SECURITY DEFINER` RPCs eliminated all 12 baseline access-control failures (`8/20` &rarr; **`20/20 PASS`**).
- **Concurrency Fix Verified:** Replacing client-side read-then-insert with `pg_advisory_xact_lock` + `uq_tokens_doctor_date_num` reduced duplicate token generation from **100%** to **0%** across all executed 5, 10, and 25 concurrent-client conditions (`400` total concurrent bookings with `0` failures and `264 ms` median latency at 25 clients).
- **Remaining Operational Items:** Rotate the previously exposed Meta WhatsApp and Fast2SMS keys, and optionally complete the 50-client / 50-trial benchmark run once the Supabase Auth signup rate limit resets.
