-- ==============================================================================
-- SCHEMA SUPABASE COMPLET POUR L'APPLICATION (Mise à jour Juin 2025)
-- Ce fichier contient TOUTES les tables, les politiques de sécurité (RLS)
-- et les fonctions (RPC) nécessaires au bon fonctionnement de l'application.
-- ==============================================================================

-- ==============================================================================
-- 0. TRIGGER : SYNC auth.users → public.users
-- ==============================================================================

-- Ajouter la contrainte NOT NULL sur school_id (décommenter après migration des anciens users)
-- ALTER TABLE public.users ALTER COLUMN school_id SET NOT NULL;
-- Note : La contrainte est appliquée côté application. En base, on garde NULL autorisé
-- pour permettre au trigger de créer l'utilisateur avant que l'école soit créée.

-- Rendre password_hash optionnel (Supabase gère le mot de passe)
ALTER TABLE public.users ALTER COLUMN password_hash DROP NOT NULL;

-- Fonction déclenchée à la création d'un utilisateur dans auth.users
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

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE PROCEDURE public.handle_new_user();

-- Politiques RLS pour la table users
ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Users can view own profile"
  ON public.users FOR SELECT
  USING (auth.uid() = id);

CREATE POLICY "Users can update own profile"
  ON public.users FOR UPDATE
  USING (auth.uid() = id);

CREATE POLICY "Users can insert own profile"
  ON public.users FOR INSERT
  WITH CHECK (auth.uid() = id);

-- ==============================================================================

-- 1. TABLE DE STOCKAGE "BLOB" (MIGRATION PROGRESSIVE)
create table if not exists public.corrections_data (
  user_id uuid not null references auth.users(id) on delete cascade,
  academic_year text not null,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now(),
  primary key (user_id, academic_year)
);

alter table public.corrections_data enable row level security;

create policy "Users can manage their own data blobs"
  on public.corrections_data
  for all
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);


-- 2. TABLE DES PRÉFÉRENCES UTILISATEUR
create table if not exists public.user_settings (
  user_id uuid not null primary key references auth.users(id) on delete cascade,
  language text default 'fr',
  current_academic_year text,
  current_trimester text,
  updated_at timestamptz default now()
);

alter table public.user_settings enable row level security;

create policy "Users can manage their own settings"
  on public.user_settings
  for all
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);


-- ==============================================================================
-- 3. TABLES RELATIONNELLES (POUR INTERFACE ÉLÈVE & COLLABORATION)
-- ==============================================================================

-- TABLE CLASSES
create table if not exists public.classes (
  id uuid not null default gen_random_uuid() primary key,
  school_id uuid not null, -- Le lycée auquel appartient la classe
  academic_year text not null,
  name text not null,
  created_at timestamptz default now(),
  updated_at timestamptz default now(),
  unique (school_id, academic_year, name)
);

alter table public.classes enable row level security;

-- TABLE TEACHER_CLASSES (Abonnements aux classes partagées)
create table if not exists public.teacher_classes (
  id uuid not null default gen_random_uuid() primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  class_id uuid not null references public.classes(id) on delete cascade,
  created_at timestamptz default now(),
  unique (user_id, class_id)
);

alter table public.teacher_classes enable row level security;


-- TABLE ÉLÈVES
create table if not exists public.students (
  id text not null primary key, -- ID généré par le JS (ex: "5x8j9k2l")
  user_id uuid not null references auth.users(id) on delete cascade,
  school_id uuid, -- Ajouté pour la collaboration
  academic_year text not null,
  
  first_name text,
  last_name text,
  nin text,
  reg_number text,
  birthdate text,
  class_name text not null,
  sex text check (sex in ('M', 'F')),
  status text default 'active' check (status in ('active', 'archived')), -- Ajout statut pour soft-delete
  is_official boolean default false, -- Distingue les élèves importés (Excel) des manuels
  custom_password text, -- Ajout pour permettre aux élèves de changer de mot de passe
  last_login_at timestamptz, -- Date/heure de la dernière connexion élève
  
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);

alter table public.students enable row level security;


-- TABLE DEVOIRS (ASSIGNMENTS)
create table if not exists public.assignments (
  id text not null primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  academic_year text not null,
  
  name text not null,
  class_name text not null,
  trimester text,
  subject text,
  type text default 'devoir',
  grade_date timestamptz, -- Ajout de la date au niveau du devoir
  is_visible boolean default false,
  
  config jsonb not null default '{}'::jsonb, -- Détails (questions, barème)
  
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);

alter table public.assignments enable row level security;


-- TABLE NOTES (GRADES)
create table if not exists public.grades (
   id uuid not null default gen_random_uuid() primary key,
   user_id uuid not null references auth.users(id) on delete cascade,
   
   student_id text not null references public.students(id) on delete cascade,
   assignment_id text not null references public.assignments(id) on delete cascade,
   
   score_final numeric,
   score_max numeric,
   score_details jsonb,
   comments text,
   
   updated_at timestamptz default now(),
   
   unique (student_id, assignment_id) -- Un seul set de notes par élève/devoir
);

alter table public.grades enable row level security;


-- TABLE SIGNALEMENTS DE NOTES (GRADE REPORTS)
create table if not exists public.grade_reports (
  id uuid primary key default gen_random_uuid(),
  student_id text not null references public.students(id) on delete cascade,
  assignment_id text not null references public.assignments(id) on delete cascade,
  teacher_id uuid not null references auth.users(id) on delete cascade,
  school_id uuid,
  academic_year text not null,
  class_name text not null,
  subject text,
  assignment_name text not null,
  reported_score numeric not null,
  expected_score numeric not null,
  score_max numeric not null default 20,
  student_comment text,
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  teacher_comment text,
  resolved_at timestamptz,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);

alter table public.grade_reports enable row level security;


-- TABLE ABONNEMENTS PUSH ÉLÈVES (PWA)
create table if not exists public.student_push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  student_id text not null references public.students(id) on delete cascade,
  school_id uuid,
  class_name text,
  endpoint text not null unique,
  p256dh text not null,
  auth text not null,
  user_agent text,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);

alter table public.student_push_subscriptions enable row level security;


-- TABLE ABONNEMENTS PUSH ENSEIGNANTS (PWA)
create table if not exists public.teacher_push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  endpoint text not null unique,
  p256dh text not null,
  auth text not null,
  user_agent text,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);

alter table public.teacher_push_subscriptions enable row level security;

-- Index de performance
create index if not exists idx_students_user_year on public.students(user_id, academic_year);
create index if not exists idx_assignments_user_year on public.assignments(user_id, academic_year);
create index if not exists idx_grades_lookup on public.grades(student_id, assignment_id);


-- ==============================================================================
-- 4. POLITIQUES DE SÉCURITÉ (RLS) - DÉFINITIVES
-- ==============================================================================

-- Classes: Les profs peuvent créer/lire les classes de leur propre lycée
CREATE POLICY "Users can create classes in their school"
  ON public.classes FOR INSERT
  WITH CHECK ((auth.jwt() -> 'user_metadata' ->> 'school_id')::uuid = school_id);

CREATE POLICY "Users can view classes in their school"
  ON public.classes FOR SELECT
  USING ((auth.jwt() -> 'user_metadata' ->> 'school_id')::uuid = school_id);

-- Abonnements Professeurs/Classes
CREATE POLICY "Users can manage their own class subscriptions"
  ON public.teacher_classes FOR ALL
  USING (auth.uid() = user_id);

-- Élèves: Les profs gèrent les élèves de leur lycée
CREATE POLICY "Users can manage students of their school"
  ON public.students FOR ALL
  USING ((auth.jwt() -> 'user_metadata' ->> 'school_id')::uuid = school_id);

-- Devoirs: Les profs gèrent leurs propres devoirs
CREATE POLICY "Users can manage their own assignments"
  ON public.assignments FOR ALL
  USING (auth.uid() = user_id);

-- Notes: Les profs gèrent leurs propres notes
CREATE POLICY "Users can manage their own grades"
  ON public.grades FOR ALL
  USING (auth.uid() = user_id);


-- ==============================================================================
-- 5. FONCTIONS SÉCURISÉES POUR L'API ÉLÈVES (RPC / SECURITY DEFINER)
-- ==============================================================================

-- A. Fonction pour vérifier le login d'un élève (Bypass RLS)
-- MISE A JOUR: On retourne aussi le custom_password s'il existe
DROP FUNCTION IF EXISTS public.check_student_login(text);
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
    s.custom_password
  FROM public.students s
  WHERE s.nin = p_nin 
    AND s.school_id IS NOT NULL
  ORDER BY s.created_at DESC
  LIMIT 1;
END;
$$ LANGUAGE plpgsql;


-- B. Fonction pour récupérer les notes visibles d'un élève (Bypass RLS)
DROP FUNCTION IF EXISTS public.get_student_visible_grades(TEXT);
CREATE OR REPLACE FUNCTION public.get_student_visible_grades(p_student_id TEXT)
RETURNS TABLE(
   id UUID,
   score_final NUMERIC,
   score_max NUMERIC,
   updated_at TIMESTAMPTZ,
   comments TEXT,
   grade_date TIMESTAMPTZ,
   assignment_id TEXT,
   assignment_name TEXT,
   assignment_subject TEXT,
   assignment_trimester TEXT,
   assignment_type TEXT,
   academic_year TEXT,
   class_avg NUMERIC,
   class_max NUMERIC,
   class_min NUMERIC
)
SECURITY DEFINER
AS $$
BEGIN
  RETURN QUERY 
  WITH class_stats AS (
    SELECT 
      g_inner.assignment_id,
      ROUND(AVG(g_inner.score_final), 2) as class_avg,
      MAX(g_inner.score_final) as class_max,
      MIN(g_inner.score_final) as class_min
    FROM public.grades g_inner
    WHERE g_inner.score_final IS NOT NULL
    GROUP BY g_inner.assignment_id
  )
  SELECT 
    g.id,
    g.score_final,
    g.score_max,
    g.updated_at,
    g.comments,
    a.grade_date,
    a.id as assignment_id,
    a.name as assignment_name,
    a.subject as assignment_subject,
    a.trimester as assignment_trimester,
    a.type as assignment_type,
    a.academic_year as academic_year,
    cs.class_avg,
    cs.class_max,
    cs.class_min
  FROM public.grades g
  INNER JOIN public.assignments a ON g.assignment_id = a.id
  LEFT JOIN class_stats cs ON cs.assignment_id = a.id
  WHERE g.student_id = p_student_id
    AND a.is_visible = true
  ORDER BY g.updated_at DESC;
END;
$$ LANGUAGE plpgsql;


-- C. Fonction pour mettre à jour le mot de passe personnalisé d'un élève
CREATE OR REPLACE FUNCTION public.update_student_password(p_student_id TEXT, p_new_password TEXT)
RETURNS VOID
SECURITY DEFINER
AS $$
BEGIN
  UPDATE public.students
  SET custom_password = p_new_password,
      updated_at = now()
  WHERE id = p_student_id;
END;
$$ LANGUAGE plpgsql;


-- D. Fonction pour récupérer les infos d'authentification par ID (pour changement de mot de passe)
CREATE OR REPLACE FUNCTION public.get_student_auth_info(p_student_id TEXT)
RETURNS TABLE(
  id TEXT,
  birthdate TEXT,
  custom_password TEXT
)
SECURITY DEFINER
AS $$
BEGIN
  RETURN QUERY
  SELECT s.id, s.birthdate, s.custom_password
  FROM public.students s
  WHERE s.id = p_student_id;
END;
$$ LANGUAGE plpgsql;

UPDATE public.students SET custom_password = NULL WHERE nin = 'LE_NIN_DE_LELEVE';


-- ==============================================================================
-- 6. CONFIGURATIONS DE CALCUL DE MOYENNES (PRÉPARATION DES NOTES)
-- ==============================================================================

-- TABLE grade_calculation_configs
-- Stocke la configuration de calcul des moyennes par classe/trimestre
-- pour la page "Préparation Export/Notes"
CREATE TABLE IF NOT EXISTS public.grade_calculation_configs (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  academic_year TEXT NOT NULL,
  trimester TEXT NOT NULL,
  class_name TEXT NOT NULL,
  subject TEXT NOT NULL DEFAULT '',

  -- IDs des assignments sélectionnés
  cc_assignment_id TEXT NOT NULL DEFAULT '',
  comp_assignment_id TEXT NOT NULL DEFAULT '',
  tp_assignment_id TEXT NOT NULL DEFAULT '',

  -- Configuration des devoirs (format JSONB: {assignmentIds, combine, normalize, targetMax})
  devoir1_config JSONB NOT NULL DEFAULT '{"assignmentIds":[],"combine":"sum","normalize":true,"targetMax":20}'::jsonb,
  devoir2_config JSONB NOT NULL DEFAULT '{"assignmentIds":[],"combine":"sum","normalize":true,"targetMax":20}'::jsonb,

  -- Barème de sortie (sur 20 par défaut)
  out_max NUMERIC NOT NULL DEFAULT 20,

  -- Statistiques calculées lors de la sauvegarde de la config
  average_all  NUMERIC(5,2),  -- moyenne générale de la classe
  average_comp NUMERIC(5,2),  -- moyenne des compositions
  average_cc   NUMERIC(5,2),  -- moyenne des CC
  average_dev  NUMERIC(5,2),  -- moyenne des devoirs
  average_tp   NUMERIC(5,2),  -- moyenne des TP
  min_all      NUMERIC(5,2),  -- note minimale (moyenne générale)
  max_all      NUMERIC(5,2),  -- note maximale (moyenne générale)
  min_comp     NUMERIC(5,2),  -- note minimale composition
  max_comp     NUMERIC(5,2),  -- note maximale composition
  min_dev      NUMERIC(5,2),  -- note minimale devoir
  max_dev      NUMERIC(5,2),  -- note maximale devoir

  is_published BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ DEFAULT now(),
  updated_at TIMESTAMPTZ DEFAULT now(),

  -- Unicité : un prof ne peut avoir qu'une seule config par classe/trimestre/matière
  CONSTRAINT grade_calculation_configs_unique_key UNIQUE (user_id, academic_year, trimester, class_name, subject)
);

ALTER TABLE public.grade_calculation_configs ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Users can manage their own grade calculation configs"
  ON public.grade_calculation_configs FOR ALL
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);


-- TABLE student_final_grades
-- Stocke les moyennes calculées, observations et conseils par élève
CREATE TABLE IF NOT EXISTS public.student_final_grades (
  id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  academic_year TEXT NOT NULL,
  trimester TEXT NOT NULL,
  class_name TEXT NOT NULL,
  subject TEXT NOT NULL DEFAULT '',

  student_id TEXT NOT NULL REFERENCES public.students(id) ON DELETE CASCADE,

  cc_score NUMERIC,
  tp_score NUMERIC,
  comp_score NUMERIC,
  devoir_score NUMERIC,
  moyenne NUMERIC,

  observation TEXT DEFAULT '',
  advice TEXT DEFAULT '',

  created_at TIMESTAMPTZ DEFAULT now(),
  updated_at TIMESTAMPTZ DEFAULT now(),

  CONSTRAINT student_final_grades_unique_key UNIQUE (user_id, academic_year, trimester, class_name, subject, student_id)
);

ALTER TABLE public.student_final_grades ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Users can manage their own student final grades"
  ON public.student_final_grades FOR ALL
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);


-- Indexes
CREATE INDEX IF NOT EXISTS idx_grade_calc_configs_lookup
  ON public.grade_calculation_configs(user_id, academic_year, trimester, class_name);

-- (indexes student_final_grades supprimés avec la table)


-- ==============================================================================
-- 7. FONCTIONS RPC POUR LA GESTION DES CONFIGURATIONS DE CALCUL ET NOTES FINALES
-- ==============================================================================

-- A. Sauvegarder la configuration de calcul d'une classe (Upsert)
CREATE OR REPLACE FUNCTION public.save_grade_calculation_config(
  p_class_name TEXT,
  p_subject TEXT,
  p_trimester TEXT,
  p_academic_year TEXT,
  p_cc_assignment_id TEXT DEFAULT '',
  p_comp_assignment_id TEXT DEFAULT '',
  p_tp_assignment_id TEXT DEFAULT '',
  p_devoir1_config JSONB DEFAULT '{"assignmentIds":[],"combine":"sum","normalize":true,"targetMax":20}'::jsonb,
  p_devoir2_config JSONB DEFAULT '{"assignmentIds":[],"combine":"sum","normalize":true,"targetMax":20}'::jsonb,
  p_out_max NUMERIC DEFAULT 20,
  p_is_published BOOLEAN DEFAULT FALSE,
  p_average_all NUMERIC DEFAULT NULL,
  p_average_comp NUMERIC DEFAULT NULL,
  p_average_cc NUMERIC DEFAULT NULL,
  p_average_dev NUMERIC DEFAULT NULL,
  p_average_tp NUMERIC DEFAULT NULL,
  p_min_all NUMERIC DEFAULT NULL,
  p_max_all NUMERIC DEFAULT NULL,
  p_min_comp NUMERIC DEFAULT NULL,
  p_max_comp NUMERIC DEFAULT NULL,
  p_min_dev NUMERIC DEFAULT NULL,
  p_max_dev NUMERIC DEFAULT NULL
)
RETURNS UUID
SECURITY DEFINER
AS $$
DECLARE
  v_config_id UUID;
BEGIN
  INSERT INTO public.grade_calculation_configs
    (user_id, academic_year, trimester, class_name, subject,
     cc_assignment_id, comp_assignment_id, tp_assignment_id,
     devoir1_config, devoir2_config, out_max, is_published,
     average_all, average_comp, average_cc, average_dev, average_tp,
     min_all, max_all, min_comp, max_comp, min_dev, max_dev)
  VALUES
    (auth.uid(), p_academic_year, p_trimester, p_class_name, p_subject,
     p_cc_assignment_id, p_comp_assignment_id, p_tp_assignment_id,
     p_devoir1_config, p_devoir2_config, p_out_max, p_is_published,
     p_average_all, p_average_comp, p_average_cc, p_average_dev, p_average_tp,
     p_min_all, p_max_all, p_min_comp, p_max_comp, p_min_dev, p_max_dev)
  ON CONFLICT (user_id, academic_year, trimester, class_name, subject)
  DO UPDATE SET
    cc_assignment_id = EXCLUDED.cc_assignment_id,
    comp_assignment_id = EXCLUDED.comp_assignment_id,
    tp_assignment_id = EXCLUDED.tp_assignment_id,
    devoir1_config = EXCLUDED.devoir1_config,
    devoir2_config = EXCLUDED.devoir2_config,
    out_max = EXCLUDED.out_max,
    is_published = EXCLUDED.is_published,
    average_all = EXCLUDED.average_all,
    average_comp = EXCLUDED.average_comp,
    average_cc = EXCLUDED.average_cc,
    average_dev = EXCLUDED.average_dev,
    average_tp = EXCLUDED.average_tp,
    min_all = EXCLUDED.min_all,
    max_all = EXCLUDED.max_all,
    min_comp = EXCLUDED.min_comp,
    max_comp = EXCLUDED.max_comp,
    min_dev = EXCLUDED.min_dev,
    max_dev = EXCLUDED.max_dev,
    updated_at = now()
  RETURNING id INTO v_config_id;

  RETURN v_config_id;
END;
$$ LANGUAGE plpgsql;


-- B. Récupérer la configuration de calcul d'une classe
CREATE OR REPLACE FUNCTION public.get_grade_calculation_config(
  p_class_name TEXT,
  p_subject TEXT,
  p_trimester TEXT,
  p_academic_year TEXT
)
RETURNS TABLE(
  id UUID,
  cc_assignment_id TEXT,
  comp_assignment_id TEXT,
  tp_assignment_id TEXT,
  devoir1_config JSONB,
  devoir2_config JSONB,
  out_max NUMERIC,
  is_published BOOLEAN,
  average_all NUMERIC,
  average_comp NUMERIC,
  average_cc NUMERIC,
  average_dev NUMERIC,
  average_tp NUMERIC,
  min_all NUMERIC,
  max_all NUMERIC,
  min_comp NUMERIC,
  max_comp NUMERIC,
  min_dev NUMERIC,
  max_dev NUMERIC,
  updated_at TIMESTAMPTZ
)
SECURITY DEFINER
AS $$
BEGIN
  RETURN QUERY
  SELECT
    gcc.id,
    gcc.cc_assignment_id,
    gcc.comp_assignment_id,
    gcc.tp_assignment_id,
    gcc.devoir1_config,
    gcc.devoir2_config,
    gcc.out_max,
    gcc.is_published,
    gcc.average_all,
    gcc.average_comp,
    gcc.average_cc,
    gcc.average_dev,
    gcc.average_tp,
    gcc.min_all,
    gcc.max_all,
    gcc.min_comp,
    gcc.max_comp,
    gcc.min_dev,
    gcc.max_dev,
    gcc.updated_at
  FROM public.grade_calculation_configs gcc
  WHERE gcc.user_id = auth.uid()
    AND gcc.academic_year = p_academic_year
    AND gcc.trimester = p_trimester
    AND gcc.class_name = p_class_name
    AND gcc.subject = p_subject
  LIMIT 1;
END;
$$ LANGUAGE plpgsql;


-- (save_student_final_grades, get_teacher_student_final_grades,
--  delete_student_final_grades, get_student_final_grades_for_dashboard
--  supprimées — calcul des moyennes à la volée côté API)


-- ==============================================================================
-- 7. TABLE subject_teachers (Assignation prof ↔ matière/classe/trimestre)
-- Empêche deux enseignants de créer des devoirs pour la même matière
-- dans la même classe sur un même trimestre.
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.subject_teachers (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    school_id UUID NOT NULL,
    user_id UUID NOT NULL,
    class_name TEXT NOT NULL,
    subject TEXT NOT NULL,
    academic_year TEXT NOT NULL,
    trimester TEXT NOT NULL,
    created_at TIMESTAMPTZ DEFAULT now(),

    -- Un seul enseignant par (école, classe, matière, année, trimestre)
    CONSTRAINT unique_class_subject_trimester UNIQUE (school_id, class_name, subject, academic_year, trimester)
);

CREATE INDEX IF NOT EXISTS idx_subject_teachers_school ON public.subject_teachers (school_id);
CREATE INDEX IF NOT EXISTS idx_subject_teachers_class ON public.subject_teachers (class_name, academic_year, trimester);
CREATE INDEX IF NOT EXISTS idx_subject_teachers_user ON public.subject_teachers (user_id);

ALTER TABLE public.subject_teachers ENABLE ROW LEVEL SECURITY;

-- Lecture : tous les enseignants de l'école voient les assignations
CREATE POLICY "read_subject_teachers" ON public.subject_teachers
    FOR SELECT
    USING (
        school_id IN (
            SELECT school_id FROM public.users WHERE id = auth.uid()
        )
    );

-- Insertion : seul l'enseignant concerné peut s'assigner une matière
CREATE POLICY "insert_subject_teachers" ON public.subject_teachers
    FOR INSERT
    WITH CHECK (user_id = auth.uid());

-- Mise à jour : seul l'enseignant concerné peut modifier
CREATE POLICY "update_subject_teachers" ON public.subject_teachers
    FOR UPDATE
    USING (user_id = auth.uid());

-- Suppression : seul l'enseignant concerné peut supprimer
CREATE POLICY "delete_subject_teachers" ON public.subject_teachers
    FOR DELETE
    USING (user_id = auth.uid());


-- ==============================================================================
-- 8. CODES D'ACCÈS ÉTABLISSEMENT & DEMANDES D'ACCÈS (TICKETS)
-- ==============================================================================

-- TABLE school_access_codes (Codes d'activation par lycée)
CREATE TABLE IF NOT EXISTS public.school_access_codes (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    school_id UUID NOT NULL REFERENCES public.schools(id) ON DELETE CASCADE,
    code TEXT NOT NULL,
    is_active BOOLEAN NOT NULL DEFAULT true,
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_school_access_codes_unique_code 
    ON public.school_access_codes (UPPER(TRIM(code)));

CREATE INDEX IF NOT EXISTS idx_school_access_codes_school_id 
    ON public.school_access_codes (school_id);

ALTER TABLE public.school_access_codes ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Access codes are private" ON public.school_access_codes;
CREATE POLICY "Access codes are private" 
    ON public.school_access_codes 
    FOR ALL 
    USING (false);


-- TABLE access_requests (Tickets de demande pour nouveaux établissements)
CREATE TABLE IF NOT EXISTS public.access_requests (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    full_name TEXT NOT NULL,
    email TEXT NOT NULL,
    phone TEXT,
    school_id UUID REFERENCES public.schools(id) ON DELETE SET NULL,
    school_name TEXT NOT NULL,
    commune_id INTEGER REFERENCES public.communes(id) ON DELETE SET NULL,
    wilaya TEXT NOT NULL,
    city TEXT NOT NULL,
    subject TEXT NOT NULL,
    message TEXT,
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')),
    created_at TIMESTAMPTZ DEFAULT now(),
    processed_at TIMESTAMPTZ
);

ALTER TABLE public.access_requests ADD COLUMN IF NOT EXISTS phone TEXT;
ALTER TABLE public.access_requests ADD COLUMN IF NOT EXISTS school_id UUID REFERENCES public.schools(id) ON DELETE SET NULL;
ALTER TABLE public.access_requests ADD COLUMN IF NOT EXISTS commune_id INTEGER REFERENCES public.communes(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS idx_access_requests_status 
    ON public.access_requests (status, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_access_requests_school_id 
    ON public.access_requests (school_id);

ALTER TABLE public.access_requests ENABLE ROW LEVEL SECURITY;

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

DROP POLICY IF EXISTS "Requests are private" ON public.access_requests;
CREATE POLICY "Requests are private" 
    ON public.access_requests 
    FOR SELECT 
    USING (false);

-- RLS Écoles, Wilayas & Communes (lecture publique pour l'inscription & onboarding)
ALTER TABLE IF EXISTS public.schools ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Schools are readable by everyone" ON public.schools;
CREATE POLICY "Schools are readable by everyone" ON public.schools FOR SELECT USING (true);

ALTER TABLE IF EXISTS public.wilayas ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Wilayas are viewable by everyone" ON public.wilayas;
CREATE POLICY "Wilayas are viewable by everyone" ON public.wilayas FOR SELECT USING (true);

ALTER TABLE IF EXISTS public.communes ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Communes are viewable by everyone" ON public.communes;
CREATE POLICY "Communes are viewable by everyone" ON public.communes FOR SELECT USING (true);


-- FONCTIONS RPC SÉCURISÉES POUR LA VALIDATION DES CODES ET L'INSCRIPTION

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


-- ==============================================================================
-- 9. ESPACE ADMINISTRATEUR & GESTION DES TICKETS (oudjenaz31@gmail.com)
-- ==============================================================================

ALTER TABLE public.access_requests ADD COLUMN IF NOT EXISTS first_login_at TIMESTAMPTZ;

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

DROP POLICY IF EXISTS "Admin can manage access codes" ON public.school_access_codes;
CREATE POLICY "Admin can manage access codes" 
    ON public.school_access_codes 
    FOR ALL 
    USING (auth.jwt() ->> 'email' = 'oudjenaz31@gmail.com');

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
    IF COALESCE(auth.jwt() ->> 'email', '') <> 'oudjenaz31@gmail.com' THEN
        RAISE EXCEPTION 'Accès refusé. Privilèges administrateur requis.';
    END IF;

    SELECT * INTO v_req FROM public.access_requests WHERE id = p_request_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Demande introuvable avec l''ID %', p_request_id;
    END IF;

    IF v_req.school_id IS NOT NULL THEN
        v_school_id := v_req.school_id;
    ELSE
        v_commune_id := v_req.commune_id;
        IF v_commune_id IS NULL THEN
            SELECT id INTO v_commune_id FROM public.communes LIMIT 1;
        END IF;

        INSERT INTO public.schools (name, commune_id, approved)
        VALUES (v_req.school_name, COALESCE(v_commune_id, 1), true)
        RETURNING id INTO v_school_id;
    END IF;

    SELECT c.code INTO v_code 
    FROM public.school_access_codes c 
    WHERE c.school_id = v_school_id AND c.is_active = true 
    LIMIT 1;

    IF v_code IS NULL THEN
        IF p_custom_code IS NOT NULL AND trim(p_custom_code) <> '' THEN
            v_code := UPPER(trim(p_custom_code));
        ELSE
            v_code := UPPER(REGEXP_REPLACE(SUBSTRING(v_req.school_name FROM 1 FOR 3), '[^a-zA-Z]', 'X', 'g')) 
                      || '-' || TO_CHAR(NOW(), 'YYYY') || '-PROF';
        END IF;

        INSERT INTO public.school_access_codes (school_id, code)
        VALUES (v_school_id, v_code);
    END IF;

    UPDATE public.access_requests 
    SET status = 'approved', 
        school_id = v_school_id, 
        processed_at = now()
    WHERE id = p_request_id;

    RETURN QUERY
    SELECT 
        v_req.school_name,
        v_code,
        v_req.full_name,
        v_req.phone,
        v_req.email;
END;
$$;

DROP FUNCTION IF EXISTS public.reject_access_request(UUID);
CREATE OR REPLACE FUNCTION public.reject_access_request(p_request_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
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
-- 10. GESTION DES COMPTES ENSEIGNANTS (VISUALISATION, BLOCAGE, SUPPRESSION)
-- ==============================================================================

ALTER TABLE public.users ADD COLUMN IF NOT EXISTS is_blocked BOOLEAN NOT NULL DEFAULT false;
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS full_name TEXT;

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

    IF EXISTS (SELECT 1 FROM auth.users WHERE id = p_user_id AND email = 'oudjenaz31@gmail.com') THEN
        RAISE EXCEPTION 'Action impossible : vous ne pouvez pas bloquer le compte administrateur.';
    END IF;

    UPDATE public.users 
    SET is_blocked = p_blocked 
    WHERE id = p_user_id;

    RETURN true;
END;
$$;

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

    IF EXISTS (SELECT 1 FROM auth.users WHERE id = p_user_id AND email = 'oudjenaz31@gmail.com') THEN
        RAISE EXCEPTION 'Action impossible : vous ne pouvez pas supprimer le compte administrateur.';
    END IF;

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

    DELETE FROM auth.users WHERE id = p_user_id;
    DELETE FROM public.users WHERE id = p_user_id;

    RETURN true;
END;
$$;


-- ==============================================================================
-- 11. GESTION DU BLOCAGE DES ÉTABLISSEMENTS (ABONNEMENT / MOTIF ADMINISTRATIF)
-- ==============================================================================

ALTER TABLE public.schools ADD COLUMN IF NOT EXISTS is_blocked BOOLEAN NOT NULL DEFAULT false;
ALTER TABLE public.schools ADD COLUMN IF NOT EXISTS block_reason TEXT;

DROP POLICY IF EXISTS "Admin can manage schools" ON public.schools;
CREATE POLICY "Admin can manage schools" 
    ON public.schools 
    FOR ALL 
    USING (auth.jwt() ->> 'email' = 'oudjenaz31@gmail.com');

ALTER TABLE public.school_access_codes ADD COLUMN IF NOT EXISTS max_uses INTEGER;
ALTER TABLE public.school_access_codes ADD COLUMN IF NOT EXISTS current_uses INTEGER NOT NULL DEFAULT 0;
ALTER TABLE public.school_access_codes ADD COLUMN IF NOT EXISTS expires_at TIMESTAMPTZ;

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


-- ==============================================================================
-- 12. GESTION AVANCÉE DES CODES D'ACCÈS (CRÉATION MANUELLE, QUOTAS, EXPIRATION, RÉGÉNÉRATION)
-- ==============================================================================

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
-- 13. OUTILS DE SUPPORT PROFESSEUR (MODIFICATION NOM, MUTATION D'ÉTABLISSEMENT)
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

    UPDATE public.users
    SET full_name = v_final_name,
        school_id = v_final_school_id,
        wilaya = v_final_wilaya,
        city = v_final_city
    WHERE id = p_user_id;

    UPDATE auth.users
    SET raw_user_meta_data = COALESCE(raw_user_meta_data, '{}'::jsonb) || jsonb_build_object(
        'full_name', COALESCE(v_final_name, ''),
        'school_id', COALESCE(v_final_school_id::TEXT, ''),
        'wilaya', COALESCE(v_final_wilaya, ''),
        'city', COALESCE(v_final_city, '')
    )
    WHERE id = p_user_id;

    IF COALESCE(p_clear_classes, true)
       AND v_old_school_id IS NOT NULL
       AND p_new_school_id IS NOT NULL
       AND p_new_school_id IS DISTINCT FROM v_old_school_id THEN

        DELETE FROM public.teacher_classes WHERE user_id = p_user_id;

        -- Année active/entrante (juillet+ => YYYY/YYYY+1, jan-juin => YYYY-1/YYYY) pour préserver les archives antérieures
        v_target_year := CASE
            WHEN EXTRACT(MONTH FROM CURRENT_DATE) >= 7
                THEN TO_CHAR(CURRENT_DATE, 'YYYY') || '/' || (EXTRACT(YEAR FROM CURRENT_DATE)::INT + 1)::TEXT
            ELSE (EXTRACT(YEAR FROM CURRENT_DATE)::INT - 1)::TEXT || '/' || TO_CHAR(CURRENT_DATE, 'YYYY')
        END;

        INSERT INTO public.corrections_data (user_id, academic_year, data, updated_at)
        VALUES (p_user_id, v_target_year, '{"students": [], "assignments": [], "grades": {}}'::jsonb, now())
        ON CONFLICT (user_id, academic_year) DO UPDATE
        SET data = '{"students": [], "assignments": [], "grades": {}}'::jsonb,
            updated_at = now();

        DELETE FROM public.assignments
        WHERE user_id = p_user_id
          AND academic_year = v_target_year;

        IF to_regclass('public.grades_history') IS NOT NULL THEN
            EXECUTE 'DELETE FROM public.grades_history WHERE user_id = $1 AND academic_year = $2'
            USING p_user_id, v_target_year;
        END IF;
    END IF;

    RETURN true;
END;
$$;


