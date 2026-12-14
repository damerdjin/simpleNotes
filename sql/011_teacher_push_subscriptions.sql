-- ============================================================================
-- Migration 011 : Abonnements Web Push des enseignants (Réclamations notes)
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.teacher_push_subscriptions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    endpoint TEXT NOT NULL UNIQUE,
    p256dh TEXT NOT NULL,
    auth TEXT NOT NULL,
    user_agent TEXT,
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_teacher_push_subs_user_id
    ON public.teacher_push_subscriptions(user_id);

ALTER TABLE public.teacher_push_subscriptions ENABLE ROW LEVEL SECURITY;
