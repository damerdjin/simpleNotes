---
trigger: always_on
---

# Contexte & Règles du Projet — simpleNotes

## 1. Stack & Commandes
- **Frontend** : Vanilla JS (ES6 Modules, `"type": "module"` dans `package.json`), HTML5 multi-entrées, Tailwind CSS v4 (CDN), `translations.js` (FR/EN/AR avec RTL), `remarks.engine.js` / `remarks.messages.js`.
- **Dev & Build** :
  - `pnpm run dev` : serveur Vite 8 (`vite`).
  - `pnpm run start` : simulation Vercel (`vercel dev --listen 3001`).
  - `pnpm run build` : build de production custom (`node build.js`) générant `dist/` (minification HTML/CSS + copie de `src/` et des pages).
- **Backend & Cloud** : Vercel Edge Middleware (`middleware.js`), Vercel Serverless Functions (`api/`, Node.js), Supabase (PostgreSQL + RLS + Auth + RPC `SECURITY DEFINER`).

## 2. Architecture Réelle

### Points d'entrée HTML (`build.js` + racine)
- `index.html` : application enseignant principale (protégée par `middleware.js` via le cookie `auth_token`).
- `login.html`, `register.html` : authentification et inscription enseignant.
- `student-dashboard.html` : portail élève (auth par NIN + date de naissance ou mot de passe personnalisé).
- `reset-password.html`, `admin.html` : réinitialisation de mot de passe et interface d'administration.

### Organisation de `src/`
- `src/storage/` : couche de persistance hybride (`store.js`, `localStorage.adapter.js`, `supabase.adapter.js`, `settings.adapter.js`).
- `src/services/` : logique métier (`assignments.service.js`, `grades.service.js`, `history.service.js`, `relational-sync.service.js`).
- `src/ui/` : modules d'interface (`ui.js`, `auth.js`, `config.js`, `students.js`, `student-import-wizard.js`, `assignments.js`, `grades.js`, `summary.js`, `export.js`, `data-management.js`, `i18n.js`, `sanitize.js`, `supabase-client.js`, `dashboard.js`, `dashboard/{animations,charts,components,engine}.js`, `tabs/{tabs.controller.js,tabs.styles.css}`).

### Organisation de `api/` (Vercel Serverless)
- `api/_lib/` :
  - `supabase.js` : client Supabase `service_role` et wrapper CORS `allowCors()`.
  - `utils.js` : `getJwtSecret()`, `signToken()`, `verifyToken()`, `verifyTokenAndVersion()`, `setAuthCookie()`, `clearAuthCookie()`, `getUserIdFromRequest()`, `parseJsonBody()`.
  - `csrf.js`, `errorHandler.js` : protection CSRF (Double Submit Cookie) et gestion d'erreurs.
- `api/auth/` : `login.js`, `register.js`, `me.js`, `refresh.js`, `logout.js`.
- `api/student/` : `login.js`, `grades.js`, `change-password.js`, `logout.js`.
- Référentiel algérien : `api/wilayas/index.js`, `api/communes/index.js`, `api/schools/index.js`.

### Base de données & Migrations SQL actives
- **Stockage hybride** :
  - `corrections_data` (`(user_id, academic_year)` UNIQUE) : blob JSONB primaire (`students[]`, `assignments[]`, `grades{}`).
  - Tables relationnelles alimentées en arrière-plan (sync non-bloquante via `relational-sync.service.js`) : `students` (PK `TEXT` ID JS court), `assignments` (PK `TEXT` ID JS court, `is_visible`), `grades`, `grade_calculation_configs`, `classes`, `teacher_classes`, `subject_teachers`, `users`, `schools`, `user_settings`.
- **Migrations actives (`sql/`)** :
  - `sql/005_subject_teachers.sql` : unicité `(school_id, class_name, subject, academic_year, trimester)`.
  - `sql/006_security_hardening.sql` : durcissement des fonctions `SECURITY DEFINER` et migration des politiques RLS vers `public.users`.

### Gestion de l'état global
- État principal en mémoire : `window.data` (`students[]`, `assignments[]`, `grades{}`).
- `store.load()` : charge depuis Supabase (`corrections_data`) avec fallback transparent sur `localStorage` en cas d'échec réseau.
- `store.save()` : écrit immédiatement dans `localStorage`, puis upsert dans `corrections_data`, puis déclenche `relationalSyncService.sync()` en fire-and-forget.
- Verrouillage temporel des trimestres : `isTrimesterBlocked()` dans `src/ui/ui.js` (override de session non persisté via `window.allowPreviousTrimestersEdit`).
- Double authentification : JWT custom (`auth_token` HttpOnly + `csrf_token`) pour `middleware.js` et `api/*`, JWT Supabase côté SDK client (`src/ui/supabase-client.js`), et JWT élève (`student_token`) pour `api/student/*`.

## 3. Règles Obligatoires

### Sécurité
1. **Échappement XSS** : toute donnée dynamique injectée dans `innerHTML` ou dans un attribut événementiel HTML doit impérativement passer par `src/ui/sanitize.js` (`escapeHtml()` / `escapeJsArg()`).
2. **Secrets JWT stricts** : toujours récupérer le secret via `getJwtSecret()` (`api/_lib/utils.js`), qui lève une erreur si `process.env.JWT_SECRET` est absent. **Aucun fallback codé en dur** n'est toléré. Ne jamais exposer `JWT_SECRET` ni `SUPABASE_SERVICE_ROLE_KEY` côté client. Ne jamais journaliser (`console.log`) d'en-têtes `Cookie`/`Set-Cookie`, de NIN, de dates de naissance ou de jetons.
3. **Liste blanche CORS** : tout endpoint `api/` doit être enveloppé par `allowCors()` (`api/_lib/supabase.js`), qui restreint les origines à `localhost` / `127.0.0.1` / `[::1]`, aux previews `https://simple-notes*.vercel.app`, aux origines d'environnement (`VERCEL_*`, `ALLOWED_ORIGINS`) ou au `host` courant, et renvoie `403` sur les requêtes `OPTIONS` non autorisées.
4. **Politiques RLS via `public.users`** : ne jamais baser une politique RLS sur `user_metadata ->> 'school_id'`. Vérifier l'appartenance via `EXISTS (SELECT 1 FROM public.users u WHERE u.id = auth.uid() AND u.school_id IS NOT NULL AND u.school_id = ...)` (cf. `sql/006_security_hardening.sql`).
5. **Fonctions RPC `SECURITY DEFINER`** : toute fonction RPC `SECURITY DEFINER` (`check_student_login`, `get_student_visible_grades`, `update_student_password`, `get_student_auth_info`, `track_user_first_login`) doit fixer `SET search_path = public`, révoquer l'accès à `PUBLIC`, `anon`, `authenticated` (`REVOKE ALL`) et réserver l'exécution à `service_role` (`GRANT EXECUTE ... TO service_role`).

### Workflow
1. **GitNexus obligatoire** : avant toute modification d'une fonction, classe ou méthode partagée, interroger GitNexus (`context` et `impact({target, direction: "upstream"})`) et vérifier les changements avec `detect_changes()` avant commit. Si l'index est en retard par rapport à `HEAD`, réindexer via `node .gitnexus/run.cjs analyze` (ou `gitnexus analyze`).
2. **Exclusion des fichiers obsolètes** : ignorer et ne jamais modifier ni réintroduire les fichiers résiduels/sauvegardes (`src/ui/dashboard - Copie.js`, `*.bak`, `*.modified`, `index-save.html`, `index.html-save`, `old_index.html`, `cleanup_*.py`).
3. **Validation par build** : exécuter `pnpm run build` après chaque modification pour vérifier l'intégrité du build de production dans `dist/`.
