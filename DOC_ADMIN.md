# Documentation Complète — Portail d'Administration (`simpleNotes`)

Ce document décrit l'architecture, les fonctionnalités, la base de données et les procédures d'exploitation de l'espace **Super-Admin** et du système de gestion des accès enseignants.

---

## 1. Vue d'ensemble & Sécurité

### Accès Super-Admin
- **Compte autorisé** : `oudjenaz31@gmail.com` (contrôlé côté client dans [admin.html](file:///c:/Users/HomePC/Documents/DEV/simpleNotes/admin.html) et côté serveur dans chaque fonction SQL / politique RLS).
- **Mécanisme de sécurité** :
  - Toutes les actions d'administration passent par des fonctions PostgreSQL `SECURITY DEFINER` (`SET search_path = public`).
  - Chaque RPC vérifie `COALESCE(auth.jwt() ->> 'email', '') <> 'oudjenaz31@gmail.com'` avant toute lecture ou écriture.
  - Le compte administrateur principal est protégé contre l'auto-blocage (`admin_toggle_user_block`) et l'auto-suppression (`admin_delete_user`).

### Fichiers principaux impliqués
| Fichier | Rôle |
|---|---|
| [admin.html](file:///c:/Users/HomePC/Documents/DEV/simpleNotes/admin.html) | Interface d'administration (3 onglets, filtres, modales) |
| [register.html](file:///c:/Users/HomePC/Documents/DEV/simpleNotes/register.html) | Inscription enseignant par code d'accès établissement |
| [reset-password.html](file:///c:/Users/HomePC/Documents/DEV/simpleNotes/reset-password.html) | Page de définition du nouveau mot de passe après lien e-mail |
| [src/ui/auth.js](file:///c:/Users/HomePC/Documents/DEV/simpleNotes/src/ui/auth.js) | `verifySchoolAccessCode`, `register`, `checkAuth`, `resetPassword` |
| [build.js](file:///c:/Users/HomePC/Documents/DEV/simpleNotes/build.js) | Copie / minification de `admin.html` et `reset-password.html` dans `./dist` |
| [supabase_migration_admin.sql](file:///c:/Users/HomePC/Documents/DEV/simpleNotes/supabase_migration_admin.sql) | Script de migration SQL complet pour l'espace Admin |
| [SUPABASE_SCHEMA.sql](file:///c:/Users/HomePC/Documents/DEV/simpleNotes/SUPABASE_SCHEMA.sql) | Schéma de référence complet de la base Supabase |

---

## 2. Les 3 Onglets de `admin.html`

### Onglet 1 : Demandes d'accès (Tickets)
Permet de traiter les demandes envoyées par les enseignants depuis la page d'inscription.

- **KPI** : `En attente`, `Validées` (avec suivi du nombre de comptes ayant déjà effectué leur première connexion via `first_login_at`), `Rejetées`, `Total Tickets`.
- **Filtres** : par statut (`pending`, `approved`, `rejected`, `all`) et recherche texte (nom, établissement, ville, téléphone).
- **Actions** :
  - **Valider** (`#approve-modal` → RPC `approve_access_request`) :
    - Rattache un établissement existant ou crée automatiquement le nouvel établissement dans `public.schools`.
    - Réutilise son code d'accès actif ou en génère un (code personnalisé ou format auto `XXX-YYYY-PROF`), puis passe la demande à `approved`.
  - **Rejeter** (RPC `reject_access_request`) : passe la demande à `rejected`.
- **Suivi de première connexion** : trigger `on_auth_user_track_login` (`track_user_first_login()`) sur `auth.users` qui renseigne `access_requests.first_login_at` dès la première connexion réussie.

---

### Onglet 2 : Comptes Enseignants
Permet de superviser, modérer et dépanner les professeurs inscrits.

- **KPI** : `Total Enseignants`, `Comptes Actifs`, `Comptes Bloqués`, `Établissements`.
- **Filtres en cascade** : Wilaya → Commune → Établissement → Statut (`active` / `blocked`) + recherche par nom ou e-mail.
- **RPC de chargement** : `admin_get_teachers()` (retourne `user_id`, `email`, `full_name`, `school_id`, `school_name`, `wilaya`, `city`, `is_blocked`, `school_is_blocked`, `created_at`, `last_sign_in_at`, `classes_count`).
- **Actions disponibles sur une fiche enseignant** :
  1. **`Éditer / Mutation`** (`window.openEditTeacherModal` → modale `#edit-teacher-modal` → RPC `admin_update_teacher_support`) :
     - Permet de corriger le **nom complet** de l'enseignant.
     - Permet de changer son **établissement** (avec filtre par wilaya).
     - Synchronise `public.users` **et** `auth.users.raw_user_meta_data` (indispensable car les politiques RLS de `public.classes` et `public.students` lisent `school_id` depuis le JWT).
     - **Mutation automatique sécurisée** *(détails en Section 4 ci-dessous)* : lorsque l'établissement change vers un autre lycée, la case d'avertissement est **cochée automatiquement et verrouillée (`disabled`)** pour éviter tout oubli.
  2. **`Reset MDP`** (`window.sendTeacherPasswordReset`) :
     - Demande confirmation puis appelle `supabase.auth.resetPasswordForEmail(email, { redirectTo: window.location.origin + '/reset-password.html' })`.
     - L'e-mail est acheminé via le serveur SMTP personnalisé **Brevo** configuré dans Supabase.
  3. **`Bloquer` / `Débloquer`** (RPC `admin_toggle_user_block`) :
     - Suspend ou rétablit l'accès d'un professeur (`public.users.is_blocked`). Indisponible sur le compte administrateur principal.
  4. **`Supprimer`** (RPC `admin_delete_user`) :
     - Réassigne d'abord ses éventuels élèves partagés (`public.students`) à un autre enseignant du même établissement (ou à un collègue ayant des notes sur ces élèves) pour éviter toute suppression en cascade chez les autres professeurs, puis supprime définitivement le compte dans `auth.users` et `public.users`. Indisponible sur le compte administrateur principal.

---

### Onglet 3 : Établissements (Gestion & Codes d'Accès)
Permet de créer des établissements manuellement, gérer finement leurs codes d'accès et suspendre/réactiver un établissement entier.

- **KPI** : `Total Établissements`, `Actifs`, `Bloqués / Suspendus`, `Total Enseignants`.
- **Filtres** : Wilaya, Statut (`all`, `active`, `blocked`), Recherche (nom, commune, code).
- **RPC de chargement** : `admin_get_schools()`.
- **Actions disponibles** :
  1. **Créer un établissement & Code** (`#create-school-modal` → RPC `admin_create_school_with_code`) :
     - Sélection Wilaya / Commune, nom de l'établissement, code personnalisé ou auto-généré, quota maximum (`max_uses`) et date d'expiration (`expires_at`) optionnels.
     - Vérifie l'unicité du nom dans la commune et l'unicité du code.
  2. **Gestion avancée du Code d'Accès** (`#manage-code-modal`) :
     - **Modifier le code actif** (RPC `admin_update_access_code`) : ajuster `max_uses`, `expires_at` ou activer/désactiver (`is_active`) sans régénérer.
     - **Révoquer et régénérer** (RPC `admin_regenerate_school_code`) : désactive immédiatement l'ancien code actif et en crée un nouveau (utile en cas de fuite du code auprès d'élèves).
     - **Historique des codes** (RPC `admin_get_school_codes`) : affiche tous les anciens codes et le code actif avec leur compteur `current_uses / max_uses`.
  3. **Bloquer / Débloquer un établissement** (`#block-school-modal` → RPC `admin_toggle_school_block`) :
     - Passe `public.schools.is_blocked = true` avec un motif (`block_reason`).
     - Suspend l'accès des enseignants rattachés et bloque les nouvelles inscriptions sur les codes de cet établissement.

---

## 3. Gestion Avancée des Codes d'Accès à l'Inscription

### Contrôle côté base (`verify_school_access_code` & `get_school_classes_by_code`)
Lorsqu'un enseignant saisit un code dans [register.html](file:///c:/Users/HomePC/Documents/DEV/simpleNotes/register.html) :
1. [src/ui/auth.js](file:///c:/Users/HomePC/Documents/DEV/simpleNotes/src/ui/auth.js) appelle `verifySchoolAccessCode(code)` → RPC `verify_school_access_code`.
2. La RPC vérifie dans l'ordre :
   - Existence du code dans `public.school_access_codes`.
   - État non bloqué de l'établissement (`schools.is_blocked = false`).
   - État actif du code (`is_active = true`).
   - Non-expiration (`expires_at IS NULL OR expires_at >= now()`).
   - Respect du quota (`max_uses IS NULL OR current_uses < max_uses`).
3. En cas d'échec, un message d'erreur explicite (`error_message`) est renvoyé à l'utilisateur.
4. Lors de la création effective du compte dans `auth.users`, le trigger `handle_new_user()` :
   - Insère le profil dans `public.users` (`id`, `email`, `full_name`, `wilaya`, `city`, `school_id`).
   - Incrémente `school_access_codes.current_uses` pour le `access_code` stocké dans `raw_user_meta_data`.

---

## 4. Comportement lors d'une Correction de Nom ou Mutation d'Établissement

La fonction `admin_update_teacher_support` gère **trois cas distincts** sans risque d'erreur :

### Cas 1 : Simple correction du nom (ou rattachement initial d'un vieux compte sans `school_id`)
- Met uniquement à jour `public.users` et `auth.users.raw_user_meta_data`.
- **Aucune donnée élève, classe ou devoir n'est touchée.**

### Cas 2 : Mutation vers un autre établissement (`v_old_school_id IS NOT NULL` et différent du nouveau)
- Met à jour `public.users` et `auth.users.raw_user_meta_data` vers le nouvel établissement.
- Exécute **automatiquement** (sans case manipulable par erreur) :
  1. **Détachement des classes partagées** : `DELETE FROM public.teacher_classes WHERE user_id = p_user_id`.
  2. **Calcul de l'année scolaire active/entrante (`v_target_year`)** :
     - De **juillet à décembre** (`mois >= 7`) → `YYYY/YYYY+1`.
     - De **janvier à juin** (`mois < 7`) → `(YYYY-1)/YYYY`.
     *(Garantit qu'une mutation d'été ou de rentrée entre juillet et septembre ne touche jamais l'année qui vient de se terminer en juin.)*
  3. **Réinitialisation de `public.corrections_data` pour `v_target_year`** : remplace `data` par `{"students": [], "assignments": [], "grades": {}}` (la ligne vide est conservée afin d'empêcher [supabase.adapter.js](file:///c:/Users/HomePC/Documents/DEV/simpleNotes/src/storage/supabase.adapter.js) de retomber sur d'anciennes données en cache `localStorage`).
  4. **Suppression des devoirs/notes de `v_target_year`** : supprime `public.assignments` de l'année cible (ce qui supprime `public.grades` en cascade), ainsi que `public.grades_history` si la table existe.

### Préservation des données existantes et des collègues
- **Collègues de l'ancien établissement** : les lignes de `public.students` ne sont **pas** supprimées.
- **Archives des années précédentes** : les données personnelles (`corrections_data`, `assignments`, `grades`, élèves importés par l'enseignant) des années antérieures à `v_target_year` restent conservées dans le compte du professeur.
  - *Note* : si l'enseignant s'était uniquement abonné par le passé à une classe importée par un autre collègue de l'ancien lycée, la sécurité RLS par `school_id` ne lui permet plus d'accéder aux élèves partagés de l'ancien lycée après mutation.

---

## 5. E-mails SMTP (Brevo) & Réinitialisation de Mot de Passe

### Configuration retenue
- **Fournisseur SMTP** : **Brevo** configuré dans **Supabase → Authentication → SMTP Settings**.
- **Template Supabase (`Reset password`)** :
  - Le lien de réinitialisation est affiché avec `<p>{{ .ConfirmationURL }}</p>` afin d'éviter la réécriture de liens par le tracking de clics Brevo (`sendibt`), tout en conservant le lien direct de récupération Supabase.
- **Page cible** : [reset-password.html](file:///c:/Users/HomePC/Documents/DEV/simpleNotes/reset-password.html) (copiée dans `dist/reset-password.html` par [build.js](file:///c:/Users/HomePC/Documents/DEV/simpleNotes/build.js) pour Vercel et `localhost`).

---

## 6. Checklist d'Exploitation & Déploiement

1. **Base de données Supabase** :
   - Exécuter [supabase_migration_admin.sql](file:///c:/Users/HomePC/Documents/DEV/simpleNotes/supabase_migration_admin.sql) dans le **SQL Editor** de Supabase (ou mettre à jour uniquement la section concernée, ex : section 7 `admin_update_teacher_support`).
2. **Build de production** :
   - Lancer `pnpm run build` pour regénérer `./dist` (incluant `admin.html` et `reset-password.html`).
3. **Consigne à donner à un professeur muté en cours d'année** :
   - Exporter une sauvegarde JSON depuis l'application avant la mutation s'il souhaite garder une copie locale du trimestre écoulé.
   - Après validation dans `admin.html`, **se déconnecter puis se reconnecter** afin de rafraîchir son jeton JWT avec le nouveau `school_id`.

