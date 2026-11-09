-- ==============================================================================
-- MIGRATION : SYSTÈME DE CODES D'ACCÈS ÉTABLISSEMENT & DEMANDES D'ACCÈS (TICKETS)
-- MISE À JOUR : Téléphone obligatoire + Sélection d'établissement existant (school_id / commune_id)
-- ==============================================================================

-- 1. TABLE DES CODES D'ACCÈS PAR ÉTABLISSEMENT
CREATE TABLE IF NOT EXISTS public.school_access_codes (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    school_id UUID NOT NULL REFERENCES public.schools(id) ON DELETE CASCADE,
    code TEXT NOT NULL,
    is_active BOOLEAN NOT NULL DEFAULT true,
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now()
);

-- Index unique insensible à la casse pour le code
CREATE UNIQUE INDEX IF NOT EXISTS idx_school_access_codes_unique_code 
    ON public.school_access_codes (UPPER(TRIM(code)));

CREATE INDEX IF NOT EXISTS idx_school_access_codes_school_id 
    ON public.school_access_codes (school_id);

-- Activation de RLS sur school_access_codes
ALTER TABLE public.school_access_codes ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Access codes are private" ON public.school_access_codes;
CREATE POLICY "Access codes are private" 
    ON public.school_access_codes 
    FOR ALL 
    USING (false);


-- 2. TABLE DES DEMANDES D'ACCÈS (TICKETS)
CREATE TABLE IF NOT EXISTS public.access_requests (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    full_name TEXT NOT NULL,
    email TEXT NOT NULL,
    phone TEXT, -- Numéro de téléphone pour confirmation
    school_id UUID REFERENCES public.schools(id) ON DELETE SET NULL, -- Si lycée déjà existant
    school_name TEXT NOT NULL,
    commune_id INTEGER REFERENCES public.communes(id) ON DELETE SET NULL, -- ID de la commune
    wilaya TEXT NOT NULL,
    city TEXT NOT NULL,
    subject TEXT NOT NULL,
    message TEXT,
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')),
    created_at TIMESTAMPTZ DEFAULT now(),
    processed_at TIMESTAMPTZ
);

-- Si la table existait déjà, ajout des colonnes manquantes :
ALTER TABLE public.access_requests ADD COLUMN IF NOT EXISTS phone TEXT;
ALTER TABLE public.access_requests ADD COLUMN IF NOT EXISTS school_id UUID REFERENCES public.schools(id) ON DELETE SET NULL;
ALTER TABLE public.access_requests ADD COLUMN IF NOT EXISTS commune_id INTEGER REFERENCES public.communes(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS idx_access_requests_status 
    ON public.access_requests (status, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_access_requests_school_id 
    ON public.access_requests (school_id);

-- Activation de RLS sur access_requests
ALTER TABLE public.access_requests ENABLE ROW LEVEL SECURITY;

-- N'importe qui (anonyme ou connecté) peut créer une demande (INSERT)
DROP POLICY IF EXISTS "Anyone can submit access request" ON public.access_requests;
CREATE POLICY "Anyone can submit access request" 
    ON public.access_requests 
    FOR INSERT 
    WITH CHECK (
        length(trim(full_name)) >= 2 AND 
        length(trim(email)) >= 5 AND 
        length(trim(COALESCE(phone, ''))) >= 6 AND
        length(trim(school_name)) >= 2
    );

-- Aucun utilisateur standard ne peut lire, modifier ou supprimer les tickets (réservé à l'admin / service_role)
DROP POLICY IF EXISTS "Requests are private" ON public.access_requests;
CREATE POLICY "Requests are private" 
    ON public.access_requests 
    FOR SELECT 
    USING (false);


-- ==============================================================================
-- 3. POLITIQUES RLS SUR LES ÉCOLES, WILAYAS ET COMMUNES (LECTURE PUBLIQUE)
-- ==============================================================================

-- Lecture publique des écoles par commune pour éviter les doublons lors de l'onboarding
ALTER TABLE IF EXISTS public.schools ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Schools are readable by everyone" ON public.schools;
CREATE POLICY "Schools are readable by everyone" 
    ON public.schools FOR SELECT 
    USING (true);

ALTER TABLE IF EXISTS public.wilayas ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Wilayas are viewable by everyone" ON public.wilayas;
CREATE POLICY "Wilayas are viewable by everyone" 
    ON public.wilayas FOR SELECT 
    USING (true);

ALTER TABLE IF EXISTS public.communes ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Communes are viewable by everyone" ON public.communes;
CREATE POLICY "Communes are viewable by everyone" 
    ON public.communes FOR SELECT 
    USING (true);


-- ==============================================================================
-- 4. FONCTIONS RPC SÉCURISÉES (SECURITY DEFINER)
-- ==============================================================================

-- A. Fonction pour vérifier un code d'accès établissement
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
    LIMIT 1;
END;
$$ LANGUAGE plpgsql;


-- B. Fonction pour récupérer les classes d'un établissement en fournissant son code d'accès valide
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
    SELECT DISTINCT cl.name
    FROM public.classes cl
    JOIN public.school_access_codes c ON c.school_id = cl.school_id
    WHERE UPPER(TRIM(c.code)) = UPPER(TRIM(p_code))
      AND c.is_active = true
    ORDER BY cl.name;
END;
$$ LANGUAGE plpgsql;


-- ==============================================================================
-- 5. RENFORCEMENT DE LA SÉCURITÉ RLS SUR LES CLASSES (OPTION D)
-- ==============================================================================

-- Suppression de la faille auth.uid() IS NULL sur public.classes
DROP POLICY IF EXISTS "Users can see classes of their school" ON public.classes;
CREATE POLICY "Users can see classes of their school"
    ON public.classes FOR SELECT
    USING (
        (auth.jwt() -> 'user_metadata' ->> 'school_id')::uuid = school_id
    );
