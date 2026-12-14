---
name: code-review
description: >-
  Protocole complet de revue de code pour simpleNotes (Vanilla JS ES Modules / React-TypeScript le cas échéant, Tailwind CSS, Supabase/SQL/RLS et déploiement Vercel).
  Utiliser ce skill dès qu'une revue de code, un audit de sécurité/performance ou une vérification pré-commit/pré-déploiement est demandé.
---

# Code Review Protocol — simpleNotes

Protocole structuré d'audit et de revue de code en **lecture seule** (ne pas modifier le code source sans accord explicite de l'utilisateur).

> **Note sur la stack du dépôt :** Vérifier systématiquement `package.json` avant d'exécuter les contrôles. Actuellement, `simpleNotes` utilise **Vanilla JS (ES Modules)**, **HTML5**, **Tailwind CSS v4 (CDN)**, **Supabase (PostgreSQL + RLS + client JS)**, **Vercel Serverless Functions (`api/`) & Edge Middleware (`middleware.js`)**, avec **Vite** en dev et **`node build.js`** en build. Les contrôles **TypeScript (`tsc`)** et **React** s'appliquent dès qu'un `tsconfig.json` ou des dépendances `react`/`typescript` sont présents dans le dépôt.

---

## Étape 0 — Pré-requis obligatoire : Analyse GitNexus (AVANT toute vérification de code)

Avant de lire ou d'auditer les fichiers en détail, cartographier l'architecture, la fraîcheur de l'index et le rayon d'impact via les outils MCP **GitNexus** :

1. **Vérifier l'état de l'index** :
   - Appeler `list_repos` ou lire `gitnexus://repo/simpleNotes/context`.
   - Si l'index est obsolète (*stale*, commits de retard par rapport à `HEAD`), vérifier `.gitnexus/meta.json` (`stats.embeddings`) et rafraîchir avec :
     - `npx gitnexus analyze` (si `embeddings === 0`)
     - `npx gitnexus analyze --embeddings` (si `embeddings > 0`)
2. **Cartographier les flux et zones critiques** :
   - Lire `gitnexus://repo/simpleNotes/clusters` et `gitnexus://repo/simpleNotes/processes`.
   - Identifier les flux liés à l'authentification, aux notes/devoirs, à la synchronisation Supabase et à l'administration avec `gitnexus_query({query: "..."})`.
3. **Analyser le contexte et l'impact des symboles cibles** :
   - Pour une revue de modifications en cours : exécuter `gitnexus_detect_changes({scope: "all"})` (ou `"staged"`).
   - Pour tout symbole critique ou modifié (auth, sync, RPC, store, middlewares) : exécuter **obligatoirement** :
     - `gitnexus_context({name: "<symbolName>"})` (appelants, appelés, participation aux processus)
     - `gitnexus_impact({target: "<symbolName>", direction: "upstream", maxDepth: 3})` (rayon d'impact `d=1` *WILL BREAK*, `d=2` *LIKELY AFFECTED*, `d=3` *MAY NEED TESTING*).
   - Signaler immédiatement tout risque **HIGH** ou **CRITICAL** dans le rapport.

---

## Étape 1 — Vérification Build & Typage (selon `package.json`)

Inspecter `package.json` (`scripts`, `dependencies`, `devDependencies`) et exécuter les vérifications correspondantes :

1. **Typage TypeScript (si applicable)** :
   - Vérifier la présence de `tsconfig.json` et de `typescript` dans `package.json`.
   - Si présent : exécuter `pnpm exec tsc --noEmit` (ou `npx tsc --noEmit`).
   - Si absent : consigner explicitement dans le rapport que TypeScript/React ne sont pas configurés dans le projet actuel.
2. **Build de production** :
   - Exécuter la commande `build` définie dans `package.json` (`pnpm run build` → `node build.js`).
   - Vérifier le code de sortie (`0`), la génération de `./dist`, et contrôler que `build.js` copie/minifie bien l'ensemble des pages HTML, modules `src/`, styles et assets actifs sans oublier de routes ou fichiers critiques.
3. **Hygiène du dépôt** :
   - Vérifier `git status` et repérer les fichiers résiduels, doublons (`* - Copie.js`, `*.bak`, `*.modified`, anciens scripts de nettoyage/migration à la racine) ou fichiers sensibles exposés.

---

## Étape 2 — Grille d'Audit Multi-Couches

### 2.1 Sécurité Supabase, SQL & RLS
- **Row Level Security (RLS)** :
  - Chaque table exposée dans `SUPABASE_SCHEMA.sql` et les migrations (`supabase_migration_*.sql`, `sql/*.sql`) doit activer `ENABLE ROW LEVEL SECURITY`.
  - Les politiques `SELECT`, `INSERT`, `UPDATE`, `DELETE` doivent vérifier `auth.uid()` ou des jointures d'appartenance (école/classe/matière) sans `USING (true)` ni `WITH CHECK (true)` permissifs en production.
- **Fonctions SQL & RPC (`SECURITY DEFINER`)** :
  - Vérifier `SET search_path = public` (ou schéma sûr) sur toute fonction `SECURITY DEFINER`.
  - Vérifier le contrôle d'autorisation interne (rôle admin/enseignant vérifié via `auth.uid()` et non via un paramètre client falsifiable).
- **Clés & Secrets** :
  - `SUPABASE_SERVICE_ROLE_KEY` et secrets JWT ne doivent **jamais** apparaître dans `src/`, `*.html`, ou le bundle `dist/`.
  - Vérifier `api/_lib/supabase.js` : présence de fallback secrets codés en dur, gestion des variables d'environnement manquantes, séparation client anon vs admin/service role.

### 2.2 Backend Vercel (`api/**/*.js` & `middleware.js`)
- **Authentification & Autorisation** :
  - Vérifier la validation JWT, l'expiration, les cookies (`HttpOnly`, `Secure`, `SameSite`), et la protection CSRF (`api/_lib/csrf.js`).
  - Vérifier que `middleware.js` protège toutes les routes sensibles (ex. `/`, `/index.html`, `/admin.html`, `/reset-password.html`) et ne journalise jamais d'en-têtes sensibles (`cookie`, `authorization`, tokens).
- **Validation des entrées & Erreurs** :
  - Validation stricte des méthodes HTTP (`POST`, `GET`, etc.), des corps JSON, des paramètres (IDs, NIN, codes d'accès), et absence de fuite de stack traces / détails internes SQL dans les réponses HTTP (`api/_lib/errorHandler.js`).
- **Configuration `vercel.json`** :
  - Vérifier les en-têtes de sécurité (`X-Frame-Options`, `X-Content-Type-Options`, `Referrer-Policy`, `CSP`, `Strict-Transport-Security`), le `outputDirectory` et le routage.

### 2.3 Typage TypeScript & Robustesse JavaScript
- *Si TypeScript actif* : absence de `any` implicite/explicite injustifié, typage strict des réponses Supabase/API, validation runtime aux frontières (ex. Zod).
- *Vanilla JS (stack actuelle)* :
  - Cohérence des imports/exports ES Modules, gestion des cas `null`/`undefined`, validation des conversions numériques (`Number`/`parseInt`), gestion complète des blocs `try/catch` sur les appels réseau et `localStorage`.
  - Absence d'erreurs silencieuses ou de fallback dangereux (ex. mode démo/bypass auth en prod).

### 2.4 Performance Frontend (React / Vanilla JS) & Tailwind CSS
- *Si React présent* : règles des Hooks, dépendances `useEffect`/`useMemo`/`useCallback`, évitement des re-rendus en cascade, `key` stables sur les listes, lazy loading des routes lourdes.
- *Vanilla JS & DOM (stack actuelle)* :
  - **XSS & DOM** : traquer les injections `innerHTML` / `insertAdjacentHTML` avec des données non échappées (noms d'élèves, remarques, classes, réponses API).
  - **Performance de rendu** : éviter les manipulations DOM dans des boucles sans `DocumentFragment` ou batching, les listeners non nettoyés/dupliqués, et les scripts CDN synchrones bloquants dans `<head>`.
  - **Tailwind CSS** : vérifier l'usage de `@tailwindcss/browser@4` en production (latence runtime vs CSS compilé), la cohérence des classes et du support RTL (`.rtl-layout` vs utilitaires logiques `ms-`/`me-`/`ps-`/`pe-`), et le poids/ordre de chargement de `styles.css`.
  - **PWA & Cache (`sw.js`)** : vérifier la stratégie de cache pour éviter de servir du JS/HTML périmé après déploiement Vercel.

### 2.5 Dépendances & Architecture GitNexus
- Croiser les constats avec le graphe GitNexus :
  - Fonctions à fort couplage (`d=1` élevé) sans tests ni garde-fous.
  - Flux d'exécution critiques (`processes`) impliquant `store.js`, `supabase.adapter.js`, `relational-sync.service.js`, `auth.js`, `grades.js`.
  - Code mort ou modules dupliqués non reliés aux points d'entrée.

---

## Étape 3 — Format du Rapport de Revue

Présenter obligatoirement le rapport structuré par niveau de sévérité avec **fichiers/lignes exacts**, **impact GitNexus**, et **recommandation concrète** (sans éditer le code source) :

1. **Contexte & Vérifications automatisées**
   - Stack détectée (vs stack cible), état de l'index GitNexus, résultat de `tsc` (ou N/A) et résultat du build (`node build.js`).
   - Synthèse de l'analyse d'impact GitNexus (symboles critiques et flux affectés).
2. **Bloquant** 🔴 — Vulnérabilités de sécurité (RLS, auth, secrets, XSS, bypass middleware), bugs critiques, casse de build ou régressions `d=1` avérées.
3. **Avertissement** 🟠 — Risques moyens, failles de validation, incohérences de configuration Vercel/Tailwind/PWA, dette technique à fort impact, goulots de performance.
4. **Suggestion** 🟡 — Améliorations de lisibilité, nettoyage de fichiers morts/doublons, migration progressive vers du typage/CSS compilé, bonnes pratiques.
