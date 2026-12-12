import { supabase } from './supabase-client.js';

// Update cookie on auth state change (token refresh, etc.)
supabase.auth.onAuthStateChange((event, session) => {
    if (session) {
        const isSecure = window.location.protocol === 'https:';
        document.cookie = `auth_token=${session.access_token}; path=/; max-age=${session.expires_in}; SameSite=Lax${isSecure ? '; Secure' : ''}`;
    } else if (event === 'SIGNED_OUT') {
        const isSecure = window.location.protocol === 'https:';
        document.cookie = `auth_token=; path=/; max-age=0; SameSite=Lax${isSecure ? '; Secure' : ''}`;
    }
});

// Keep API constants if needed for other things, but Auth is now Supabase
const SCHOOLS_API = '/api/schools'; 

export async function verifySchoolAccessCode(code) {
    if (!code || !code.trim()) {
        throw new Error("Veuillez saisir un code d'accès.");
    }
    const cleanCode = code.trim();
    const { data, error } = await supabase
        .rpc('verify_school_access_code', { p_code: cleanCode });

    if (error) {
        console.error('Error verifying access code:', error);
        throw new Error('Erreur lors de la vérification du code.');
    }

    if (!data || data.length === 0 || !data[0].is_valid) {
        const msg = (data && data.length > 0 && data[0].error_message)
            ? data[0].error_message
            : "Code d'accès invalide ou désactivé. Veuillez vérifier ou demander un accès.";
        throw new Error(msg);
    }

    return {
        valid: true,
        schoolId: data[0].school_id,
        schoolName: data[0].school_name,
        communeId: data[0].commune_id,
        communeName: data[0].commune_name || '',
        wilayaName: data[0].wilaya_name || ''
    };
}

export async function getSchoolClassesByCode(code) {
    if (!code || !code.trim()) return [];
    try {
        const { data, error } = await supabase
            .rpc('get_school_classes_by_code', { p_code: code.trim() });
        if (error) {
            console.error('Error fetching classes by code:', error);
            return [];
        }
        return (data || []).map(c => c.name);
    } catch (e) {
        console.error('Failed to get classes by code:', e);
        return [];
    }
}

export async function submitAccessRequest(requestData) {
    const { fullName, email, phone, schoolId, schoolName, wilaya, city, communeId, subject, message } = requestData;
    if (!fullName || !email || !phone || !schoolName) {
        throw new Error('Nom, email, numéro de téléphone et établissement sont obligatoires.');
    }

    const { error } = await supabase
        .from('access_requests')
        .insert([{
            full_name: fullName.trim(),
            email: email.trim(),
            phone: phone.trim(),
            school_id: schoolId || null,
            school_name: schoolName.trim(),
            commune_id: communeId || null,
            wilaya: wilaya || '',
            city: city || '',
            subject: subject || '',
            message: message ? message.trim() : null,
            status: 'pending'
        }]);

    if (error) {
        console.error('Error submitting access request:', error);
        throw new Error("Impossible d'enregistrer la demande. Veuillez réessayer.");
    }

    return true;
}

export async function login(email, password) {
    try {
        const { data, error } = await supabase.auth.signInWithPassword({
            email,
            password
        });

        if (error) {
            throw error;
        }

        return data.user;
    } catch (error) {
        console.error('Login error:', error);
        throw error;
    }
}

export async function register(userData) {
    try {
        const schoolId = userData.school_id;
        if (!schoolId) {
            throw new Error('Un établissement est requis. Veuillez en sélectionner ou en créer un.');
        }

        const { data, error } = await supabase.auth.signUp({
            email: userData.email,
            password: userData.password,
            options: {
                data: {
                    wilaya: userData.wilaya || '',
                    city: userData.city || '',
                    school_id: schoolId,
                    full_name: userData.full_name || '',
                    access_code: userData.access_code || '',
                    role: 'teacher'
                }
            }
        });

        if (error) {
            console.log("Supabase signUp error:", error);
            if (error.message.includes('already registered')) {
                throw new Error('Cette adresse e-mail est déjà utilisée.');
            }
            throw error;
        }

        const user = data.user;
        if (!user) throw new Error('Utilisateur non créé.');

        // Rattacher l'utilisateur à l'école (seulement si pas déjà créée par qqn)
        await supabase.from('schools').update({ created_by: user.id }).eq('id', schoolId).is('created_by', null);

        // Mettre à jour la table users avec le school_id
        const { error: userUpdateError } = await supabase
            .from('users')
            .upsert({
                id: user.id,
                email: user.email,
                full_name: userData.full_name || '',
                school_id: schoolId,
                city: userData.city,
                wilaya: userData.wilaya
            }, { onConflict: 'id' });

        if (userUpdateError) {
            console.error('Error updating users table:', userUpdateError);
        }

        // Associer les classes sélectionnées
        if (userData.selectedClasses && userData.selectedClasses.length > 0) {
            const now = new Date();
            const currentYear = now.getFullYear();
            const academicYear = now.getMonth() >= 8 
                ? `${currentYear}/${currentYear + 1}` 
                : `${currentYear - 1}/${currentYear}`;

            for (const className of userData.selectedClasses) {
                try {
                    // Try to find or create the class
                    const { data: cls, error: clsError } = await supabase
                        .from('classes')
                        .upsert({ 
                            school_id: schoolId, 
                            name: className, 
                            academic_year: academicYear 
                        }, { onConflict: 'school_id,academic_year,name' })
                        .select()
                        .single();

                    if (clsError) {
                        console.error(`Error finding/creating class ${className}:`, clsError);
                        continue;
                    }

                    if (cls) {
                        // Link teacher to class
                        await supabase
                            .from('teacher_classes')
                            .insert([{ 
                                user_id: user.id, 
                                class_id: cls.id 
                            }]);
                    }
                } catch (e) {
                    console.error(`Failed to link class ${className}:`, e);
                }
            }
        }

        return user;
    } catch (error) {
        console.error('Registration error:', error);
        throw error;
    }
}

const USER_LOCAL_KEYS = [
    'corrections-data',
    'corrections-export-config-v1',
    'corrections-remarks-overrides-v1',
    'corrections-teacher-remarks-library-v1',
    'summary-assignment-order',
    'corrections-last-user-id'
];

export function clearUserLocalData() {
    try {
        USER_LOCAL_KEYS.forEach(k => localStorage.removeItem(k));
        if (window.data) window.data = { students: [], assignments: [], grades: {} };
        if (typeof window.invalidateDashboardCache === 'function') {
            window.invalidateDashboardCache();
        }
    } catch (_) {}
}

export async function logout() {
    try {
        clearUserLocalData();
        await supabase.auth.signOut();
        document.cookie = "auth_token=; path=/; max-age=0; SameSite=Lax; Secure";
        window.location.href = '/login.html';
    } catch (error) {
        console.error('Logout error:', error);
    }
}

export async function checkAuth() {
    try {
        const { data: { session }, error } = await supabase.auth.getSession();
        
        if (error || !session) {
            // If we are on login or register page, don't redirect
            const path = window.location.pathname;
            if (path.includes('login.html') || path.includes('register.html')) {
                return null;
            }
            throw new Error('Not authenticated');
        }

        // Vérifier si le compte ou son établissement est bloqué par l'administrateur
        if (session.user && session.user.email !== 'oudjenaz31@gmail.com') {
            const { data: profile } = await supabase
                .from('users')
                .select('is_blocked, school_id')
                .eq('id', session.user.id)
                .maybeSingle();

            if (profile) {
                if (profile.is_blocked) {
                    await supabase.auth.signOut();
                    document.cookie = "auth_token=; path=/; max-age=0; SameSite=Lax; Secure";
                    alert("Votre compte enseignant a été suspendu par l'administration.");
                    window.location.href = '/login.html';
                    return null;
                }

                if (profile.school_id) {
                    const { data: school } = await supabase
                        .from('schools')
                        .select('is_blocked, name, block_reason')
                        .eq('id', profile.school_id)
                        .maybeSingle();

                    if (school && school.is_blocked) {
                        await supabase.auth.signOut();
                        document.cookie = "auth_token=; path=/; max-age=0; SameSite=Lax; Secure";
                        const motif = school.block_reason ? ` (Motif : ${school.block_reason})` : '';
                        alert(`L'accès pour l'établissement "${school.name}" est actuellement suspendu${motif}. Veuillez contacter la direction de votre établissement.`);
                        window.location.href = '/login.html';
                        return null;
                    }
                }
            }
        }
        
        return session.user;
    } catch (error) {
        console.error('CheckAuth error:', error);
        // Avoid infinite redirect loop
        const path = window.location.pathname;
        if (!path.includes('login.html') && !path.includes('register.html')) {
            window.location.href = '/login.html';
        }
        return null;
    }
}

export async function getSchools(params = {}) {
    try {
        // Use Supabase directly for schools if possible, or fallback to API
        // Using API for now to ensure consistency with existing logic if it filters specially
        const queryString = new URLSearchParams(params).toString();
        const url = `${SCHOOLS_API}${queryString ? `?${queryString}` : ''}`;
        const response = await fetch(url);
        if (!response.ok) throw new Error('Failed to fetch schools');
        const data = await response.json();
        return data.schools;
    } catch (error) {
        console.error(error);
        return [];
    }
}

export async function resetPassword(email) {
    try {
        const { error } = await supabase.auth.resetPasswordForEmail(email, {
            redirectTo: window.location.origin + '/reset-password.html',
        });
        if (error) throw error;
        return true;
    } catch (error) {
        console.error('Reset password error:', error);
        throw error;
    }
}
