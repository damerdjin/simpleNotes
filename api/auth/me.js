import { supabase, allowCors } from '../_lib/supabase.js';
import { getUserIdFromRequest, parseJsonBody } from '../_lib/utils.js';
import { asyncHandler } from '../_lib/errorHandler.js';
import * as webpush from 'web-push';

async function resolveTeacherId(req) {
  const authHeader = req.headers.authorization;
  if (authHeader && authHeader.startsWith('Bearer ')) {
    const token = authHeader.substring(7).trim();
    if (token) {
      const { data, error } = await supabase.auth.getUser(token);
      if (!error && data?.user?.id) return data.user.id;
    }
  }
  return await getUserIdFromRequest(req);
}

async function handlePushNotify(req, res) {
  const userId = await resolveTeacherId(req);
  if (!userId) {
    return res.status(401).json({ error: 'Not authenticated' });
  }

  const publicKey = process.env.VAPID_PUBLIC_KEY;
  const privateKey = process.env.VAPID_PRIVATE_KEY;
  if (!publicKey || !privateKey) {
    return res.status(200).json({ sent: 0, skipped: true });
  }

  const body = parseJsonBody(req);
  const targetStudentId = String(body.targetStudentId || '').trim();
  const className = String(body.className || '').trim();
  const title = String(body.title || 'SimpleNotes').slice(0, 120);
  const message = String(body.body || 'Nouvelle mise à jour disponible.').slice(0, 240);
  const targetUrl = String(body.url || '/student-dashboard.html').slice(0, 200);

  if (!targetStudentId && !className) {
    return res.status(400).json({ error: 'Cible requise.' });
  }

  const { data: teacherRow } = await supabase
    .from('users')
    .select('school_id')
    .eq('id', userId)
    .maybeSingle();

  let subs = [];
  if (targetStudentId) {
    const { data } = await supabase
      .from('student_push_subscriptions')
      .select('id, endpoint, p256dh, auth')
      .eq('student_id', targetStudentId);
    subs = data || [];
  } else if (className) {
    let stQuery = supabase
      .from('students')
      .select('id')
      .eq('class_name', className)
      .neq('status', 'archived');
    if (teacherRow?.school_id) {
      stQuery = stQuery.eq('school_id', teacherRow.school_id);
    } else {
      stQuery = stQuery.eq('user_id', userId);
    }
    const { data: students } = await stQuery;
    const studentIds = [...new Set((students || []).map(s => s.id).filter(Boolean))];
    if (studentIds.length > 0) {
      const { data } = await supabase
        .from('student_push_subscriptions')
        .select('id, endpoint, p256dh, auth')
        .in('student_id', studentIds);
      subs = data || [];
    }
  }

  if (subs.length === 0) {
    return res.status(200).json({ sent: 0 });
  }

  webpush.setVapidDetails('mailto:contact@simplenotes.dz', publicKey, privateKey);
  const payload = JSON.stringify({ title, body: message, url: targetUrl });

  let sent = 0;
  const expiredIds = [];

  await Promise.allSettled(
    subs.map(async (sub) => {
      try {
        await webpush.sendNotification(
          { endpoint: sub.endpoint, keys: { p256dh: sub.p256dh, auth: sub.auth } },
          payload
        );
        sent++;
      } catch (err) {
        if (err?.statusCode === 404 || err?.statusCode === 410) {
          expiredIds.push(sub.id);
        }
      }
    })
  );

  if (expiredIds.length > 0) {
    await supabase.from('student_push_subscriptions').delete().in('id', expiredIds);
  }

  return res.status(200).json({ sent, total: subs.length });
}

async function handleTeacherPushSubscribe(req, res) {
  const userId = await resolveTeacherId(req);
  if (!userId) {
    return res.status(401).json({ error: 'Not authenticated' });
  }

  if (req.method === 'GET') {
    return res.status(200).json({ publicKey: process.env.VAPID_PUBLIC_KEY || '' });
  }

  if (req.method === 'DELETE') {
    const body = parseJsonBody(req);
    const endpoint = String(body.endpoint || '').trim();
    if (!endpoint) return res.status(400).json({ error: 'Endpoint requis.' });

    await supabase
      .from('teacher_push_subscriptions')
      .delete()
      .eq('endpoint', endpoint)
      .eq('user_id', userId);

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

    const { error } = await supabase
      .from('teacher_push_subscriptions')
      .upsert({
        user_id: userId,
        endpoint,
        p256dh,
        auth,
        user_agent: String(req.headers['user-agent'] || '').slice(0, 250),
        updated_at: new Date().toISOString()
      }, { onConflict: 'endpoint' });

    if (error) {
      console.error('[Teacher Push] Upsert error:', error.message);
      return res.status(500).json({ error: 'Impossible d\'enregistrer l\'abonnement.' });
    }

    return res.status(200).json({ success: true });
  }

  return res.status(405).json({ error: 'Method not allowed' });
}

const handler = async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  const action = url.searchParams.get('action');
  if (req.method === 'POST' && action === 'push-notify') {
    return await handlePushNotify(req, res);
  }
  if (action === 'push-subscribe') {
    return await handleTeacherPushSubscribe(req, res);
  }

  if (req.method !== 'GET') {
    return res.status(405).json({ error: 'Method not allowed' });
  }

  const userId = await getUserIdFromRequest(req);

  if (!userId) {
    return res.status(401).json({ error: 'Not authenticated' });
  }

  const { data: user, error } = await supabase
    .from('users')
    .select('id, email, created_at')
    .eq('id', userId)
    .single();

  if (error || !user) {
    return res.status(401).json({ error: 'User not found' });
  }

  return res.status(200).json({ user });
};

export default allowCors(asyncHandler(handler));

