import { supabase, allowCors } from '../_lib/supabase.js';
import { getJwtSecret, parseJsonBody } from '../_lib/utils.js';
import jwt from 'jsonwebtoken';

async function resolveStudentRecordIds(studentId) {
    const { data: rpcRecords, error: rpcError } = await supabase
        .rpc('get_student_records_by_id', { p_student_id: studentId });

    if (!rpcError && Array.isArray(rpcRecords) && rpcRecords.length > 0) {
        return [...new Set(rpcRecords.map(r => r.id))];
    }

    const { data: baseRow } = await supabase
        .from('students')
        .select('id, nin, school_id')
        .eq('id', studentId)
        .maybeSingle();

    if (!baseRow) return [studentId];

    const nin = baseRow.nin ? String(baseRow.nin).trim() : '';
    if (nin && baseRow.school_id) {
        const { data: allRows } = await supabase
            .from('students')
            .select('id')
            .eq('nin', nin)
            .eq('school_id', baseRow.school_id);

        if (Array.isArray(allRows) && allRows.length > 0) {
            return [...new Set(allRows.map(r => r.id))];
        }
    }

    return [baseRow.id];
}

async function handler(req, res) {
    try {
        const authHeader = req.headers.authorization;
        let token = '';

        if (authHeader && authHeader.startsWith('Bearer ')) {
            token = authHeader.substring(7);
        } else if (req.cookies && req.cookies.student_token) {
            token = req.cookies.student_token;
        }

        if (!token) {
            return res.status(401).json({ error: 'Non autorisé.' });
        }

        const decoded = jwt.verify(token, getJwtSecret());
        if (decoded.role !== 'student') {
            return res.status(403).json({ error: 'Accès refusé.' });
        }

        const studentId = decoded.id;
        const recordIds = await resolveStudentRecordIds(studentId);

        if (req.method === 'GET') {
            const { data, error } = await supabase
                .from('grade_reports')
                .select('id, student_id, assignment_id, assignment_name, subject, reported_score, expected_score, score_max, student_comment, status, teacher_comment, resolved_at, created_at, updated_at')
                .in('student_id', recordIds)
                .order('created_at', { ascending: false });

            if (error) {
                console.error('[Student Grade Reports] GET error:', error.message);
                return res.status(500).json({ error: 'Erreur lors du chargement des signalements.' });
            }

            return res.status(200).json({ reports: data || [] });
        }

        if (req.method === 'POST') {
            const body = parseJsonBody(req);
            const assignmentId = String(body.assignmentId || '').trim();
            const expectedScore = Number(String(body.expectedScore ?? '').replace(',', '.'));
            const studentComment = String(body.comment || '').trim().slice(0, 250);

            if (!assignmentId) {
                return res.status(400).json({ error: 'Devoir requis.' });
            }
            if (!Number.isFinite(expectedScore) || expectedScore < 0) {
                return res.status(400).json({ error: 'Note attendue invalide.' });
            }

            // Vérifier que l'élève possède bien une note visible pour ce devoir
            const { data: gradeRow, error: gradeErr } = await supabase
                .from('grades')
                .select('id, student_id, assignment_id, score_final, score_max')
                .in('student_id', recordIds)
                .eq('assignment_id', assignmentId)
                .maybeSingle();

            if (gradeErr || !gradeRow) {
                return res.status(404).json({ error: 'Note introuvable pour cet élève.' });
            }

            const { data: assignRow, error: assignErr } = await supabase
                .from('assignments')
                .select('id, user_id, academic_year, class_name, subject, name, is_visible')
                .eq('id', assignmentId)
                .maybeSingle();

            if (assignErr || !assignRow || !assignRow.is_visible) {
                return res.status(403).json({ error: 'Ce devoir n\'est pas accessible.' });
            }

            const scoreMax = Number(gradeRow.score_max) > 0 ? Number(gradeRow.score_max) : 20;
            if (expectedScore > scoreMax) {
                return res.status(400).json({ error: `La note ne peut pas dépasser ${scoreMax}.` });
            }

            const reportedScore = Number(gradeRow.score_final ?? 0);

            const { data: studentRow } = await supabase
                .from('students')
                .select('school_id')
                .eq('id', gradeRow.student_id)
                .maybeSingle();

            // Vérifier s'il existe déjà un signalement en attente sur ce devoir
            const { data: existingPending } = await supabase
                .from('grade_reports')
                .select('id')
                .eq('student_id', gradeRow.student_id)
                .eq('assignment_id', assignmentId)
                .eq('status', 'pending')
                .maybeSingle();

            if (existingPending) {
                const { data: updated, error: updateErr } = await supabase
                    .from('grade_reports')
                    .update({
                        reported_score: reportedScore,
                        expected_score: expectedScore,
                        score_max: scoreMax,
                        student_comment: studentComment || null,
                        updated_at: new Date().toISOString()
                    })
                    .eq('id', existingPending.id)
                    .select()
                    .single();

                if (updateErr) {
                    console.error('[Student Grade Reports] UPDATE error:', updateErr.message);
                    return res.status(500).json({ error: 'Erreur lors de la mise à jour du signalement.' });
                }

                return res.status(200).json({ success: true, report: updated });
            }

            const { data: inserted, error: insertErr } = await supabase
                .from('grade_reports')
                .insert({
                    student_id: gradeRow.student_id,
                    assignment_id: assignmentId,
                    teacher_id: assignRow.user_id,
                    school_id: studentRow?.school_id || null,
                    academic_year: assignRow.academic_year,
                    class_name: assignRow.class_name,
                    subject: assignRow.subject || null,
                    assignment_name: assignRow.name || 'Devoir',
                    reported_score: reportedScore,
                    expected_score: expectedScore,
                    score_max: scoreMax,
                    student_comment: studentComment || null,
                    status: 'pending'
                })
                .select()
                .single();

            if (insertErr) {
                console.error('[Student Grade Reports] INSERT error:', insertErr.message);
                return res.status(500).json({ error: 'Erreur lors de l\'envoi du signalement.' });
            }

            return res.status(201).json({ success: true, report: inserted });
        }

        return res.status(405).json({ error: 'Method not allowed' });
    } catch (err) {
        console.error('Student grade reports error:', err);
        if (err.name === 'JsonWebTokenError' || err.name === 'TokenExpiredError') {
            return res.status(401).json({ error: 'Session expirée ou invalide.' });
        }
        return res.status(500).json({ error: 'Erreur interne du serveur.' });
    }
}

export default allowCors(handler);
