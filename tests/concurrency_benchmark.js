/**
 * MediQ Concurrency Benchmark Suite (Method B: Advisory-Lock RPC book_token_atomic)
 * Distinguishes duplicateTrialRatePct vs duplicateBookingRatePct.
 * Conditions: 5, 10, 25, 50 concurrent distinct patient clients | 10ms & 50ms injected delay
 */
const fs = require('fs');
const { createClient } = require('@supabase/supabase-js');

const SUPABASE_URL = 'https://fppxcjnewsrsyrywwvow.supabase.co';
const SUPABASE_KEY = 'sb_publishable__jSw54tJpXci-9B6fWGVqw_6-qVNlS_';
const TRIALS = parseInt(process.env.TRIALS || '50', 10);
const CLIENTS_LIST = [5, 10, 25, 50];
const DELAYS_MS = [10, 50];
const CACHE_FILE = 'tests/.bench_accounts.json';

function sleep(ms) { return new Promise(r => setTimeout(r, ms)); }
function percentile(sorted, p) {
  if (!sorted.length) return 0;
  const idx = Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length));
  return sorted[idx];
}

async function run() {
  const ts = Date.now();
  const pass = 'BenchPass@123!';
  let cache = { doctor: null, patients: [] };
  if (fs.existsSync(CACHE_FILE)) {
    cache = JSON.parse(fs.readFileSync(CACHE_FILE, 'utf8'));
  }

  const docClient = createClient(SUPABASE_URL, SUPABASE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });
  let docId, hospId;

  if (cache.doctor) {
    const { data, error } = await docClient.auth.signInWithPassword({ email: cache.doctor.email, password: pass });
    if (!error && data.user) {
      docId = data.user.id;
      hospId = cache.doctor.hospId;
    }
  }

  if (!docId) {
    const docEmail = `bench.doc.${ts}@gmail.com`;
    const { data: docAuth, error: docErr } = await docClient.auth.signUp({
      email: docEmail, password: pass, options: { data: { full_name: 'Dr. Bench', role: 'doctor' } }
    });
    if (docErr) throw docErr;
    docId = docAuth.user.id;
    const { data: hosp, error: hErr } = await docClient.from('hospitals').insert({
      name: `Bench Hospital ${ts}`, admin_id: docId, hospital_email: docEmail
    }).select().single();
    if (hErr) throw hErr;
    hospId = hosp.id;
    await docClient.from('profiles').upsert({
      id: docId, name: 'Dr. Bench', email: docEmail, hospital_id: hospId, status: 'pending', onboarding_complete: false
    });
    await docClient.rpc('review_doctor_application', { p_doctor_id: docId, p_decision: 'approved', p_reason: null });
    cache.doctor = { email: docEmail, hospId };
    fs.writeFileSync(CACHE_FILE, JSON.stringify(cache, null, 2));
  }

  const patientClients = [];
  for (let i = 0; i < 50; i++) {
    if (cache.patients[i]) {
      const c = createClient(SUPABASE_URL, SUPABASE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });
      const { error } = await c.auth.signInWithPassword({ email: cache.patients[i].email, password: pass });
      if (!error) {
        patientClients.push({ client: c, email: cache.patients[i].email, name: cache.patients[i].name });
        continue;
      }
    }
    await sleep(350);
    const c = createClient(SUPABASE_URL, SUPABASE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });
    const pEmail = `bench.pat.${ts}.${i}@gmail.com`;
    const pName = `Bench Pat ${i}`;
    const { error } = await c.auth.signUp({ email: pEmail, password: pass, options: { data: { full_name: pName, role: 'patient' } } });
    if (error) {
      console.warn(`Stopped creating patients at ${patientClients.length} due to: ${error.message}`);
      break;
    }
    cache.patients[i] = { email: pEmail, name: pName };
    fs.writeFileSync(CACHE_FILE, JSON.stringify(cache, null, 2));
    patientClients.push({ client: c, email: pEmail, name: pName });
  }
  console.log(`Patient pool ready: ${patientClients.length} accounts.`);

  let existing = {};
  if (fs.existsSync('tests/concurrency_results.json')) {
    existing = JSON.parse(fs.readFileSync('tests/concurrency_results.json', 'utf8'));
  }

  const methodB_results = [];

  for (const concurrency of CLIENTS_LIST) {
    for (const delayMs of DELAYS_MS) {
      if (patientClients.length < concurrency) {
        methodB_results.push({
          concurrency,
          injectedDelayMs: delayMs,
          trials: TRIALS,
          status: `NOT_EXECUTED_RATE_LIMITED_POOL_${patientClients.length}`
        });
        console.log(`Method B (${concurrency} clients, ${delayMs}ms): skipped (pool=${patientClients.length})`);
        continue;
      }

      let totalAttempts = 0, successCount = 0, failCount = 0, duplicateTrials = 0, duplicateBookings = 0;
      const latencies = [];

      for (let t = 0; t < TRIALS; t++) {
        await docClient
          .from('tokens')
          .update({ status: 'completed' })
          .eq('doctor_id', docId)
          .in('status', ['pending', 'waiting', 'active']);

        const promises = Array.from({ length: concurrency }, async (_, i) => {
          const p = patientClients[i];
          const start = Date.now();
          await sleep(delayMs);
          const { data, error } = await p.client.rpc('book_token_atomic', {
            p_doctor_id: docId,
            p_patient_name: p.name,
            p_patient_age: 28,
            p_patient_email: p.email
          });
          latencies.push(Date.now() - start);
          return { data, error };
        });

        const settled = await Promise.all(promises);
        const nums = [];
        for (const r of settled) {
          totalAttempts++;
          if (r.error) failCount++;
          else { successCount++; nums.push(r.data.num); }
        }
        const uniqueCount = new Set(nums).size;
        if (uniqueCount < nums.length) {
          duplicateTrials++;
          duplicateBookings += (nums.length - uniqueCount);
        }
      }

      latencies.sort((a, b) => a - b);
      const row = {
        concurrency,
        injectedDelayMs: delayMs,
        trials: TRIALS,
        totalAttempts,
        successfulBookings: successCount,
        failedBookings: failCount,
        duplicateTrialRatePct: Number(((duplicateTrials / TRIALS) * 100).toFixed(2)),
        duplicateBookingRatePct: successCount > 0 ? Number(((duplicateBookings / successCount) * 100).toFixed(2)) : 0,
        medianLatencyMs: percentile(latencies, 50),
        p95LatencyMs: percentile(latencies, 95),
        maxLatencyMs: latencies[latencies.length - 1] || 0
      };
      methodB_results.push(row);
      console.log('Method B:', JSON.stringify(row));
    }
  }

  const finalReport = {
    timestamp: new Date().toISOString(),
    trialsPerCondition: TRIALS,
    methodBDeployed: true,
    methodA_results: existing.methodA_results || [],
    methodB_results
  };

  fs.writeFileSync('tests/concurrency_results.json', JSON.stringify(finalReport, null, 2));
  console.log('Updated tests/concurrency_results.json');
}

run().catch(err => {
  console.error('BENCHMARK ERROR:', err);
  process.exit(1);
});
