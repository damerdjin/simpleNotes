-- ============================================================================
-- Migration 008 : Suivi de la dernière connexion élève (last_login_at)
-- ============================================================================

ALTER TABLE public.students
ADD COLUMN IF NOT EXISTS last_login_at TIMESTAMPTZ;
