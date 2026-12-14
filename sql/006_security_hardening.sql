-- ==============================================================================
-- MIGRATION 006 : DURCISSEMENT SÉCURITÉ (RPC SECURITY DEFINER & RLS)
-- À exécuter dans l'éditeur SQL de Supabase.
-- ==============================================================================

-- ==============================================================================
-- 1. VERROUILLAGE DES FONCTIONS SECURITY DEFINER (search_path + REVOKE/GRANT)
-- ==============================================================================

-- A. check_student_login(TEXT)
ALTER FUNCTION public.check_student_login(TEXT)
    SET search_path = public;
REVOKE ALL ON FUNCTION public.check_student_login(TEXT)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.check_student_login(TEXT)
    TO service_role;

-- B. get_student_visible_grades(TEXT)
ALTER FUNCTION public.get_student_visible_grades(TEXT)
    SET search_path = public;
REVOKE ALL ON FUNCTION public.get_student_visible_grades(TEXT)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_student_visible_grades(TEXT)
    TO service_role;

-- C. update_student_password(TEXT, TEXT)
ALTER FUNCTION public.update_student_password(TEXT, TEXT)
    SET search_path = public;
REVOKE ALL ON FUNCTION public.update_student_password(TEXT, TEXT)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.update_student_password(TEXT, TEXT)
    TO service_role;

-- D. get_student_auth_info(TEXT)
ALTER FUNCTION public.get_student_auth_info(TEXT)
    SET search_path = public;
REVOKE ALL ON FUNCTION public.get_student_auth_info(TEXT)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_student_auth_info(TEXT)
    TO service_role;

-- E. track_user_first_login() (fonction trigger sur auth.users)
ALTER FUNCTION public.track_user_first_login()
    SET search_path = public;
REVOKE ALL ON FUNCTION public.track_user_first_login()
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.track_user_first_login()
    TO service_role;


-- ==============================================================================
-- 2. REMPLACEMENT DES POLITIQUES RLS BASÉES SUR user_metadata ->> 'school_id'
--    Vérification d'appartenance via public.users (auth.uid())
-- ==============================================================================

-- A. Table public.classes
DROP POLICY IF EXISTS "Users can create classes in their school" ON public.classes;
DROP POLICY IF EXISTS "Users can view classes in their school" ON public.classes;
DROP POLICY IF EXISTS "Users can see classes of their school" ON public.classes;

CREATE POLICY "Users can view classes in their school"
    ON public.classes
    FOR SELECT
    USING (
        EXISTS (
            SELECT 1
            FROM public.users u
            WHERE u.id = auth.uid()
              AND u.school_id IS NOT NULL
              AND u.school_id = classes.school_id
        )
    );

CREATE POLICY "Users can create classes in their school"
    ON public.classes
    FOR INSERT
    WITH CHECK (
        EXISTS (
            SELECT 1
            FROM public.users u
            WHERE u.id = auth.uid()
              AND u.school_id IS NOT NULL
              AND u.school_id = classes.school_id
        )
    );

-- B. Table public.students
DROP POLICY IF EXISTS "Users can see students of their school" ON public.students;
DROP POLICY IF EXISTS "Users can manage students of their school" ON public.students;

CREATE POLICY "Users can manage students of their school"
    ON public.students
    FOR ALL
    USING (
        EXISTS (
            SELECT 1
            FROM public.users u
            WHERE u.id = auth.uid()
              AND u.school_id IS NOT NULL
              AND u.school_id = students.school_id
        )
    )
    WITH CHECK (
        EXISTS (
            SELECT 1
            FROM public.users u
            WHERE u.id = auth.uid()
              AND u.school_id IS NOT NULL
              AND u.school_id = students.school_id
        )
    );
