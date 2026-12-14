-- ============================================================================
-- Migration 010 : Abonnements Web Push des élèves (PWA)
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.student_push_subscriptions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    student_id TEXT NOT NULL REFERENCES public.students(id) ON DELETE CASCADE,
    school_id UUID,
    class_name TEXT,
    endpoint TEXT NOT NULL UNIQUE,
    p256dh TEXT NOT NULL,
    auth TEXT NOT NULL,
    user_agent TEXT,
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_push_subs_student_id
    ON public.student_push_subscriptions(student_id);

CREATE INDEX IF NOT EXISTS idx_push_subs_school_class
    ON public.student_push_subscriptions(school_id, class_name);

ALTER TABLE public.student_push_subscriptions ENABLE ROW LEVEL SECURITY;
