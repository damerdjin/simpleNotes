-- ==============================================================================
-- MIGRATION : ESPACE ADMINISTRATEUR & GESTION DES TICKETS (oudjenaz31@gmail.com)
-- ==============================================================================

-- 1. COLONNE DE SUIVI DE LA PREMIÈRE CONNEXION DU PROFESSEUR
ALTER TABLE public.access_requests ADD COLUMN IF NOT EXISTS first_login_at TIMESTAMPTZ;

-- 2. AUTORISER L'ADMINISTRATEUR À LIRE ET TRAITER LES TICKETS D'ACCÈS
DROP POLICY IF EXISTS "Admin can view requests" ON public.access_requests;
CREATE POLICY "Admin can view requests" 
    ON public.access_requests 
    FOR SELECT 
    USING (auth.jwt() ->> 'email' = 'oudjenaz31@gmail.com');

DROP POLICY IF EXISTS "Admin can update requests" ON public.access_requests;
CREATE POLICY "Admin can update requests" 
    ON public.access_requests 
    FOR UPDATE 
    USING (auth.jwt() ->> 'email' = 'oudjenaz31@gmail.com');

-- 3. AUTORISER L'ADMINISTRATEUR À GÉRER LES CODES D'ACCÈS
DROP POLICY IF EXISTS "Admin can manage access codes" ON public.school_access_codes;
CREATE POLICY "Admin can manage access codes" 
    ON public.school_access_codes 
    FOR ALL 
    USING (auth.jwt() ->> 'email' = 'oudjenaz31@gmail.com');

-- 4. TRIGGER AUTOMATIQUE : ENREGISTRER LA DATE ET HEURE DE PREMIÈRE CONNEXION
CREATE OR REPLACE FUNCTION public.track_user_first_login()
RETURNS TRIGGER AS $$
BEGIN
    UPDATE public.access_requests
    SET first_login_at = COALESCE(first_login_at, now())
    WHERE LOWER(TRIM(email)) = LOWER(TRIM(new.email))
      AND first_login_at IS NULL;
    RETURN new;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

DROP TRIGGER IF EXISTS on_auth_user_track_login ON auth.users;
CREATE TRIGGER on_auth_user_track_login
    AFTER INSERT OR UPDATE OF last_sign_in_at ON auth.users
    FOR EACH ROW EXECUTE FUNCTION public.track_user_first_login();


-- ==============================================================================
-- 3. FONCTIONS RPC SÉCURISÉES POUR L'ESPACE ADMIN (SECURITY DEFINER)
-- ==============================================================================

-- A. Fonction pour approuver une demande et générer le code
DROP FUNCTION IF EXISTS public.approve_access_request(UUID, TEXT);
CREATE OR REPLACE FUNCTION public.approve_access_request(
    p_request_id UUID, 
    p_custom_code TEXT DEFAULT NULL
)
RETURNS TABLE (
    school_name TEXT,
    code TEXT,
    teacher_name TEXT,
    teacher_phone TEXT,
    teacher_email TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_req RECORD;
    v_school_id UUID;
    v_code TEXT;
    v_commune_id INTEGER;
BEGIN
    -- Contrôle de sécurité : seul l'admin peut valider
    IF COALESCE(auth.jwt() ->> 'email', '') <> 'oudjenaz31@gmail.com' THEN
        RAISE EXCEPTION 'Accès refusé. Privilèges administrateur requis.';
    END IF;

    -- 1. Récupérer la demande
    SELECT * INTO v_req FROM public.access_requests WHERE id = p_request_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Demande introuvable avec l''ID %', p_request_id;
    END IF;

    -- 2. Déterminer l'établissement (existant ou à créer)
    IF v_req.school_id IS NOT NULL THEN
        v_school_id := v_req.school_id;
    ELSE
        -- Trouver un commune_id par défaut si null
        v_commune_id := v_req.commune_id;
        IF v_commune_id IS NULL THEN
            SELECT id INTO v_commune_id FROM public.communes LIMIT 1;
        END IF;

        -- Créer le nouveau lycée
        INSERT INTO public.schools (name, commune_id, approved)
        VALUES (v_req.school_name, COALESCE(v_commune_id, 1), true)
        RETURNING id INTO v_school_id;
    END IF;

    -- 3. Trouver le code existant ou en créer un nouveau
    SELECT c.code INTO v_code 
    FROM public.school_access_codes c 
    WHERE c.school_id = v_school_id AND c.is_active = true 
    LIMIT 1;

    IF v_code IS NULL THEN
        -- Générer un code ou utiliser le code personnalisé fourni
        IF p_custom_code IS NOT NULL AND trim(p_custom_code) <> '' THEN
            v_code := UPPER(trim(p_custom_code));
        ELSE
            -- Code automatique : 3 premières lettres du lycée + Année + PROF (ex: LOT-2026-PROF)
            v_code := UPPER(REGEXP_REPLACE(SUBSTRING(v_req.school_name FROM 1 FOR 3), '[^a-zA-Z]', 'X', 'g')) 
                      || '-' || TO_CHAR(NOW(), 'YYYY') || '-PROF';
        END IF;

        INSERT INTO public.school_access_codes (school_id, code)
        VALUES (v_school_id, v_code);
    END IF;

    -- 4. Mettre à jour le ticket
    UPDATE public.access_requests 
    SET status = 'approved', 
        school_id = v_school_id, 
        processed_at = now()
    WHERE id = p_request_id;

    -- 5. Retourner le résumé
    RETURN QUERY
    SELECT 
        v_req.school_name,
        v_code,
        v_req.full_name,
        v_req.phone,
        v_req.email;
END;
$$;


-- B. Fonction pour rejeter une demande
DROP FUNCTION IF EXISTS public.reject_access_request(UUID);
CREATE OR REPLACE FUNCTION public.reject_access_request(p_request_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    -- Contrôle de sécurité : seul l'admin peut rejeter
    IF COALESCE(auth.jwt() ->> 'email', '') <> 'oudjenaz31@gmail.com' THEN
        RAISE EXCEPTION 'Accès refusé. Privilèges administrateur requis.';
    END IF;

    UPDATE public.access_requests 
    SET status = 'rejected', 
        processed_at = now()
    WHERE id = p_request_id;

    RETURN true;
END;
$$;


-- ==============================================================================
-- 4. GESTION DES COMPTES ENSEIGNANTS (VISUALISATION, BLOCAGE, SUPPRESSION)
-- ==============================================================================

-- Colonnes de statut et nom complet sur public.users
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS is_blocked BOOLEAN NOT NULL DEFAULT false;
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS full_name TEXT;

-- Mettre à jour les noms existants depuis raw_user_meta_data si vides
UPDATE public.users u
SET full_name = au.raw_user_meta_data->>'full_name'
FROM auth.users au
WHERE au.id = u.id AND (u.full_name IS NULL OR u.full_name = '');

-- A. Fonction pour lister tous les enseignants avec leurs établissements et classes
DROP FUNCTION IF EXISTS public.admin_get_teachers();
CREATE OR REPLACE FUNCTION public.admin_get_teachers()
RETURNS TABLE (
    user_id UUID,
    email TEXT,
    full_name TEXT,
    school_id UUID,
    school_name TEXT,
    wilaya TEXT,
    city TEXT,
    is_blocked BOOLEAN,
    school_is_blocked BOOLEAN,
    created_at TIMESTAMPTZ,
    last_sign_in_at TIMESTAMPTZ,
    classes_count BIGINT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
BEGIN
    IF COALESCE(auth.jwt() ->> 'email', '') <> 'oudjenaz31@gmail.com' THEN
        RAISE EXCEPTION 'Accès refusé. Privilèges administrateur requis.';
    END IF;

    RETURN QUERY
    SELECT 
        u.id AS user_id,
        u.email,
        COALESCE(u.full_name, au.raw_user_meta_data->>'full_name', 'Enseignant') AS full_name,
        u.school_id,
        COALESCE(s.name, 'Établissement non assigné') AS school_name,
        COALESCE(u.wilaya, '') AS wilaya,
        COALESCE(u.city, '') AS city,
        COALESCE(u.is_blocked, false) AS is_blocked,
        COALESCE(s.is_blocked, false) AS school_is_blocked,
        u.created_at,
        au.last_sign_in_at,
        COALESCE(tc.cnt, 0)::BIGINT AS classes_count
    FROM public.users u
    LEFT JOIN auth.users au ON au.id = u.id
    LEFT JOIN public.schools s ON s.id = u.school_id
    LEFT JOIN (
        SELECT ptc.user_id AS teacher_id, COUNT(*) AS cnt 
        FROM public.teacher_classes ptc 
        GROUP BY ptc.user_id
    ) tc ON tc.teacher_id = u.id
    ORDER BY u.created_at DESC;
END;
$$;


-- B. Fonction pour bloquer / débloquer un compte enseignant
DROP FUNCTION IF EXISTS public.admin_toggle_user_block(UUID, BOOLEAN);
CREATE OR REPLACE FUNCTION public.admin_toggle_user_block(p_user_id UUID, p_blocked BOOLEAN)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF COALESCE(auth.jwt() ->> 'email', '') <> 'oudjenaz31@gmail.com' THEN
        RAISE EXCEPTION 'Accès refusé. Privilèges administrateur requis.';
    END IF;

    -- Protection : l'administrateur ne peut pas se bloquer lui-même
    IF EXISTS (SELECT 1 FROM auth.users WHERE id = p_user_id AND email = 'oudjenaz31@gmail.com') THEN
        RAISE EXCEPTION 'Action impossible : vous ne pouvez pas bloquer le compte administrateur.';
    END IF;

    UPDATE public.users 
    SET is_blocked = p_blocked 
    WHERE id = p_user_id;

    RETURN true;
END;
$$;


-- C. Fonction pour supprimer définitivement un compte enseignant
DROP FUNCTION IF EXISTS public.admin_delete_user(UUID);
CREATE OR REPLACE FUNCTION public.admin_delete_user(p_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF COALESCE(auth.jwt() ->> 'email', '') <> 'oudjenaz31@gmail.com' THEN
        RAISE EXCEPTION 'Accès refusé. Privilèges administrateur requis.';
    END IF;

    -- Protection : l'administrateur ne peut pas se supprimer lui-même
    IF EXISTS (SELECT 1 FROM auth.users WHERE id = p_user_id AND email = 'oudjenaz31@gmail.com') THEN
        RAISE EXCEPTION 'Action impossible : vous ne pouvez pas supprimer le compte administrateur.';
    END IF;

    -- Suppression en cascade : de auth.users et public.users
    DELETE FROM auth.users WHERE id = p_user_id;
    DELETE FROM public.users WHERE id = p_user_id;

    RETURN true;
END;
$$;


-- ==============================================================================
-- 5. GESTION DU BLOCAGE DES ÉTABLISSEMENTS (ABONNEMENT / MOTIF ADMINISTRATIF)
-- ==============================================================================

-- Colonnes sur public.schools
ALTER TABLE public.schools ADD COLUMN IF NOT EXISTS is_blocked BOOLEAN NOT NULL DEFAULT false;
ALTER TABLE public.schools ADD COLUMN IF NOT EXISTS block_reason TEXT;

-- Politiques RLS pour l'administrateur sur schools
DROP POLICY IF EXISTS "Admin can manage schools" ON public.schools;
CREATE POLICY "Admin can manage schools" 
    ON public.schools 
    FOR ALL 
    USING (auth.jwt() ->> 'email' = 'oudjenaz31@gmail.com');

-- A. Fonction pour récupérer la liste de tous les établissements avec stats
DROP FUNCTION IF EXISTS public.admin_get_schools();
CREATE OR REPLACE FUNCTION public.admin_get_schools()
RETURNS TABLE (
    school_id UUID,
    name TEXT,
    commune_id INTEGER,
    commune_name TEXT,
    wilaya_name TEXT,
    is_blocked BOOLEAN,
    block_reason TEXT,
    active_code TEXT,
    teachers_count BIGINT,
    created_at TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
#variable_conflict use_column
BEGIN
    IF COALESCE(auth.jwt() ->> 'email', '') <> 'oudjenaz31@gmail.com' THEN
        RAISE EXCEPTION 'Accès refusé. Privilèges administrateur requis.';
    END IF;

    RETURN QUERY
    SELECT 
        s.id::UUID AS school_id,
        s.name::TEXT AS name,
        s.commune_id::INTEGER AS commune_id,
        COALESCE(c.name_fr, '')::TEXT AS commune_name,
        COALESCE(w.name_fr, '')::TEXT AS wilaya_name,
        COALESCE(s.is_blocked, false)::BOOLEAN AS is_blocked,
        s.block_reason::TEXT AS block_reason,
        COALESCE(sac.code, 'AUCUN')::TEXT AS active_code,
        COALESCE(tc.cnt, 0)::BIGINT AS teachers_count,
        s.created_at::TIMESTAMPTZ AS created_at
    FROM public.schools s
    LEFT JOIN public.communes c ON c.id = s.commune_id
    LEFT JOIN public.wilayas w ON w.id = c.wilaya_id
    LEFT JOIN LATERAL (
        SELECT sc.code 
        FROM public.school_access_codes sc 
        WHERE sc.school_id = s.id AND sc.is_active = true 
        ORDER BY sc.created_at DESC 
        LIMIT 1
    ) sac ON true
    LEFT JOIN (
        SELECT u.school_id AS sch_id, COUNT(*) AS cnt 
        FROM public.users u
        WHERE u.school_id IS NOT NULL 
        GROUP BY u.school_id
    ) tc ON tc.sch_id = s.id
    ORDER BY s.name ASC;
END;
$$;

-- B. Fonction pour bloquer / débloquer un établissement
DROP FUNCTION IF EXISTS public.admin_toggle_school_block(UUID, BOOLEAN, TEXT);
CREATE OR REPLACE FUNCTION public.admin_toggle_school_block(
    p_school_id UUID, 
    p_blocked BOOLEAN, 
    p_reason TEXT DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF COALESCE(auth.jwt() ->> 'email', '') <> 'oudjenaz31@gmail.com' THEN
        RAISE EXCEPTION 'Accès refusé. Privilèges administrateur requis.';
    END IF;

    UPDATE public.schools 
    SET is_blocked = p_blocked,
        block_reason = CASE WHEN p_blocked THEN COALESCE(NULLIF(TRIM(p_reason), ''), 'Abonnement ou motif administratif') ELSE NULL END
    WHERE id = p_school_id;

    RETURN true;
END;
$$;

-- C. Mise à jour de verify_school_access_code pour refuser l'inscription sur un établissement bloqué
DROP FUNCTION IF EXISTS public.verify_school_access_code(TEXT);
CREATE OR REPLACE FUNCTION public.verify_school_access_code(p_code TEXT)
RETURNS TABLE (
    is_valid BOOLEAN,
    school_id UUID,
    school_name TEXT,
    commune_id INTEGER
)
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    RETURN QUERY
    SELECT 
        true AS is_valid,
        s.id AS school_id,
        s.name AS school_name,
        s.commune_id
    FROM public.school_access_codes c
    JOIN public.schools s ON s.id = c.school_id
    WHERE UPPER(TRIM(c.code)) = UPPER(TRIM(p_code))
      AND c.is_active = true
      AND COALESCE(s.is_blocked, false) = false
    LIMIT 1;
END;
$$ LANGUAGE plpgsql;


