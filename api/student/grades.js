import { supabase, allowCors } from '../_lib/supabase.js';
import { getJwtSecret, parseJsonBody } from '../_lib/utils.js';
import { getExerciseMaxPoints, hasAnyGradeForExercise, getStudentExerciseTotal } from '../../src/services/grades.service.js';
import jwt from 'jsonwebtoken';
import * as webpush from 'web-push';

async function notifyTeacherGradeReport(teacherId, { studentName, className, assignmentName, reportedScore, expectedScore, scoreMax }) {
    try {
        const publicKey = process.env.VAPID_PUBLIC_KEY;
        const privateKey = process.env.VAPID_PRIVATE_KEY;
        if (!publicKey || !privateKey || !teacherId) return;

        const { data: subs } = await supabase
            .from('teacher_push_subscriptions')
            .select('id, endpoint, p256dh, auth')
            .eq('user_id', teacherId);

        if (!subs || subs.length === 0) return;

        webpush.setVapidDetails('mailto:contact@simplenotes.dz', publicKey, privateKey);
        const payload = JSON.stringify({
            title: `Réclamation : ${studentName || 'Élève'} (${className || ''})`,
            body: `${assignmentName} : ${reportedScore} → ${expectedScore} / ${scoreMax}`,
            url: '/index.html'
        });

        const expiredIds = [];
        await Promise.allSettled(
            subs.map(async (sub) => {
                try {
                    await webpush.sendNotification(
                        { endpoint: sub.endpoint, keys: { p256dh: sub.p256dh, auth: sub.auth } },
                        payload
                    );
                } catch (err) {
                    if (err?.statusCode === 404 || err?.statusCode === 410) {
                        expiredIds.push(sub.id);
                    }
                }
            })
        );

        if (expiredIds.length > 0) {
            await supabase.from('teacher_push_subscriptions').delete().in('id', expiredIds);
        }
    } catch (_) {}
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
        const className = decoded.class_name;

        const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
        const resource = url.searchParams.get('resource');

        if (resource === 'reports') {
            return await handleGradeReports(req, studentId, res);
        }
        if (resource === 'push-subscribe') {
            return await handlePushSubscribe(req, studentId, res);
        }

        if (req.method !== 'GET') {
            return res.status(405).json({ error: 'Method not allowed' });
        }

        const isFinalGrades = url.searchParams.get('type') === 'final';
        const academicYear = (url.searchParams.get('academicYear') || '').trim();

        if (isFinalGrades) {
            return await handleFinalGrades(studentId, className, academicYear, res);
        }

        return await handleRegularGrades(studentId, academicYear, res);

    } catch (err) {
        console.error('Student grades fetch error:', err);
        if (err.name === 'JsonWebTokenError' || err.name === 'TokenExpiredError') {
            return res.status(401).json({ error: 'Session expirée ou invalide.' });
        }
        return res.status(500).json({ error: 'Erreur interne du serveur.' });
    }
}

const simplify = (str) => (str ? String(str).replace(/\s+/g, '').trim() : '');

function getCurrentAcademicYear() {
    const now = new Date();
    const month = now.getMonth() + 1;
    const yearNum = now.getFullYear();
    return month >= 9 ? `${yearNum}/${yearNum + 1}` : `${yearNum - 1}/${yearNum}`;
}

function sortStudentRecords(records) {
    return [...(records || [])].sort((a, b) => {
        const yCmp = String(b.academic_year || '').localeCompare(String(a.academic_year || ''));
        if (yCmp !== 0) return yCmp;
        const aActive = a.status === 'active' ? 1 : 0;
        const bActive = b.status === 'active' ? 1 : 0;
        if (bActive !== aActive) return bActive - aActive;
        return new Date(b.created_at || 0) - new Date(a.created_at || 0);
    });
}

async function resolveStudentRecords(studentId) {
    // 1. Tenter la RPC multi-années (si migration 007 appliquée)
    const { data: rpcRecords, error: rpcError } = await supabase
        .rpc('get_student_records_by_id', { p_student_id: studentId });

    if (!rpcError && Array.isArray(rpcRecords) && rpcRecords.length > 0) {
        return sortStudentRecords(rpcRecords);
    }

    // 2. Fallback via service_role : récupérer la fiche courante puis ses équivalents (nin + school_id)
    const { data: baseRow, error: baseError } = await supabase
        .from('students')
        .select('id, nin, school_id, academic_year, class_name, status, created_at')
        .eq('id', studentId)
        .maybeSingle();

    if (baseError || !baseRow) {
        return [];
    }

    const nin = baseRow.nin ? String(baseRow.nin).trim() : '';
    if (nin && baseRow.school_id) {
        const { data: allRows, error: allErr } = await supabase
            .from('students')
            .select('id, academic_year, class_name, status, created_at')
            .eq('nin', nin)
            .eq('school_id', baseRow.school_id);

        if (!allErr && Array.isArray(allRows) && allRows.length > 0) {
            return sortStudentRecords(allRows);
        }
    }

    return [baseRow];
}

async function handleGradeReports(req, studentId, res) {
    const records = await resolveStudentRecords(studentId);
    const recordIds = records.length > 0 ? [...new Set(records.map(r => r.id))] : [studentId];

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

        if (simplify(assignRow.academic_year) !== simplify(getCurrentAcademicYear())) {
            return res.status(403).json({ error: 'Les réclamations ne sont autorisées que pour l\'année scolaire en cours.' });
        }

        const scoreMax = Number(gradeRow.score_max) > 0 ? Number(gradeRow.score_max) : 20;
        if (expectedScore > scoreMax) {
            return res.status(400).json({ error: `La note ne peut pas dépasser ${scoreMax}.` });
        }

        const reportedScore = Number(gradeRow.score_final ?? 0);

        const { data: studentRow } = await supabase
            .from('students')
            .select('school_id, first_name, last_name')
            .eq('id', gradeRow.student_id)
            .maybeSingle();

        const studentFullName = studentRow
            ? `${studentRow.last_name || ''} ${studentRow.first_name || ''}`.trim()
            : '';

        const { data: existingReports } = await supabase
            .from('grade_reports')
            .select('id, status')
            .eq('student_id', gradeRow.student_id)
            .eq('assignment_id', assignmentId)
            .order('created_at', { ascending: false });

        const resolvedReport = (existingReports || []).find(r => r.status === 'approved' || r.status === 'rejected');
        if (resolvedReport) {
            return res.status(403).json({ error: 'Une décision a déjà été prise pour ce devoir. Nouvelle demande impossible.' });
        }

        const existingPending = (existingReports || []).find(r => r.status === 'pending');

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

            await notifyTeacherGradeReport(assignRow.user_id, {
                studentName: studentFullName,
                className: assignRow.class_name,
                assignmentName: assignRow.name || 'Devoir',
                reportedScore,
                expectedScore,
                scoreMax
            });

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

        await notifyTeacherGradeReport(assignRow.user_id, {
            studentName: studentFullName,
            className: assignRow.class_name,
            assignmentName: assignRow.name || 'Devoir',
            reportedScore,
            expectedScore,
            scoreMax
        });

        return res.status(201).json({ success: true, report: inserted });
    }

    return res.status(405).json({ error: 'Method not allowed' });
}

async function handlePushSubscribe(req, studentId, res) {
    if (req.method === 'GET') {
        return res.status(200).json({ publicKey: process.env.VAPID_PUBLIC_KEY || '' });
    }

    if (req.method === 'DELETE') {
        const body = parseJsonBody(req);
        const endpoint = String(body.endpoint || '').trim();
        if (!endpoint) return res.status(400).json({ error: 'Endpoint requis.' });

        await supabase
            .from('student_push_subscriptions')
            .delete()
            .eq('endpoint', endpoint)
            .eq('student_id', studentId);

        return res.status(200).json({ success: true });
    }

    if (req.method === 'POST') {
        const body = parseJsonBody(req);
        const sub = body.subscription || body;
        const endpoint = String(sub?.endpoint || '').trim();
        const p256dh = String(sub?.keys?.p256dh || '').trim();
        const auth = String(sub?.keys?.auth || '').trim();

        if (!endpoint || !p256dh || !auth) {
            return res.status(400).json({ error: 'Abonnement Push invalide.' });
        }

        const { data: stRow } = await supabase
            .from('students')
            .select('id, school_id, class_name')
            .eq('id', studentId)
            .maybeSingle();

        const { error } = await supabase
            .from('student_push_subscriptions')
            .upsert({
                student_id: studentId,
                school_id: stRow?.school_id || null,
                class_name: stRow?.class_name || null,
                endpoint,
                p256dh,
                auth,
                user_agent: String(req.headers['user-agent'] || '').slice(0, 250),
                updated_at: new Date().toISOString()
            }, { onConflict: 'endpoint' });

        if (error) {
            console.error('[Student Push] Upsert error:', error.message);
            return res.status(500).json({ error: 'Impossible d\'enregistrer l\'abonnement.' });
        }

        return res.status(200).json({ success: true });
    }

    return res.status(405).json({ error: 'Method not allowed' });
}

async function handleRegularGrades(studentId, requestedYear, res) {
    console.log(`[Student Grades] Récupération des notes multi-années pour studentId: ${studentId}`);

    const records = await resolveStudentRecords(studentId);
    const recordIds = records.length > 0 ? [...new Set(records.map(r => r.id))] : [studentId];
    const recordById = new Map(records.map(r => [r.id, r]));

    // Récupérer les notes visibles pour toutes les fiches annuelles de l'élève
    const rpcResults = await Promise.all(
        recordIds.map(async (sid) => {
            const { data, error } = await supabase
                .rpc('get_student_visible_grades', { p_student_id: sid });
            if (error) {
                console.error(`[Student Grades] RPC query error for ${sid}:`, error);
                return [];
            }
            return (data || []).map(row => ({
                ...row,
                _studentRecordYear: recordById.get(sid)?.academic_year || ''
            }));
        })
    );

    // Déduplication éventuelle par ID de note
    const seenGradeIds = new Set();
    const allRawGrades = [];
    for (const batch of rpcResults) {
        for (const g of batch) {
            if (!seenGradeIds.has(g.id)) {
                seenGradeIds.add(g.id);
                allRawGrades.push(g);
            }
        }
    }

    const realCurrentYear = getCurrentAcademicYear();
    const yearsMap = new Map();

    // Enregistrer toutes les années connues via les fiches élèves
    for (const rec of records) {
        const yearKey = (rec.academic_year || '').trim();
        if (!yearKey) continue;
        if (!yearsMap.has(yearKey)) {
            yearsMap.set(yearKey, {
                year: yearKey,
                className: rec.class_name || '',
                isCurrent: simplify(yearKey) === simplify(realCurrentYear),
                gradesCount: 0
            });
        } else if (rec.status === 'active' && rec.class_name && !yearsMap.get(yearKey).className) {
            yearsMap.get(yearKey).className = rec.class_name;
        }
    }

    // Compter les notes visibles par année et inclure toute année issue d'un devoir
    for (const g of allRawGrades) {
        const gradeYear = (g.academic_year || g._studentRecordYear || '').trim();
        if (!gradeYear) continue;

        let matchedEntry = yearsMap.get(gradeYear);
        if (!matchedEntry) {
            for (const [k, v] of yearsMap.entries()) {
                if (simplify(k) === simplify(gradeYear)) {
                    matchedEntry = v;
                    break;
                }
            }
        }

        if (!matchedEntry) {
            matchedEntry = {
                year: gradeYear,
                className: records[0]?.class_name || '',
                isCurrent: simplify(gradeYear) === simplify(realCurrentYear),
                gradesCount: 0
            };
            yearsMap.set(gradeYear, matchedEntry);
        }
        matchedEntry.gradesCount += 1;
    }

    const availableYears = [...yearsMap.values()].sort((a, b) => b.year.localeCompare(a.year));

    // Déterminer l'année active :
    // - Si demandée explicitement, utiliser l'année demandée (si elle existe dans yearsMap ou telle quelle)
    // - Sinon privilégier l'année scolaire en cours si l'élève y est inscrit, ou la plus récente
    let activeYear = '';
    if (requestedYear) {
        const found = availableYears.find(y => simplify(y.year) === simplify(requestedYear));
        activeYear = found ? found.year : requestedYear;
    } else {
        const currentEntry = availableYears.find(y => y.isCurrent);
        activeYear = currentEntry ? currentEntry.year : (availableYears[0]?.year || realCurrentYear);
    }

    const activeEntry = availableYears.find(y => simplify(y.year) === simplify(activeYear));
    const activeClassName = activeEntry?.className || records[0]?.class_name || '';

    const filteredRawGrades = activeYear
        ? allRawGrades.filter(g => simplify(g.academic_year || g._studentRecordYear) === simplify(activeYear))
        : allRawGrades;

    // Charger score_details et config des devoirs pour afficher le détail par exercice
    const gradeIds = [...new Set(filteredRawGrades.map(g => g.id).filter(Boolean))];
    const assignmentIds = [...new Set(filteredRawGrades.map(g => g.assignment_id).filter(Boolean))];
    const detailsMap = new Map();
    const configMap = new Map();

    if (gradeIds.length > 0 && assignmentIds.length > 0) {
        const [detailsRes, configsRes] = await Promise.all([
            supabase.from('grades').select('id, score_details').in('id', gradeIds),
            supabase.from('assignments').select('id, config').in('id', assignmentIds)
        ]);
        if (!detailsRes.error && Array.isArray(detailsRes.data)) {
            detailsRes.data.forEach(r => detailsMap.set(r.id, r.score_details || {}));
        }
        if (!configsRes.error && Array.isArray(configsRes.data)) {
            configsRes.data.forEach(r => configMap.set(r.id, r.config || {}));
        }
    }

    const formattedGrades = filteredRawGrades.map(g => {
        const scoreDetails = detailsMap.get(g.id) || {};
        const config = configMap.get(g.assignment_id) || {};
        const exercises = Array.isArray(config.exercises) ? config.exercises : [];
        const hasGlobalOverride = scoreDetails.global !== undefined && scoreDetails.global !== null && scoreDetails.global !== '';

        let exerciseBreakdown = [];
        if (!hasGlobalOverride && exercises.length > 0) {
            const isSingleTrivial = exercises.length === 1 && (!exercises[0].questions || exercises[0].questions.length === 0) && (!exercises[0].parts || exercises[0].parts.length === 0);
            if (!isSingleTrivial) {
                exerciseBreakdown = exercises
                    .map((ex, idx) => {
                        const max = getExerciseMaxPoints(ex);
                        const has = hasAnyGradeForExercise(scoreDetails, ex);
                        const score = has ? getStudentExerciseTotal(scoreDetails, ex) : null;
                        return {
                            name: (ex.name && ex.name !== 'Global') ? ex.name : `Exercice ${idx + 1}`,
                            score,
                            max
                        };
                    })
                    .filter(item => item.max > 0);
            }
        }

        return {
            id: g.id,
            score_final: g.score_final,
            score_max: g.score_max,
            updated_at: g.updated_at,
            grade_date: g.grade_date,
            comments: g.comments,
            class_avg: g.class_avg,
            class_max: g.class_max,
            class_min: g.class_min,
            exercise_breakdown: exerciseBreakdown,
            assignments: {
                id: g.assignment_id,
                name: g.assignment_name,
                subject: g.assignment_subject,
                trimester: g.assignment_trimester,
                academic_year: g.academic_year || g._studentRecordYear || activeYear,
                type: g.assignment_type || 'devoir',
                is_visible: true
            }
        };
    });

    return res.status(200).json({
        success: true,
        activeYear,
        activeClassName,
        availableYears,
        grades: formattedGrades
    });
}

function computeDevoirGroup(cfg, gradeMap, assignMap, groupKey) {
    const group = cfg[groupKey];
    if (!group || !group.assignmentIds || group.assignmentIds.length === 0) return null;

    const outMax = cfg.out_max || 20;
    const normalize = group.normalize !== false;
    const targetMax = group.targetMax || outMax;
    const combine = group.combine || 'sum';

    const ids = group.assignmentIds.filter(Boolean);
    if (ids.length === 0) return null;

    const entries = ids.map(id => {
        const grade = gradeMap[id];
        if (!grade || grade.score_final == null || grade.score_max == null || grade.score_max <= 0) return null;
        return { score: grade.score_final, max: grade.score_max };
    }).filter(e => e !== null);

    if (entries.length === 0) return null;

    if (combine === 'avg') {
        if (normalize) {
            const percents = entries.map(e => e.score / e.max);
            const avgP = percents.reduce((s, p) => s + p, 0) / percents.length;
            return avgP * targetMax;
        }
        return entries.reduce((s, e) => s + e.score, 0) / entries.length;
    }

    if (combine === 'max') {
        if (normalize) {
            const percents = entries.map(e => e.score / e.max);
            const maxP = Math.max(...percents);
            return maxP * targetMax;
        }
        return Math.max(...entries.map(e => e.score));
    }

    // sum (default)
    const sumScore = entries.reduce((s, e) => s + e.score, 0);
    const sumMax = entries.reduce((s, e) => s + e.max, 0);
    if (normalize && sumMax > 0) return (sumScore / sumMax) * targetMax;
    return sumScore;
}

function computeDevoirFinal(cfg, gradeMap, assignMap) {
    const d1 = computeDevoirGroup(cfg, gradeMap, assignMap, 'devoir1_config');
    const d2 = computeDevoirGroup(cfg, gradeMap, assignMap, 'devoir2_config');
    if (d1 === null && d2 === null) return null;
    if (d1 !== null && d2 !== null) return (d1 + d2) / 2;
    return d1 !== null ? d1 : d2;
}

function normalizeScore(grade, outMax) {
    if (!grade || grade.score_final == null || grade.score_max == null || grade.score_max <= 0) return null;
    return (grade.score_final / grade.score_max) * (outMax || 20);
}

async function handleFinalGrades(studentId, fallbackClassName, academicYear, res) {
    const records = await resolveStudentRecords(studentId);
    const realCurrentYear = getCurrentAcademicYear();

    if (!academicYear) {
        const currentRec = records.find(r => simplify(r.academic_year) === simplify(realCurrentYear));
        academicYear = currentRec?.academic_year || records[0]?.academic_year || '';
    }

    const matchingRecords = records.filter(r => simplify(r.academic_year) === simplify(academicYear));
    const targetStudentIds = matchingRecords.length > 0
        ? [...new Set(matchingRecords.map(r => r.id))]
        : [studentId];
    const targetClassNames = matchingRecords.length > 0
        ? [...new Set(matchingRecords.map(r => r.class_name).filter(Boolean))]
        : [fallbackClassName].filter(Boolean);

    const normalizedYear = academicYear ? academicYear.trim() : '';
    const targetClassSet = new Set(targetClassNames.map(simplify).filter(Boolean));

    console.log(`[Student Final Grades] Recherche configs pour studentId: ${studentId}, year: ${normalizedYear}`);

    if (targetClassSet.size === 0 || !normalizedYear) {
        return res.status(200).json({ success: true, finalGrades: [] });
    }

    // 1. Récupérer les configurations publiées
    const { data: allConfigs, error: configsError } = await supabase
        .from('grade_calculation_configs')
        .select('*')
        .eq('is_published', true);

    if (configsError) {
        console.error('[Student Final Grades] Configs error:', configsError);
        return res.status(500).json({ error: 'Erreur lors de la récupération des configurations.' });
    }

    const targetYearSimple = simplify(normalizedYear);
    const configs = (allConfigs || []).filter(c =>
        targetClassSet.has(simplify(c.class_name)) &&
        simplify(c.academic_year) === targetYearSimple
    );

    if (!configs || configs.length === 0) {
        return res.status(200).json({ success: true, finalGrades: [] });
    }

    // 2. Collecter tous les IDs de devoirs des configs retenues
    const allAssignmentIds = new Set();
    configs.forEach(cfg => {
        if (cfg.cc_assignment_id) allAssignmentIds.add(cfg.cc_assignment_id);
        if (cfg.tp_assignment_id) allAssignmentIds.add(cfg.tp_assignment_id);
        if (cfg.comp_assignment_id) allAssignmentIds.add(cfg.comp_assignment_id);

        const d1 = cfg.devoir1_config;
        if (d1 && d1.assignmentIds) d1.assignmentIds.forEach(id => allAssignmentIds.add(id));

        const d2 = cfg.devoir2_config;
        if (d2 && d2.assignmentIds) d2.assignmentIds.forEach(id => allAssignmentIds.add(id));
    });

    const assignmentIds = [...allAssignmentIds].filter(Boolean);
    if (assignmentIds.length === 0) {
        return res.status(200).json({ success: true, finalGrades: [] });
    }

    // 3. Récupérer les matières des devoirs
    const { data: assignments, error: assignErr } = await supabase
        .from('assignments')
        .select('id, subject')
        .in('id', assignmentIds);

    if (assignErr) console.error('[Student Final Grades] Error fetching assignments:', assignErr);

    const assignMap = {};
    (assignments || []).forEach(a => {
        assignMap[a.id] = a;
    });

    // 4. Récupérer les notes de l'élève (toutes fiches éventuelles de l'année ciblée)
    const { data: grades, error: gradesErr } = await supabase
        .from('grades')
        .select('assignment_id, score_final, score_max')
        .in('student_id', targetStudentIds)
        .in('assignment_id', assignmentIds);

    if (gradesErr) console.error('[Student Final Grades] Error fetching grades:', gradesErr);

    const gradeMap = {};
    (grades || []).forEach(g => {
        gradeMap[g.assignment_id] = g;
    });

    // 5. Calculer les moyennes pour chaque matière publiée
    const results = configs.map(cfg => {
        const outMax = cfg.out_max || 20;

        const ccScore = normalizeScore(gradeMap[cfg.cc_assignment_id], outMax);
        const tpScore = cfg.tp_assignment_id ? normalizeScore(gradeMap[cfg.tp_assignment_id], outMax) : null;
        const compScore = normalizeScore(gradeMap[cfg.comp_assignment_id], outMax);
        const devoirScore = computeDevoirFinal(cfg, gradeMap, assignMap);

        let subject = cfg.subject || '';
        if (!subject) {
            const subjectAssign = assignMap[cfg.comp_assignment_id] || assignMap[cfg.cc_assignment_id] || assignMap[cfg.tp_assignment_id] || null;
            subject = subjectAssign?.subject || '';
        }

        let moyenne = null;
        const hasTP = !!cfg.tp_assignment_id;
        if (ccScore !== null && devoirScore !== null && compScore !== null && (!hasTP || tpScore !== null)) {
            if (hasTP) {
                moyenne = (devoirScore + ccScore + tpScore + 2 * compScore) / 5;
            } else {
                moyenne = (devoirScore + ccScore + 2 * compScore) / 4;
            }
        }

        return {
            trimester: cfg.trimester || 'T1',
            class_name: cfg.class_name || targetClassNames[0] || fallbackClassName,
            subject: subject,
            academic_year: normalizedYear,
            cc_score: ccScore !== null ? Math.round(ccScore * 100) / 100 : null,
            tp_score: tpScore !== null ? Math.round(tpScore * 100) / 100 : null,
            comp_score: compScore !== null ? Math.round(compScore * 100) / 100 : null,
            devoir_score: devoirScore !== null ? Math.round(devoirScore * 100) / 100 : null,
            moyenne: moyenne !== null ? Math.round(moyenne * 100) / 100 : null,
            observation: '',
            advice: '',
            updated_at: new Date().toISOString()
        };
    }).filter(r => r.cc_score !== null || r.devoir_score !== null || r.comp_score !== null);

    return res.status(200).json({
        success: true,
        finalGrades: results
    });
}

export default allowCors(handler);