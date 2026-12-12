-- ============================================================================
-- Migration 009 : Signalements / Demandes de correction de notes (Élève -> Prof)
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.grade_reports (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    student_id TEXT NOT NULL REFERENCES public.students(id) ON DELETE CASCADE,
    assignment_id TEXT NOT NULL REFERENCES public.assignments(id) ON DELETE CASCADE,
    teacher_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    school_id UUID,
    academic_year TEXT NOT NULL,
    class_name TEXT NOT NULL,
    subject TEXT,
    assignment_name TEXT NOT NULL,
    reported_score NUMERIC NOT NULL,
    expected_score NUMERIC NOT NULL,
    score_max NUMERIC NOT NULL DEFAULT 20,
    student_comment TEXT,
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')),
    teacher_comment TEXT,
    resolved_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_grade_reports_teacher_status
    ON public.grade_reports(teacher_id, status, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_grade_reports_student_assignment
    ON public.grade_reports(student_id, assignment_id, status);

ALTER TABLE public.grade_reports ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Teachers can view their own grade reports" ON public.grade_reports;
CREATE POLICY "Teachers can view their own grade reports"
    ON public.grade_reports FOR SELECT
    USING (auth.uid() = teacher_id);

DROP POLICY IF EXISTS "Teachers can update their own grade reports" ON public.grade_reports;
CREATE POLICY "Teachers can update their own grade reports"
    ON public.grade_reports FOR UPDATE
    USING (auth.uid() = teacher_id)
    WITH CHECK (auth.uid() = teacher_id);
