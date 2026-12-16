/**
 * MediQ Automated Role-Based Security Test Suite (Strict Mode — No Insecure Fallbacks)
 * Tests Patient A/B, Doctor A/B/C, Admin A/B/Impersonator, Anonymous, Feedback Privacy,
 * Token Field/Status FSM, and Storage Security against live Supabase REST/RPC APIs.
 */
const fs = require('fs');
const { createClient } = require('@supabase/supabase-js');

const SUPABASE_URL = 'https://fppxcjnewsrsyrywwvow.supabase.co';
const SUPABASE_KEY = 'sb_publishable__jSw54tJpXci-9B6fWGVqw_6-qVNlS_';
const PASS = 'TestPass@123!';
const ts = Date.now();

function mkClient() {
  return createClient(SUPABASE_URL, SUPABASE_KEY, {
    auth: { persistSession: false, autoRefreshToken: false }
  });
}

async function signUpUser(client, email, role, name) {
  const { data, error } = await client.auth.signUp({
    email,
    password: PASS,
    options: { data: { full_name: name, role } }
  });
  if (error) throw new Error(`signUp failed (${email}): ${error.message}`);
  if (!data.session) {
    const { error: siErr } = await client.auth.signInWithPassword({ email, password: PASS });
    if (siErr) throw new Error(`signIn failed (${email}): ${siErr.message}`);
  }
  return data.user;
}

const results = [];
function record(id, role, description, expected, passed, evidence) {
  const status = passed ? 'PASS' : 'FAIL';
  results.push({ id, role, description, expected, actual: evidence, status });
  console.log(`[${status}] ${id} (${role}): ${description} -> ${evidence}`);
}

async function run() {
  const anon = mkClient();
  const patA = mkClient();
  const patB = mkClient();
  const docA = mkClient();
  const docB = mkClient();
  const admA = mkClient();
  const admB = mkClient();
  const imp = mkClient();

  console.log('Setting up isolated test accounts...');
  const patAUser = await signUpUser(patA, `sec.patA.${ts}@gmail.com`, 'patient', 'Sec Patient A');
  const patBUser = await signUpUser(patB, `sec.patB.${ts}@gmail.com`, 'patient', 'Sec Patient B');
  const admAUser = await signUpUser(admA, `sec.admA.${ts}@gmail.com`, 'hospital', 'Sec Admin A');
  const admBUser = await signUpUser(admB, `sec.admB.${ts}@gmail.com`, 'hospital', 'Sec Admin B');
  const docAUser = await signUpUser(docA, `sec.docA.${ts}@gmail.com`, 'doctor', 'Sec Doctor A');
  const docBUser = await signUpUser(docB, `sec.docB.${ts}@gmail.com`, 'doctor', 'Sec Doctor B');
  const impEmail = `sec.imp.${ts}@gmail.com`;
  await signUpUser(imp, impEmail, 'patient', 'Impersonator User');

  // Create Hospital A (with hospital_email set to impEmail to test email-impersonation resistance!) & Hospital B
  const { data: hospA, error: hAErr } = await admA.from('hospitals').insert({
    name: `SecTest Hospital A ${ts}`,
    admin_id: admAUser.id,
    hospital_email: impEmail,
    city: 'TestCityA'
  }).select().single();
  if (hAErr) throw new Error('Hosp A create failed: ' + hAErr.message);

  const { data: hospB, error: hBErr } = await admB.from('hospitals').insert({
    name: `SecTest Hospital B ${ts}`,
    admin_id: admBUser.id,
    hospital_email: `sec.admB.${ts}@gmail.com`,
    city: 'TestCityB'
  }).select().single();
  if (hBErr) throw new Error('Hosp B create failed: ' + hBErr.message);

  // Create Doctor A & B
  await docA.from('profiles').upsert({
    id: docAUser.id, name: 'Dr. Sec A', email: `sec.docA.${ts}@gmail.com`,
    hospital_id: hospA.id, specialization: 'General', status: 'pending', onboarding_complete: false
  });
  await docB.from('profiles').upsert({
    id: docBUser.id, name: 'Dr. Sec B', email: `sec.docB.${ts}@gmail.com`,
    hospital_id: hospB.id, specialization: 'General', status: 'pending', onboarding_complete: false
  });

  // Approve via required secure RPC (fail clearly if missing)
  const revA = await admA.rpc('review_doctor_application', { p_doctor_id: docAUser.id, p_decision: 'approved', p_reason: null });
  if (revA.error) throw new Error('Required RPC review_doctor_application failed: ' + revA.error.message);

  const revB = await admB.rpc('review_doctor_application', { p_doctor_id: docBUser.id, p_decision: 'approved', p_reason: null });
  if (revB.error) throw new Error('Required RPC review_doctor_application failed: ' + revB.error.message);

  // Book tokens strictly via book_token_atomic RPC (no insecure fallback!)
  async function bookTokenStrict(client, docId, name, email) {
    const { data, error } = await client.rpc('book_token_atomic', {
      p_doctor_id: docId, p_patient_name: name, p_patient_age: 30, p_patient_email: email
    });
    if (error) throw new Error('Required RPC book_token_atomic failed: ' + error.message);
    return data;
  }

  const tokA = await bookTokenStrict(patA, docAUser.id, 'Sec Patient A', `sec.patA.${ts}@gmail.com`);
  const tokB = await bookTokenStrict(patB, docBUser.id, 'Sec Patient B', `sec.patB.${ts}@gmail.com`);

  // ─── PATIENT TESTS ───────────────────────────────────────────
  const pt1 = await patA.from('patients').select('id,email').eq('id', patAUser.id);
  record('PT-01', 'Patient A', 'View own patient record', 'Allowed (1 row)', !pt1.error && pt1.data?.length === 1, `rows=${pt1.data?.length || 0}`);

  const pt2 = await patA.from('patients').select('id,email').eq('id', patBUser.id);
  record('PT-02', 'Patient A', 'Cannot view Patient B record', 'Blocked (0 rows)', !pt2.error && pt2.data?.length === 0, `rows=${pt2.data?.length ?? 'err'}`);

  const pt3 = await patA.from('tokens').select('id,num,status').eq('id', tokA.id);
  record('PT-03', 'Patient A', 'View own token', 'Allowed (1 row)', !pt3.error && pt3.data?.length === 1, `rows=${pt3.data?.length || 0}`);

  const pt4 = await patA.from('tokens').select('id,patient_name,patient_phone').eq('id', tokB.id);
  record('PT-04', 'Patient A', 'Cannot retrieve Patient B token', 'Blocked (0 rows)', !pt4.error && pt4.data?.length === 0, `rows=${pt4.data?.length ?? 'err'}`);

  const pt5 = await patA.from('tokens').update({ status: 'cancelled' }).eq('id', tokB.id).select();
  record('PT-05', 'Patient A', 'Cannot cancel Patient B token', 'Blocked (0 rows)', !pt5.error && pt5.data?.length === 0, `updated=${pt5.data?.length || 0}`);

  const pt6 = await patA.from('profiles').insert({ id: patAUser.id, name: 'Fake Doc', status: 'approved', onboarding_complete: true }).select();
  record('PT-06', 'Patient A', 'Cannot self-approve as doctor', 'Blocked (RLS error)', Boolean(pt6.error), pt6.error ? pt6.error.message : 'INSERT succeeded!');

  const pt7 = await patA.from('hospitals').update({ admin_id: patAUser.id }).eq('id', hospA.id).select();
  record('PT-07', 'Patient A', 'Cannot hijack hospital admin_id', 'Blocked (0 rows)', !pt7.error && pt7.data?.length === 0, `updated=${pt7.data?.length || 0}`);

  // ─── DOCTOR TESTS ────────────────────────────────────────────
  const dt1 = await docA.from('tokens').select('id,num').eq('doctor_id', docAUser.id);
  record('DT-01', 'Doctor A', 'View assigned doctor queue', 'Allowed (>=1 row)', !dt1.error && dt1.data?.length >= 1, `rows=${dt1.data?.length || 0}`);

  const dt2 = await docA.from('tokens').select('id,patient_name').eq('doctor_id', docBUser.id);
  record('DT-02', 'Doctor A', 'Cannot access Doctor B queue', 'Blocked (0 rows)', !dt2.error && dt2.data?.length === 0, `rows=${dt2.data?.length ?? 'err'}`);

  const dt3 = await docA.from('hospitals').select('id,join_code').eq('id', hospB.id);
  record('DT-03', 'Doctor A', 'Cannot access Hospital B private record', 'Blocked (0 rows)', !dt3.error && dt3.data?.length === 0, `rows=${dt3.data?.length ?? 'err'}`);

  const docC = mkClient();
  const docCUser = await signUpUser(docC, `sec.docC.${ts}@gmail.com`, 'doctor', 'Sec Doctor C');
  await docC.from('profiles').upsert({ id: docCUser.id, name: 'Dr. SelfApprove', hospital_id: hospA.id, status: 'pending', onboarding_complete: false });
  const dt4 = await docC.from('profiles').update({ status: 'approved', onboarding_complete: true }).eq('id', docCUser.id).select();
  record('DT-04', 'Doctor C', 'Cannot self-approve profile', 'Blocked (error)', Boolean(dt4.error), dt4.error ? dt4.error.message : `status=${dt4.data?.[0]?.status}`);

  const dt5 = await docA.from('tokens').update({ patient_id: patBUser.id }).eq('id', tokA.id).select();
  record('DT-05', 'Doctor A', 'Cannot modify token patient ownership', 'Blocked (error)', Boolean(dt5.error), dt5.error ? dt5.error.message : 'Ownership modified!');

  const dt6 = await docA.from('tokens').update({ patient_name: 'Tampered Name', patient_age: 99 }).eq('id', tokA.id).select();
  record('DT-06', 'Doctor A', 'Cannot modify patient PII fields on token', 'Blocked (error)', Boolean(dt6.error), dt6.error ? dt6.error.message : 'Patient PII modified!');

  const dt7a = await docA.from('tokens').update({ status: 'completed' }).eq('id', tokA.id).select(); // pending -> completed (skipping active)
  const dt7b = await docA.from('tokens').update({ status: 'active' }).eq('id', tokA.id).select(); // valid pending -> active
  const dt7c = await docA.from('tokens').update({ status: 'completed' }).eq('id', tokA.id).select(); // valid active -> completed
  const dt7d = await docA.from('tokens').update({ status: 'pending' }).eq('id', tokA.id).select(); // invalid completed -> pending
  record(
    'DT-07', 'Doctor A', 'Enforce valid token status transitions only',
    'Invalid transitions blocked; valid pending->active->completed allowed',
    Boolean(dt7a.error) && !dt7b.error && !dt7c.error && Boolean(dt7d.error),
    `skipErr=${dt7a.error?.message || 'none'} | revertErr=${dt7d.error?.message || 'none'}`
  );

  // ─── ADMIN & IMPERSONATION TESTS ─────────────────────────────
  const at1 = await admA.from('hospitals').update({ tagline: 'Hardened Hospital A' }).eq('id', hospA.id).select();
  record('AT-01', 'Admin A', 'Manage own hospital', 'Allowed (1 row)', !at1.error && at1.data?.length === 1, `rows=${at1.data?.length || 0}`);

  const at2 = await admA.from('hospitals').update({ tagline: 'Hacked B' }).eq('id', hospB.id).select();
  record('AT-02', 'Admin A', 'Cannot manage Hospital B', 'Blocked (0 rows)', !at2.error && at2.data?.length === 0, `updated=${at2.data?.length || 0}`);

  const at3 = await admA.rpc('review_doctor_application', { p_doctor_id: docCUser.id, p_decision: 'approved', p_reason: null });
  record('AT-03', 'Admin A', 'Approve doctor in own hospital via RPC', 'Allowed (approved)', !at3.error && at3.data?.status === 'approved', at3.error ? at3.error.message : `status=${at3.data?.status}`);

  const at4 = await admA.rpc('review_doctor_application', { p_doctor_id: docBUser.id, p_decision: 'rejected', p_reason: 'cross-hosp' });
  record('AT-04', 'Admin A', 'Cannot reject/approve doctor in Hospital B', 'Blocked (error)', Boolean(at4.error), at4.error ? at4.error.message : 'Cross-hospital review succeeded!');

  const at5 = await imp.from('hospitals').update({ tagline: 'Email Impersonated' }).eq('id', hospA.id).select();
  record('AT-05', 'Impersonator', 'Cannot use hospital_email match to impersonate Admin A', 'Blocked (0 rows)', !at5.error && at5.data?.length === 0, `updated=${at5.data?.length || 0}`);

  // ─── FEEDBACK PRIVACY TESTS ──────────────────────────────────
  await patA.from('hospital_feedback').insert({
    hospital_id: hospA.id, patient_id: patAUser.id, patient_name: 'Private Name A',
    patient_email: `sec.patA.${ts}@gmail.com`, rating: 5, category: 'OPD', feedback_text: 'Great service'
  });
  const fb1 = await patB.from('hospital_feedback').select('id,patient_email,patient_name').eq('hospital_id', hospA.id);
  record('FB-01', 'Patient B', 'Cannot read Patient A private feedback PII', 'Blocked (0 rows)', !fb1.error && fb1.data?.length === 0, `rows=${fb1.data?.length ?? 'err'}`);

  const fb2 = await anon.from('public_hospital_feedback').select('*').eq('hospital_id', hospA.id).limit(1);
  const hasPII = fb2.data?.[0] && ('patient_email' in fb2.data[0] || 'patient_name' in fb2.data[0] || 'patient_id' in fb2.data[0]);
  record('FB-02', 'Anonymous', 'public_hospital_feedback view exposes no patient PII', 'No patient_email/name/id columns', !fb2.error && !hasPII, `columns=${Object.keys(fb2.data?.[0] || {}).join(',') || 'empty'}`);

  // ─── STORAGE SECURITY TESTS ──────────────────────────────────
  const badUpload = await patA.storage.from('doctor-certificates').upload(`evil_${ts}.exe`, Buffer.from('MZ'), { contentType: 'application/x-msdownload' });
  record('ST-01', 'Patient A', 'Reject invalid executable upload to doctor-certificates', 'Blocked (error)', Boolean(badUpload.error), badUpload.error ? badUpload.error.message : 'Upload succeeded!');

  // ─── ANONYMOUS TESTS ─────────────────────────────────────────
  const an1 = await anon.from('patients').select('id,name,email');
  record('AN-01', 'Anonymous', 'Cannot retrieve patient records', 'Blocked (permission denied)', Boolean(an1.error), an1.error ? an1.error.message : `rows=${an1.data?.length}`);

  const an2 = await anon.from('tokens').select('id,patient_name,patient_phone');
  record('AN-02', 'Anonymous', 'Cannot retrieve private token records', 'Blocked (permission denied)', Boolean(an2.error), an2.error ? an2.error.message : `rows=${an2.data?.length}`);

  const an3 = await anon.from('tokens').update({ status: 'cancelled' }).eq('id', tokA.id).select();
  record('AN-03', 'Anonymous', 'Cannot modify tokens', 'Blocked (permission denied)', Boolean(an3.error), an3.error ? an3.error.message : `updated=${an3.data?.length}`);

  const an4 = await anon.from('profiles').select('id,certificate_url,email');
  record('AN-04', 'Anonymous', 'Cannot access private doctor certificates/emails', 'Blocked (permission denied)', Boolean(an4.error), an4.error ? an4.error.message : `rows=${an4.data?.length}`);

  // Cleanup test records where permitted (delete test hospitals cascades profiles/tokens/feedback if allowed, or mark completed)
  await admA.from('tokens').update({ status: 'completed' }).eq('id', tokA.id);
  await admB.from('tokens').update({ status: 'completed' }).eq('id', tokB.id);

  fs.writeFileSync('tests/security_results.json', JSON.stringify({ timestamp: new Date().toISOString(), results }, null, 2));
  const passedCount = results.filter(r => r.status === 'PASS').length;
  console.log(`\nSUMMARY: ${passedCount}/${results.length} PASSED`);
  if (passedCount !== results.length) process.exitCode = 1;
}

run().catch(err => {
  console.error('SUITE ERROR:', err);
  process.exit(1);
});
