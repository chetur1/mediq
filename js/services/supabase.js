/**
 * Supabase Client Initialization
 * MediQ Hospital Ecosystem
 */

const SUPABASE_URL = 'https://fppxcjnewsrsyrywwvow.supabase.co';
const SUPABASE_ANON_KEY = 'sb_publishable__jSw54tJpXci-9B6fWGVqw_6-qVNlS_';

if (SUPABASE_URL.includes('YOUR_') || SUPABASE_ANON_KEY.includes('YOUR_')) {
    console.error('Supabase configuration missing! Please add your URL and Anon Key in js/services/supabase.js');
}

// Initialize Supabase Client with persistent localStorage session storage
window.supabaseClient = supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
    auth: {
        autoRefreshToken: true,
        persistSession: true,
        detectSessionInUrl: true,
        storage: window.localStorage
    }
});

// Helper to construct dynamic OAuth redirect URLs matching current deployment origin
window.getRedirectUrl = function (path = '/auth.html') {
    const origin = window.location.origin;
    return `${origin}${path.startsWith('/') ? path : '/' + path}`;
};
