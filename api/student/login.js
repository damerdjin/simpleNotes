import { supabase, allowCors } from '../_lib/supabase.js';
import { getJwtSecret, parseJsonBody } from '../_lib/utils.js';
import jwt from 'jsonwebtoken';
import cookie from 'cookie';
import bcrypt from 'bcryptjs';

async function handler(req, res) {
    console.log('[API Student Login] Requête reçue');
    if (req.method !== 'POST') {
        return res.status(405).json({ error: 'Method not allowed' });
    }

    try {
        const { nin, password } = parseJsonBody(req);

        if (!nin || !password) {
            return res.status(400).json({ error: 'NIN et mot de passe requis.' });
        }

        // Recherche de l'élève via la fonction RPC sécurisée (qui bypass le RLS)
        const { data: students, error } = await supabase
            .rpc('check_student_login', { p_nin: nin });

        if (error) {
            console.error('[Student Login] Erreur RPC:', error.message);
            return res.status(500).json({ error: 'Erreur lors de la recherche des identifiants.' });
        }

        if (!students || students.length === 0) {
            console.log('[Student Login] Aucun élève trouvé pour ce NIN.');
            return res.status(401).json({ error: 'Identifiants incorrects.' });
        }

        let student = students[0];

        let previousLastLoginAt = null;

        // Résolution multi-années : privilégier la fiche de l'année scolaire la plus récente
        // et hériter d'un mot de passe personnalisé défini sur une année précédente du même établissement.
        if (student.school_id) {
            const { data: allYearRows, error: yearRowsErr } = await supabase
                .from('students')
                .select('id, first_name, last_name, class_name, academic_year, birthdate, school_id, custom_password, status, created_at, last_login_at')
                .eq('nin', String(nin).trim())
                .eq('school_id', student.school_id)
                .order('academic_year', { ascending: false })
                .order('created_at', { ascending: false });

            if (!yearRowsErr && allYearRows && allYearRows.length > 0) {
                const sorted = [...allYearRows].sort((a, b) => {
                    const yCmp = String(b.academic_year || '').localeCompare(String(a.academic_year || ''));
                    if (yCmp !== 0) return yCmp;
                    const aActive = a.status === 'active' ? 1 : 0;
                    const bActive = b.status === 'active' ? 1 : 0;
                    if (bActive !== aActive) return bActive - aActive;
                    return new Date(b.created_at || 0) - new Date(a.created_at || 0);
                });
                const latest = sorted[0];
                const inheritedPwd = latest.custom_password || sorted.find(r => r.custom_password)?.custom_password || null;
                previousLastLoginAt = sorted
                    .map(r => r.last_login_at)
                    .filter(Boolean)
                    .sort((a, b) => new Date(b) - new Date(a))[0] || null;
                student = { ...latest, custom_password: inheritedPwd };
            }
        }

        let isAuthenticated = false;

        // Si l'élève a défini un mot de passe personnalisé
        if (student.custom_password) {
            // Vérification avec bcrypt
            isAuthenticated = await bcrypt.compare(password, student.custom_password);
            if (!isAuthenticated) {
                console.log('[Student Login] Mot de passe personnalisé incorrect.');
            }
        } else {
            // Pas de mot de passe personnalisé, on utilise la date de naissance (format AAAAMMJJ)
            if (password.length !== 8 || isNaN(Number(password))) {
                return res.status(400).json({ error: 'Le mot de passe par défaut doit être au format AAAAMMJJ.' });
            }

            const year = password.substring(0, 4);
            const month = password.substring(4, 6);
            const day = password.substring(6, 8);
            const formattedBirthdate = `${day}/${month}/${year}`;

            isAuthenticated = student.birthdate === formattedBirthdate;

            if (!isAuthenticated && student.birthdate) {
                const parts = student.birthdate.split('/');
                if (parts.length === 3) {
                    const dbDay = String(parts[0]).padStart(2, '0');
                    const dbMonth = String(parts[1]).padStart(2, '0');
                    const dbYear = parts[2];
                    const normalizedDbDate = `${dbDay}/${dbMonth}/${dbYear}`;
                    isAuthenticated = normalizedDbDate === formattedBirthdate;
                }
            }

            if (!isAuthenticated) {
                console.log('[Student Login] Le mot de passe (date de naissance) ne correspond pas.');
            }
        }

        if (!isAuthenticated) {
            return res.status(401).json({ error: 'Identifiants incorrects.' });
        }

        console.log('[Student Login] Authentification réussie !');

        // Enregistrer la date de connexion actuelle (tout en renvoyant l'ancienne)
        const { error: lastLoginErr } = await supabase
            .from('students')
            .update({ last_login_at: new Date().toISOString() })
            .eq('id', student.id);
        if (lastLoginErr) {
            console.warn('[Student Login] Impossible de mettre à jour last_login_at:', lastLoginErr.message);
        }

        // Créer un token
        const token = jwt.sign(
            {
                id: student.id,
                role: 'student',
                name: `${student.last_name} ${student.first_name}`,
                class_name: student.class_name
            },
            getJwtSecret(),
            { expiresIn: '30d' }
        );

        // Définir un cookie HTTP-only pour plus de sécurité (optionnel, mais recommandé)
        res.setHeader('Set-Cookie', cookie.serialize('student_token', token, {
            httpOnly: true,
            secure: process.env.NODE_ENV === 'production',
            maxAge: 60 * 60 * 24 * 30, // 30 days
            path: '/',
            sameSite: 'lax'
        }));

        return res.status(200).json({
            success: true,
            student: {
                id: student.id,
                name: `${student.last_name} ${student.first_name}`,
                className: student.class_name,
                academicYear: student.academic_year,
                lastLoginAt: previousLastLoginAt
            },
            token // Retourné pour usage localStorage au cas où
        });

    } catch (err) {
        console.error('Student login error:', err);
        return res.status(500).json({ error: 'Erreur interne du serveur.' });
    }
}

export default allowCors(handler);