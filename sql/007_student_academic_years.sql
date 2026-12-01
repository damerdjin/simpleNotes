-- ==============================================================================
-- MIGRATION 007 : SUPPORT MULTI-ANNÉES SCOLAIRES POUR L'ESPACE ÉLÈVE
-- À exécuter dans l'éditeur SQL de Supabase.
-- ==============================================================================

-- 1. Index de performance pour la recherche multi-années par NIN et établissement
CREATE INDEX IF NOT EXISTS idx_students_nin_school
    ON public.students (nin, school_id)
    WHERE nin IS NOT NULL;

-- 2. check_student_login(TEXT)
--    Priorise l'année scolaire la plus récente (puis statut actif),
--    et hérite du custom_password défini sur une autre année du même élève/établissement.
DROP FUNCTION IF EXISTS public.check_student_login(TEXT);
CREATE OR REPLACE FUNCTION public.check_student_login(p_nin TEXT)
RETURNS TABLE(
    id TEXT,
    first_name TEXT,
    last_name TEXT,
    class_name TEXT,
    academic_year TEXT,
    birthdate TEXT,
    school_id UUID,
    custom_password TEXT
)
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    RETURN QUERY
    SELECT
        s.id,
        s.first_name,
        s.last_name,
        s.class_name,
        s.academic_year,
        s.birthdate,
        s.school_id,
        COALESCE(
            s.custom_password,
            (
                SELECT s2.custom_password
                FROM public.students s2
                WHERE NULLIF(TRIM(s2.nin), '') = NULLIF(TRIM(s.nin), '')
                  AND s2.school_id = s.school_id
                  AND s2.custom_password IS NOT NULL
                ORDER BY s2.academic_year DESC, s2.updated_at DESC
                LIMIT 1
            )
        ) AS custom_password
    FROM public.students s
    WHERE NULLIF(TRIM(s.nin), '') = NULLIF(TRIM(p_nin), '')
      AND s.school_id IS NOT NULL
    ORDER BY
        s.academic_year DESC,
        (s.status = 'active') DESC,
        s.created_at DESC
    LIMIT 1;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION public.check_student_login(TEXT)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.check_student_login(TEXT)
    TO service_role;

-- 3. get_student_auth_info(TEXT)
--    Résout également un custom_password défini sur une année précédente du même élève/établissement.
CREATE OR REPLACE FUNCTION public.get_student_auth_info(p_student_id TEXT)
RETURNS TABLE(
    id TEXT,
    birthdate TEXT,
    custom_password TEXT
)
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    RETURN QUERY
    SELECT
        s.id,
        s.birthdate,
        COALESCE(
            s.custom_password,
            (
                SELECT s2.custom_password
                FROM public.students s2
                WHERE NULLIF(TRIM(s2.nin), '') IS NOT NULL
                  AND NULLIF(TRIM(s2.nin), '') = NULLIF(TRIM(s.nin), '')
                  AND s2.school_id IS NOT NULL
                  AND s2.school_id = s.school_id
                  AND s2.custom_password IS NOT NULL
                ORDER BY s2.academic_year DESC, s2.updated_at DESC
                LIMIT 1
            )
        ) AS custom_password
    FROM public.students s
    WHERE s.id = p_student_id;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION public.get_student_auth_info(TEXT)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_student_auth_info(TEXT)
    TO service_role;

-- 4. update_student_password(TEXT, TEXT)
--    Synchronise le nouveau mot de passe personnalisé sur toutes les années scolaires
--    du même élève (même NIN + même établissement), ou uniquement sur p_student_id sinon.
CREATE OR REPLACE FUNCTION public.update_student_password(p_student_id TEXT, p_new_password TEXT)
RETURNS VOID
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_nin TEXT;
    v_school_id UUID;
BEGIN
    SELECT NULLIF(TRIM(s.nin), ''), s.school_id
    INTO v_nin, v_school_id
    FROM public.students s
    WHERE s.id = p_student_id;

    IF v_nin IS NOT NULL AND v_school_id IS NOT NULL THEN
        UPDATE public.students
        SET custom_password = p_new_password,
            updated_at = now()
        WHERE id = p_student_id
           OR (NULLIF(TRIM(nin), '') = v_nin AND school_id = v_school_id);
    ELSE
        UPDATE public.students
        SET custom_password = p_new_password,
            updated_at = now()
        WHERE id = p_student_id;
    END IF;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION public.update_student_password(TEXT, TEXT)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.update_student_password(TEXT, TEXT)
    TO service_role;

-- 5. get_student_records_by_id(TEXT)
--    Retourne toutes les fiches annuelles du même élève (même NIN + même établissement)
--    afin de permettre la consultation de l'année en cours et des années précédentes.
DROP FUNCTION IF EXISTS public.get_student_records_by_id(TEXT);
CREATE OR REPLACE FUNCTION public.get_student_records_by_id(p_student_id TEXT)
RETURNS TABLE(
    id TEXT,
    academic_year TEXT,
    class_name TEXT,
    status TEXT,
    created_at TIMESTAMPTZ
)
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_nin TEXT;
    v_school_id UUID;
BEGIN
    SELECT NULLIF(TRIM(s.nin), ''), s.school_id
    INTO v_nin, v_school_id
    FROM public.students s
    WHERE s.id = p_student_id;

    IF v_nin IS NOT NULL AND v_school_id IS NOT NULL THEN
        RETURN QUERY
        SELECT s.id, s.academic_year, s.class_name, s.status, s.created_at
        FROM public.students s
        WHERE NULLIF(TRIM(s.nin), '') = v_nin
          AND s.school_id = v_school_id
        ORDER BY s.academic_year DESC, (s.status = 'active') DESC, s.created_at DESC;
    ELSE
        RETURN QUERY
        SELECT s.id, s.academic_year, s.class_name, s.status, s.created_at
        FROM public.students s
        WHERE s.id = p_student_id;
    END IF;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION public.get_student_records_by_id(TEXT)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_student_records_by_id(TEXT)
    TO service_role;
