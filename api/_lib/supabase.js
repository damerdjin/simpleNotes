import { createClient } from '@supabase/supabase-js';

const LOCALHOST_ORIGIN_RE = /^https?:\/\/(localhost|127\.0\.0\.1|\[::1\])(:\d+)?$/;
const VERCEL_PREVIEW_ORIGIN_RE = /^https:\/\/simple-notes(?:-[a-z0-9-]+)?\.vercel\.app$/;

function isAllowedOrigin(origin, req) {
  if (!origin) return false;

  if (LOCALHOST_ORIGIN_RE.test(origin) || VERCEL_PREVIEW_ORIGIN_RE.test(origin)) {
    return true;
  }

  const envOrigins = [
    process.env.VERCEL_URL ? `https://${process.env.VERCEL_URL}` : null,
    process.env.VERCEL_PROJECT_PRODUCTION_URL ? `https://${process.env.VERCEL_PROJECT_PRODUCTION_URL}` : null,
    process.env.VERCEL_BRANCH_URL ? `https://${process.env.VERCEL_BRANCH_URL}` : null,
    ...(process.env.ALLOWED_ORIGINS ? process.env.ALLOWED_ORIGINS.split(',').map((o) => o.trim()) : [])
  ].filter(Boolean);

  if (envOrigins.includes(origin)) {
    return true;
  }

  const host = req.headers.host;
  if (host && (origin === `https://${host}` || origin === `http://${host}`)) {
    return true;
  }

  return false;
}

// Restrict CORS to trusted Vercel and localhost origins
export const allowCors = (fn) => async (req, res) => {
  const origin = req.headers.origin;
  const originAllowed = isAllowedOrigin(origin, req);

  res.setHeader('Vary', 'Origin');

  if (origin && originAllowed) {
    res.setHeader('Access-Control-Allow-Credentials', 'true');
    res.setHeader('Access-Control-Allow-Origin', origin);
    res.setHeader('Access-Control-Allow-Methods', 'GET,OPTIONS,PATCH,DELETE,POST,PUT');
    res.setHeader(
      'Access-Control-Allow-Headers',
      'X-CSRF-Token, X-Requested-With, Accept, Accept-Version, Content-Length, Content-MD5, Content-Type, Date, X-Api-Version, Authorization'
    );
  }

  if (req.method === 'OPTIONS') {
    if (origin && !originAllowed) {
      return res.status(403).json({ error: 'Origin not allowed' });
    }
    res.status(200).end();
    return;
  }
  return await fn(req, res);
};

if (!process.env.SUPABASE_URL || !process.env.SUPABASE_SERVICE_ROLE_KEY) {
  // Warn but don't crash immediately, to allow build if envs are missing
  console.warn('Missing Supabase environment variables');
}

export const supabase = createClient(
  process.env.SUPABASE_URL || '',
  process.env.SUPABASE_SERVICE_ROLE_KEY || ''
);

