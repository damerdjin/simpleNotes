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
            IF EXISTS (SELECT 1 FROM public.school_access_codes sc WHERE UPPER(TRIM(sc.code)) = v_code) THEN
                v_code := UPPER(REGEXP_REPLACE(SUBSTRING(v_req.school_name FROM 1 FOR 3), '[^a-zA-Z]', 'X', 'g')) 
                          || '-' || TO_CHAR(NOW(), 'YYYY') || '-' || UPPER(SUBSTRING(MD5(RANDOM()::TEXT) FROM 1 FOR 3));
            END IF;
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


-- C. Fonction pour supprimer définitivement un compte enseignant (tout en préservant les élèves partagés de son école)
DROP FUNCTION IF EXISTS public.admin_delete_user(UUID);
CREATE OR REPLACE FUNCTION public.admin_delete_user(p_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_school_id UUID;
    v_fallback_user_id UUID;
BEGIN
    IF COALESCE(auth.jwt() ->> 'email', '') <> 'oudjenaz31@gmail.com' THEN
        RAISE EXCEPTION 'Accès refusé. Privilèges administrateur requis.';
    END IF;

    -- Protection : l'administrateur ne peut pas se supprimer lui-même
    IF EXISTS (SELECT 1 FROM auth.users WHERE id = p_user_id AND email = 'oudjenaz31@gmail.com') THEN
        RAISE EXCEPTION 'Action impossible : vous ne pouvez pas supprimer le compte administrateur.';
    END IF;

    -- Réassigner les élèves partagés de son établissement à un autre collègue pour éviter ON DELETE CASCADE
    SELECT school_id INTO v_school_id FROM public.users WHERE id = p_user_id;

    IF v_school_id IS NOT NULL THEN
        SELECT u.id INTO v_fallback_user_id
        FROM public.users u
        WHERE u.school_id = v_school_id
          AND u.id <> p_user_id
        ORDER BY (u.email = 'oudjenaz31@gmail.com') DESC, u.created_at ASC
        LIMIT 1;
    END IF;

    IF v_fallback_user_id IS NULL THEN
        SELECT g.user_id INTO v_fallback_user_id
        FROM public.grades g
        JOIN public.students s ON s.id = g.student_id
        WHERE s.user_id = p_user_id
          AND g.user_id <> p_user_id
        LIMIT 1;
    END IF;

    IF v_fallback_user_id IS NOT NULL THEN
        UPDATE public.students
        SET user_id = v_fallback_user_id,
            updated_at = now()
        WHERE user_id = p_user_id;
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

-- ==============================================================================
-- 6. GESTION AVANCÉE DES CODES D'ACCÈS (QUOTAS, EXPIRATION, RÉGÉNÉRATION, CRÉATION MANUELLE)
-- ==============================================================================

-- Colonnes avancées sur public.school_access_codes
ALTER TABLE public.school_access_codes ADD COLUMN IF NOT EXISTS max_uses INTEGER;
ALTER TABLE public.school_access_codes ADD COLUMN IF NOT EXISTS current_uses INTEGER NOT NULL DEFAULT 0;
ALTER TABLE public.school_access_codes ADD COLUMN IF NOT EXISTS expires_at TIMESTAMPTZ;

-- Trigger handle_new_user mis à jour pour enregistrer full_name et incrémenter current_uses du code utilisé
CREATE OR REPLACE FUNCTION public.handle_new_user() 
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO public.users (id, email, full_name, wilaya, city, school_id, created_at)
  VALUES (
    new.id, 
    new.email, 
    NULLIF(TRIM(new.raw_user_meta_data->>'full_name'), ''),
    NULLIF(TRIM(new.raw_user_meta_data->>'wilaya'), ''),
    NULLIF(TRIM(new.raw_user_meta_data->>'city'), ''),
    NULLIF((new.raw_user_meta_data->>'school_id')::uuid::text, '')::uuid,
    new.created_at
  )
  ON CONFLICT (id) DO NOTHING;

  IF COALESCE(TRIM(new.raw_user_meta_data->>'access_code'), '') <> '' THEN
      UPDATE public.school_access_codes
      SET current_uses = COALESCE(current_uses, 0) + 1,
          updated_at = now()
      WHERE UPPER(TRIM(code)) = UPPER(TRIM(new.raw_user_meta_data->>'access_code'));
  END IF;

  RETURN new;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

-- A. Fonction pour récupérer la liste de tous les établissements avec stats & infos du code actif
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
    active_code_id UUID,
    active_code TEXT,
    code_max_uses INTEGER,
    code_current_uses INTEGER,
    code_expires_at TIMESTAMPTZ,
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
        sac.id::UUID AS active_code_id,
        COALESCE(sac.code, 'AUCUN')::TEXT AS active_code,
        sac.max_uses::INTEGER AS code_max_uses,
        COALESCE(sac.current_uses, 0)::INTEGER AS code_current_uses,
        sac.expires_at::TIMESTAMPTZ AS code_expires_at,
        COALESCE(tc.cnt, 0)::BIGINT AS teachers_count,
        s.created_at::TIMESTAMPTZ AS created_at
    FROM public.schools s
    LEFT JOIN public.communes c ON c.id = s.commune_id
    LEFT JOIN public.wilayas w ON w.id = c.wilaya_id
    LEFT JOIN LATERAL (
        SELECT sc.id, sc.code, sc.max_uses, sc.current_uses, sc.expires_at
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

-- C. Mise à jour de verify_school_access_code (vérifie blocage école, révocation, expiration, quota)
DROP FUNCTION IF EXISTS public.verify_school_access_code(TEXT);
CREATE OR REPLACE FUNCTION public.verify_school_access_code(p_code TEXT)
RETURNS TABLE (
    is_valid BOOLEAN,
    school_id UUID,
    school_name TEXT,
    commune_id INTEGER,
    commune_name TEXT,
    wilaya_name TEXT,
    error_message TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_rec RECORD;
BEGIN
    SELECT 
        c.id AS code_id,
        c.is_active,
        c.max_uses,
        COALESCE(c.current_uses, 0) AS current_uses,
        c.expires_at,
        s.id AS s_id,
        s.name AS s_name,
        s.commune_id AS s_commune_id,
        COALESCE(cm.name_fr, '') AS cm_name,
        COALESCE(w.name_fr, '') AS w_name,
        COALESCE(s.is_blocked, false) AS s_blocked
    INTO v_rec
    FROM public.school_access_codes c
    JOIN public.schools s ON s.id = c.school_id
    LEFT JOIN public.communes cm ON cm.id = s.commune_id
    LEFT JOIN public.wilayas w ON w.id = cm.wilaya_id
    WHERE UPPER(TRIM(c.code)) = UPPER(TRIM(p_code))
    LIMIT 1;

    IF NOT FOUND THEN
        RETURN QUERY SELECT false, NULL::UUID, NULL::TEXT, NULL::INTEGER, NULL::TEXT, NULL::TEXT, 'Code d''accès introuvable. Vérifiez la saisie ou demandez un accès.'::TEXT;
        RETURN;
    END IF;

    IF v_rec.s_blocked THEN
        RETURN QUERY SELECT false, NULL::UUID, NULL::TEXT, NULL::INTEGER, NULL::TEXT, NULL::TEXT, 'L''accès pour cet établissement est actuellement suspendu.'::TEXT;
        RETURN;
    END IF;

    IF NOT v_rec.is_active THEN
        RETURN QUERY SELECT false, NULL::UUID, NULL::TEXT, NULL::INTEGER, NULL::TEXT, NULL::TEXT, 'Ce code d''accès a été révoqué ou désactivé. Demandez le nouveau code à votre direction.'::TEXT;
        RETURN;
    END IF;

    IF v_rec.expires_at IS NOT NULL AND v_rec.expires_at < now() THEN
        RETURN QUERY SELECT false, NULL::UUID, NULL::TEXT, NULL::INTEGER, NULL::TEXT, NULL::TEXT, 'Ce code d''accès a expiré.'::TEXT;
        RETURN;
    END IF;

    IF v_rec.max_uses IS NOT NULL AND v_rec.current_uses >= v_rec.max_uses THEN
        RETURN QUERY SELECT false, NULL::UUID, NULL::TEXT, NULL::INTEGER, NULL::TEXT, NULL::TEXT, 'Ce code d''accès a atteint sa limite maximale d''utilisations.'::TEXT;
        RETURN;
    END IF;

    RETURN QUERY SELECT 
        true, 
        v_rec.s_id, 
        v_rec.s_name::TEXT, 
        v_rec.s_commune_id::INTEGER, 
        v_rec.cm_name::TEXT, 
        v_rec.w_name::TEXT, 
        NULL::TEXT;
END;
$$;

-- D. Mise à jour de get_school_classes_by_code pour respecter expiration, quota et blocage
DROP FUNCTION IF EXISTS public.get_school_classes_by_code(TEXT);
CREATE OR REPLACE FUNCTION public.get_school_classes_by_code(p_code TEXT)
RETURNS TABLE (
    name TEXT
)
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    RETURN QUERY
    SELECT DISTINCT cl.name::TEXT
    FROM public.classes cl
    JOIN public.school_access_codes c ON c.school_id = cl.school_id
    JOIN public.schools s ON s.id = cl.school_id
    WHERE UPPER(TRIM(c.code)) = UPPER(TRIM(p_code))
      AND c.is_active = true
      AND COALESCE(s.is_blocked, false) = false
      AND (c.expires_at IS NULL OR c.expires_at > now())
      AND (c.max_uses IS NULL OR COALESCE(c.current_uses, 0) < c.max_uses)
    ORDER BY cl.name::TEXT;
END;
$$ LANGUAGE plpgsql;

-- E. Créer manuellement un établissement et son code d'accès depuis l'Admin
DROP FUNCTION IF EXISTS public.admin_create_school_with_code(TEXT, INTEGER, TEXT, INTEGER, TIMESTAMPTZ);
CREATE OR REPLACE FUNCTION public.admin_create_school_with_code(
    p_name TEXT,
    p_commune_id INTEGER,
    p_custom_code TEXT DEFAULT NULL,
    p_max_uses INTEGER DEFAULT NULL,
    p_expires_at TIMESTAMPTZ DEFAULT NULL
)
RETURNS TABLE (
    school_id UUID,
    school_name TEXT,
    code TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_school_id UUID;
    v_clean_name TEXT;
    v_code TEXT;
    v_suffix TEXT;
BEGIN
    IF COALESCE(auth.jwt() ->> 'email', '') <> 'oudjenaz31@gmail.com' THEN
        RAISE EXCEPTION 'Accès refusé. Privilèges administrateur requis.';
    END IF;

    v_clean_name := TRIM(p_name);
    IF length(v_clean_name) < 2 THEN
        RAISE EXCEPTION 'Le nom de l''établissement est trop court.';
    END IF;

    IF EXISTS (
        SELECT 1 FROM public.schools s
        WHERE s.commune_id = p_commune_id
          AND LOWER(TRIM(s.name)) = LOWER(v_clean_name)
    ) THEN
        RAISE EXCEPTION 'Un établissement portant ce nom existe déjà dans cette commune.';
    END IF;

    INSERT INTO public.schools (name, commune_id, approved)
    VALUES (v_clean_name, p_commune_id, true)
    RETURNING id INTO v_school_id;

    IF p_custom_code IS NOT NULL AND TRIM(p_custom_code) <> '' THEN
        v_code := UPPER(TRIM(p_custom_code));
    ELSE
        v_code := UPPER(REGEXP_REPLACE(SUBSTRING(v_clean_name FROM 1 FOR 3), '[^a-zA-Z]', 'X', 'g'))
                  || '-' || TO_CHAR(NOW(), 'YYYY') || '-PROF';
        IF EXISTS (SELECT 1 FROM public.school_access_codes sc WHERE UPPER(TRIM(sc.code)) = v_code) THEN
            v_suffix := UPPER(SUBSTRING(MD5(RANDOM()::TEXT) FROM 1 FOR 3));
            v_code := UPPER(REGEXP_REPLACE(SUBSTRING(v_clean_name FROM 1 FOR 3), '[^a-zA-Z]', 'X', 'g'))
                      || '-' || TO_CHAR(NOW(), 'YYYY') || '-' || v_suffix;
        END IF;
    END IF;

    IF EXISTS (SELECT 1 FROM public.school_access_codes sc WHERE UPPER(TRIM(sc.code)) = v_code) THEN
        RAISE EXCEPTION 'Le code "%" est déjà utilisé. Choisissez-en un autre.', v_code;
    END IF;

    INSERT INTO public.school_access_codes (school_id, code, max_uses, expires_at, is_active)
    VALUES (v_school_id, v_code, p_max_uses, p_expires_at, true);

    RETURN QUERY SELECT v_school_id::UUID, v_clean_name::TEXT, v_code::TEXT;
END;
$$;

-- F. Lister l'historique des codes d'accès d'un établissement
DROP FUNCTION IF EXISTS public.admin_get_school_codes(UUID);
CREATE OR REPLACE FUNCTION public.admin_get_school_codes(p_school_id UUID)
RETURNS TABLE (
    code_id UUID,
    code TEXT,
    is_active BOOLEAN,
    max_uses INTEGER,
    current_uses INTEGER,
    expires_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF COALESCE(auth.jwt() ->> 'email', '') <> 'oudjenaz31@gmail.com' THEN
        RAISE EXCEPTION 'Accès refusé. Privilèges administrateur requis.';
    END IF;

    RETURN QUERY
    SELECT 
        sc.id::UUID AS code_id,
        sc.code::TEXT,
        sc.is_active::BOOLEAN,
        sc.max_uses::INTEGER,
        COALESCE(sc.current_uses, 0)::INTEGER AS current_uses,
        sc.expires_at::TIMESTAMPTZ,
        sc.created_at::TIMESTAMPTZ
    FROM public.school_access_codes sc
    WHERE sc.school_id = p_school_id
    ORDER BY sc.created_at DESC;
END;
$$;

-- G. Mettre à jour les paramètres d'un code existant (quota, expiration, activation)
DROP FUNCTION IF EXISTS public.admin_update_access_code(UUID, INTEGER, TIMESTAMPTZ, BOOLEAN);
CREATE OR REPLACE FUNCTION public.admin_update_access_code(
    p_code_id UUID,
    p_max_uses INTEGER DEFAULT NULL,
    p_expires_at TIMESTAMPTZ DEFAULT NULL,
    p_is_active BOOLEAN DEFAULT true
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

    UPDATE public.school_access_codes
    SET max_uses = p_max_uses,
        expires_at = p_expires_at,
        is_active = COALESCE(p_is_active, true),
        updated_at = now()
    WHERE id = p_code_id;

    RETURN true;
END;
$$;

-- H. Révoquer les anciens codes et générer un nouveau code pour un établissement
DROP FUNCTION IF EXISTS public.admin_regenerate_school_code(UUID, TEXT, INTEGER, TIMESTAMPTZ);
CREATE OR REPLACE FUNCTION public.admin_regenerate_school_code(
    p_school_id UUID,
    p_custom_code TEXT DEFAULT NULL,
    p_max_uses INTEGER DEFAULT NULL,
    p_expires_at TIMESTAMPTZ DEFAULT NULL
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_school_name TEXT;
    v_code TEXT;
    v_suffix TEXT;
BEGIN
    IF COALESCE(auth.jwt() ->> 'email', '') <> 'oudjenaz31@gmail.com' THEN
        RAISE EXCEPTION 'Accès refusé. Privilèges administrateur requis.';
    END IF;

    SELECT s.name INTO v_school_name FROM public.schools s WHERE s.id = p_school_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Établissement introuvable.';
    END IF;

    IF p_custom_code IS NOT NULL AND TRIM(p_custom_code) <> '' THEN
        v_code := UPPER(TRIM(p_custom_code));
        IF EXISTS (SELECT 1 FROM public.school_access_codes sc WHERE UPPER(TRIM(sc.code)) = v_code) THEN
            RAISE EXCEPTION 'Le code "%" existe déjà (actif ou archivé). Veuillez en saisir un autre.', v_code;
        END IF;
    ELSE
        v_suffix := UPPER(SUBSTRING(MD5(RANDOM()::TEXT || NOW()::TEXT) FROM 1 FOR 4));
        v_code := UPPER(REGEXP_REPLACE(SUBSTRING(v_school_name FROM 1 FOR 3), '[^a-zA-Z]', 'X', 'g'))
                  || '-' || TO_CHAR(NOW(), 'YYYY') || '-' || v_suffix;
    END IF;

    UPDATE public.school_access_codes
    SET is_active = false,
        updated_at = now()
    WHERE school_id = p_school_id AND is_active = true;

    INSERT INTO public.school_access_codes (school_id, code, max_uses, expires_at, is_active)
    VALUES (p_school_id, v_code, p_max_uses, p_expires_at, true);

    RETURN v_code;
END;
$$;


-- ==============================================================================
-- 7. OUTILS DE SUPPORT PROFESSEUR (MODIFICATION NOM, MUTATION D'ÉTABLISSEMENT)
-- ==============================================================================

DROP FUNCTION IF EXISTS public.admin_update_teacher_support(UUID, TEXT, UUID, TEXT, TEXT, BOOLEAN);
CREATE OR REPLACE FUNCTION public.admin_update_teacher_support(
    p_user_id UUID,
    p_full_name TEXT DEFAULT NULL,
    p_new_school_id UUID DEFAULT NULL,
    p_wilaya TEXT DEFAULT NULL,
    p_city TEXT DEFAULT NULL,
    p_clear_classes BOOLEAN DEFAULT true
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_old_school_id UUID;
    v_final_school_id UUID;
    v_final_name TEXT;
    v_final_wilaya TEXT;
    v_final_city TEXT;
    v_target_year TEXT;
BEGIN
    IF COALESCE(auth.jwt() ->> 'email', '') <> 'oudjenaz31@gmail.com' THEN
        RAISE EXCEPTION 'Accès refusé. Privilèges administrateur requis.';
    END IF;

    SELECT school_id, full_name, wilaya, city
    INTO v_old_school_id, v_final_name, v_final_wilaya, v_final_city
    FROM public.users
    WHERE id = p_user_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Enseignant introuvable.';
    END IF;

    v_final_name := COALESCE(NULLIF(TRIM(p_full_name), ''), v_final_name);
    v_final_school_id := COALESCE(p_new_school_id, v_old_school_id);
    v_final_wilaya := COALESCE(NULLIF(TRIM(p_wilaya), ''), v_final_wilaya);
    v_final_city := COALESCE(NULLIF(TRIM(p_city), ''), v_final_city);

    -- 1. Mettre à jour public.users
    UPDATE public.users
    SET full_name = v_final_name,
        school_id = v_final_school_id,
        wilaya = v_final_wilaya,
        city = v_final_city
    WHERE id = p_user_id;

    -- 2. Synchroniser auth.users.raw_user_meta_data (essentiel pour les RLS basées sur le JWT)
    UPDATE auth.users
    SET raw_user_meta_data = COALESCE(raw_user_meta_data, '{}'::jsonb) || jsonb_build_object(
        'full_name', COALESCE(v_final_name, ''),
        'school_id', COALESCE(v_final_school_id::TEXT, ''),
        'wilaya', COALESCE(v_final_wilaya, ''),
        'city', COALESCE(v_final_city, '')
    )
    WHERE id = p_user_id;

    -- 3. En cas de véritable mutation d'établissement, réinitialiser l'année en cours automatiquement
    IF COALESCE(p_clear_classes, true)
       AND v_old_school_id IS NOT NULL
       AND p_new_school_id IS NOT NULL
       AND p_new_school_id IS DISTINCT FROM v_old_school_id THEN

        -- Détacher les classes partagées de l'ancien établissement
        DELETE FROM public.teacher_classes WHERE user_id = p_user_id;

        -- Identifier uniquement l'année scolaire active/entrante (juillet+ => YYYY/YYYY+1, jan-juin => YYYY-1/YYYY)
        -- Ainsi, lors d'une mutation d'été ou de rentrée (juil-sept), l'année qui vient de finir n'est JAMAIS touchée.
        v_target_year := CASE
            WHEN EXTRACT(MONTH FROM CURRENT_DATE) >= 7
                THEN TO_CHAR(CURRENT_DATE, 'YYYY') || '/' || (EXTRACT(YEAR FROM CURRENT_DATE)::INT + 1)::TEXT
            ELSE (EXTRACT(YEAR FROM CURRENT_DATE)::INT - 1)::TEXT || '/' || TO_CHAR(CURRENT_DATE, 'YYYY')
        END;

        -- Réinitialiser le blob JSON actif (ligne conservée vide pour éviter le fallback localStorage)
        INSERT INTO public.corrections_data (user_id, academic_year, data, updated_at)
        VALUES (p_user_id, v_target_year, '{"students": [], "assignments": [], "grades": {}}'::jsonb, now())
        ON CONFLICT (user_id, academic_year) DO UPDATE
        SET data = '{"students": [], "assignments": [], "grades": {}}'::jsonb,
            updated_at = now();

        -- Nettoyer ses devoirs de l'année en cours (les notes associées sont supprimées en cascade)
        DELETE FROM public.assignments
        WHERE user_id = p_user_id
          AND academic_year = v_target_year;

        -- Nettoyer l'historique de notes de l'année en cours si la table existe
        IF to_regclass('public.grades_history') IS NOT NULL THEN
            EXECUTE 'DELETE FROM public.grades_history WHERE user_id = $1 AND academic_year = $2'
            USING p_user_id, v_target_year;
        END IF;
    END IF;

    RETURN true;
END;
$$;


