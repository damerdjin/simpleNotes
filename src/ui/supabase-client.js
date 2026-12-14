import { createClient } from 'https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.45.0/+esm';
import { SUPABASE_URL, SUPABASE_ANON_KEY } from './config.js';

if (SUPABASE_URL === 'YOUR_SUPABASE_URL') {
    console.error('Veuillez configurer SUPABASE_URL et SUPABASE_ANON_KEY dans src/ui/config.js');
}

// Initialize Supabase client
export const supabase = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
    auth: {
        persistSession: true,
        autoRefreshToken: true
    }
});

/**
 * Envoie une notification Web Push aux élèves ciblés (non-bloquant).
 */
export async function notifyStudentsPush({ targetStudentId, className, title, body, url = '/student-dashboard.html' }) {
    try {
        const { data: { session } } = await supabase.auth.getSession();
        const token = session?.access_token;
        if (!token) return;

        fetch('/api/auth/me?action=push-notify', {
            method: 'POST',
            headers: {
                'Content-Type': 'application/json',
                'Authorization': `Bearer ${token}`
            },
            body: JSON.stringify({ targetStudentId, className, title, body, url })
        }).catch(() => {});
    } catch (_) {}
}
