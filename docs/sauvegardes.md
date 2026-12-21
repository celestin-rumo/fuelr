# Sauvegardes, restauration et retour à une version antérieure

Ce document dit ce qui est sauvegardé, où, quand, et comment revenir en arrière. Il se termine par la procédure de test, à refaire avant chaque mise en production importante et au moins une fois par trimestre.

> **Les workflows tournent depuis la branche par défaut, `dev`.** Le workflow **Ops** (la nuit, et ses opérations à la demande) n'existe pour GitHub qu'une fois `ops.yml` sur `dev`. Le déploiement, lui, prend ses scripts dans le commit qu'il déploie : la production n'est sauvegardée avant un déploiement qu'une fois `scripts/ops/` arrivé sur `main` — et tant qu'il n'y est pas, un déploiement de production s'arrête dès ses premières étapes, sans toucher aux conteneurs.

## Ce qui est sauvegardé

Une sauvegarde contient tout ce qui ne se reconstruit pas depuis le code :

- **la base PostgreSQL** (`db.dump`, `pg_dump` au format custom) : comptes, profils, foyers, recettes, semaine planifiée, journal, listes de courses, abonnements, consommation des modèles. Elle est relue en fin de sauvegarde, et une sauvegarde qui ne se relit pas est refusée ;
- **les photos des recettes** (`uploads.tar.gz`, le volume `recipe_media` monté sur `/var/lib/fuelr/media` du backend) : la base n'en garde que le chemin, et une bibliothèque restaurée sans elles n'affiche que des rectangles gris ;
- **un manifeste** (`manifest.txt`) : environnement, date, image du backend et de la base, la version qui tournait (`backend_revision`, le commit, lu dans les labels de l'image : le tag `staging` ou `latest` bouge à chaque déploiement), dernière migration Flyway, nombre de lignes des tables principales ;
- **les sommes de contrôle** (`SHA256SUMS`).

La base est sauvegardée **avant** les photos, exprès : une photo envoyée entre les deux se retrouve dans l'archive sans ligne qui la désigne — un fichier orphelin, quelques kilo-octets. L'ordre inverse donnerait une ligne qui désigne un fichier absent de la sauvegarde.

Une sauvegarde s'écrit dans un dossier `<nom>.partial` et ne prend son nom qu'à la toute fin, sommes de contrôle comprises. Une sauvegarde qui échoue en chemin s'efface d'elle-même. Une sauvegarde tuée net (panne, délai du workflow dépassé) laisse un `.partial` : `list`, `verify`, `restore`, la rétention et la copie hors serveur ne le voient pas, et la sauvegarde suivante le retire une fois qu'il a plus de deux heures (`PARTIAL_MAX_MINUTES`). `restore latest` ne peut donc jamais tomber sur une sauvegarde à moitié écrite.

Les **rôles** PostgreSQL ne sont pas dans un `pg_dump`. Fuelr n'en a qu'un, le propriétaire de la base : `ROLES_SQL` est vide dans `scripts/ops/env.sh`. Une migration qui accorderait un jour des droits à un autre rôle doit l'y ajouter, sans quoi `pg_restore --exit-on-error` refuserait le premier `GRANT`.

Ce qui n'est **pas** dans une sauvegarde, parce que ça vit ailleurs :
- le code et les images Docker, sur GitHub et ghcr.io ;
- les secrets, dans les secrets GitHub ;
- ce que les fournisseurs de modèles ont facturé (Anthropic, Hugging Face) : leur console fait foi (voir « Après une restauration »).

Ces sauvegardes contiennent des données personnelles (adresses e-mail, poids, journal alimentaire, allergies). Sur le serveur, elles ne sont lisibles que par l'utilisateur du runner GitHub (le dossier s'appelle `/home/infra-edge/…`, mais ce n'est pas un utilisateur). Hors du serveur, elles ne partent que chiffrées.

## Où

| Emplacement | Contenu |
|---|---|
| Serveur : `/home/infra-edge/backups/fuelr/<production\|staging>/<date>-<étiquette>/` | toutes les sauvegardes, en clair, droits `700` |
| Hors serveur : kDrive (WebDAV), dossier `fuelr/` | les mêmes, chiffrées par rclone (noms compris) — **à configurer**, voir plus bas |

Tant que la copie hors serveur n'est pas configurée, une panne du disque du serveur emporterait les données **et** leurs sauvegardes. Le workflow le rappelle à chaque nuit par un avertissement.

### Les anciennes sauvegardes (avant ce mécanisme)

Jusqu'à la v4.9.0, la production était sauvegardée par un minuteur systemd installé à la main (`fuelr-backup.timer`, 03:20 UTC), qui lançait `/opt/fuelr/scripts/backup.sh`. Ses fichiers sont **toujours sur le serveur et personne ne les efface** :

- `/var/backups/fuelr/<AAAA-MM-JJTHH-MM-SSZ>/` (ou le dossier nommé par `FUELR_BACKUP_DIR` dans `/etc/fuelr/backup.env`) : `database.dump`, `media.tar.gz`, `manifest.txt`. Les 14 dernières, production seulement ;
- `/tmp/fuelr-before-restore-<date>.dump` : la base d'avant une ancienne restauration, s'il y en a eu.

Leur forme n'est pas celle d'aujourd'hui (`db.dump`, `uploads.tar.gz`, `SHA256SUMS`) : `scripts/ops/restore.sh` ne les lit pas. Pour en restaurer une, reprendre le script de l'époque : `git show v4.9.0:scripts/restore.sh > /tmp/restore-ancien.sh`, puis `bash /tmp/restore-ancien.sh /var/backups/fuelr/<date>` (à blanc par défaut, `--into live` pour de vrai ; la procédure complète est dans `git show v4.9.0:BACKUPS.md`).

**À faire une fois sur le serveur**, à la main, quand la première sauvegarde de la nuit du workflow Ops a réussi — sans quoi deux mécanismes sauvegardent la production chaque nuit :

```bash
sudo systemctl disable --now fuelr-backup.timer
sudo rm /etc/systemd/system/fuelr-backup.timer /etc/systemd/system/fuelr-backup.service
sudo systemctl daemon-reload
crontab -l | grep fuelr ; sudo crontab -l | grep fuelr   # la variante cron de l'ancienne procédure : retirer la ligne s'il y en a une
```

`/opt/fuelr/scripts/backup.sh` et `/etc/fuelr/backup.env` ne servent alors plus à rien. `/var/backups/fuelr` se garde tant qu'on veut pouvoir remonter avant la première sauvegarde du nouveau mécanisme, puis s'efface à la main : au plus tard 90 jours après, comme le reste.

## Quand

| Moment | Étiquette | Où c'est fait |
|---|---|---|
| Chaque nuit à 01:30 UTC (03:30 l'été, 02:30 l'hiver), les deux environnements, puis vérification à blanc et copie hors serveur | `nightly` | workflow **Ops**, planifié |
| Avant chaque déploiement en production | `release-vX.Y.Z` pour une version, `pre-deploy` sinon | workflow **Deploy on Server** |
| Avant chaque déploiement de la recette | `pre-deploy` | workflow **Deploy on Server** |
| Avant chaque restauration ou retour en arrière | `pre-restore`, `pre-rollback` | scripts, automatiquement |
| À la demande | `manual` | workflow **Ops** → `backup` |

- **Rétention sur le serveur** : les 30 dernières sauvegardes par environnement, plus les 10 dernières `release-*`, et **aucune au-delà de 90 jours** (`RETENTION_DAYS`).
- **Rétention hors serveur** : 90 jours, réglable par la variable GitHub `OFFSITE_RETENTION_DAYS`.
- **Déploiement** : si la sauvegarde qui le précède échoue, il s'arrête avant de toucher aux conteneurs. La production reste alors sur la version d'avant.
- **Jamais deux à la fois** : un déploiement, la sauvegarde de la nuit et une opération Ops (restauration, retour en arrière…) du même environnement partagent un groupe de concurrence (`server-<dépôt>-<environnement>`) : le second attend la fin du premier, rien n'est annulé en cours de route. GitHub ne garde qu'un seul travail en attente par groupe : si deux déploiements arrivent pendant qu'un troisième tourne, seul le plus récent attend — et une sauvegarde de la nuit qui attendait derrière un déploiement peut céder sa place au déploiement suivant. Elle se relance alors à la main (Ops → `backup`).
- **Seule une poussée déploie** : une construction lancée à la main publie ses images sans rien déployer. Pour les mettre en ligne, lancer **Deploy on Server** à la main avec leur tag.
- **Une nuit manquée n'est pas rattrapée** : GitHub ne relance pas une planification tombée pendant que le serveur était éteint (l'ancien minuteur systemd le faisait, `Persistent=true`). Après une panne, lancer Ops → `backup`.

**Protection des données (LPD).** Une donnée effacée de la production (un compte supprimé, une photo retirée) survit dans les sauvegardes jusqu'à la fin de leur rétention, soit 90 jours au plus. La page « Confidentialité » du site ne parle pas encore des sauvegardes : y ajouter ce délai, et, **quand la copie hors serveur sera configurée**, « une copie chiffrée hors de notre serveur, en Suisse (kDrive d'Infomaniak) ».

## Les fichiers

| Fichier | Rôle |
|---|---|
| `scripts/ops/env.sh` | **le seul propre au projet** : nom du projet (`PROJECT`), dossiers et conteneurs de chaque environnement, volume des photos, réseau des vérifications, rôles à recréer, requêtes du manifeste, tables comptées, test de santé de l'API, pages demandées après un déploiement, rappel de fin de restauration |
| `scripts/ops/common.sh` | ce que tous les scripts partagent : dossier des sauvegardes, liste des sauvegardes terminées, volume, requête SQL |
| `backup.sh`, `verify.sh`, `restore.sh`, `list.sh`, `offsite.sh` | les opérations |
| `wait-api.sh` | attend l'API après une restauration ou un retour en arrière |
| `smoke.sh` | après chaque déploiement : demande les pages de `SMOKE_CHECKS` par le réseau docker, puis les redirections publiques de `SMOKE_REDIRECTS` |
| `.github/workflows/ops.yml` | la nuit et les opérations à la demande |
| `.github/workflows/deploy.yml` | le déploiement : sauvegarde, démarrage, `smoke.sh`, ménage des images |

Ces fichiers sont les mêmes dans tous les dépôts du serveur, `env.sh` et l'étape « Write .env » de `deploy.yml` mis à part : une correction s'y reporte telle quelle.

Propre à Fuelr dans `env.sh` : les vérifications d'après déploiement passent par le réseau interne du projet compose (`fuelr_app-internal`, `fuelr-staging_app-internal`) et non par `traefik-proxy`, parce que le backend n'est pas sur ce dernier. Ce nom, comme celui du volume (`fuelr_recipe_media`), vient du nom du dossier de déploiement : renommer `/home/infra-edge/fuelr` oblige à les revoir.

## Le workflow Ops

GitHub → Actions → **Ops (sauvegardes, restauration, retour en arrière)** → *Run workflow*. En ligne de commande : `gh workflow run ops.yml -f operation=… -f environment=…`.

| operation | Ce que ça fait | Champs |
|---|---|---|
| `backup` | Une sauvegarde maintenant | environment |
| `list` | Les sauvegardes : nom, taille, dernière migration, version | environment |
| `verify` | Restaure une sauvegarde **à blanc**, dans une base jetable, et recompte tout. Ne touche pas à l'environnement | environment, backup |
| `restore` | Remet une sauvegarde (base et photos) **et** lance la version qui va avec | environment, backup, version, confirm |
| `rollback` | Relance une version antérieure **sans toucher aux données** | environment, version, confirm |
| `offsite-push` | Copie hors serveur maintenant | environment |
| `offsite-pull` | Rapatrie une copie distante sur le serveur, puis la vérifie | environment, backup |

- **backup** : un nom de la liste, ou `latest`.
- **version** : un tag de version (`v4.9.0`) ou le sha complet d'un commit. Toutes les images portent le sha de leur commit ; c'est ce que `list` affiche dans sa dernière colonne.
- **confirm** : retaper le nom de l'environnement, sans quoi rien ne se passe.
- **Une restauration commence par une sauvegarde `pre-restore`** : on défait une restauration en restaurant celle-ci.

## Revenir à une version précédente

### Choisir l'opération

| Situation | Opération |
|---|---|
| Une version casse un écran ou un parcours, **les données sont saines** | `rollback` vers la version précédente |
| Des données sont perdues ou abîmées : mauvaise manipulation, migration ratée | `restore` de la dernière sauvegarde saine, avec la version inscrite dans son manifeste |
| Revenir à l'état exact d'avant une mise en production | `restore` de la sauvegarde `release-vX.Y.Z` de cette version, avec la version **précédente** |

### Pas à pas, en production

1. **Repérer la version à relancer.** La liste des tags de version : `git tag --sort=-v:refname | head`, ou GitHub → Releases. On prend en général celle d'avant, par exemple `v4.8.1` si `v4.9.0` pose problème.
2. **Si les données sont saines** : Ops → `rollback`, environment `production`, version `v4.8.1`, confirm `production`. Une sauvegarde `pre-rollback` est prise d'abord, puis la version est relancée avec son propre fichier compose, et le workflow attend que l'API réponde.
3. **Si des données sont abîmées** :
   - Ops → `list` pour choisir la sauvegarde ;
   - Ops → `verify` sur celle-ci ;
   - Ops → `restore`, avec backup = son nom, version = celle que `list` affiche pour cette sauvegarde (`backend_revision` du manifeste), confirm `production`.
4. **Contrôler de vrais écrans** : `https://fuelr.celestinrumo.ch/fr`, une connexion, la bibliothèque, une recette qui a une photo.
5. **Corriger en avant.** Un retour en arrière dure jusqu'au prochain déploiement de `main`, qui relance `latest`. On corrige sur `dev`, on teste en recette, puis on sort une nouvelle version.

### Une version antérieure sur un schéma plus récent

Un retour en arrière ne défait pas les migrations Flyway : la version antérieure démarre sur le schéma de la version qu'elle remplace. Cela tient tant que les migrations entre les deux n'ont fait qu'ajouter (des tables, des colonnes facultatives ou avec une valeur par défaut) : Hibernate, en `validate`, ignore ce qu'il ne connaît pas. Une migration qui supprime, renomme ou rend obligatoire doit le dire dans ses notes de version (`releases-notes/<tag>.md`) ; dans ce cas, revenir en arrière passe par `restore`, pas par `rollback`. Ce chemin n'a pas encore été éprouvé sur Fuelr : le faire en recette (« Le test », étape 4) avant d'en avoir besoin.

## Après une restauration

Une restauration remet la base et les photos à l'heure de la sauvegarde. Pour la période entre la sauvegarde et la restauration :

- **Les comptes créés, les recettes, la semaine, le journal et les photos ajoutés entre-temps** sont perdus. Il faut prévenir les personnes concernées.
- **Les liens envoyés par e-mail entre-temps** (confirmation d'adresse, mot de passe oublié) ne valent plus rien : leur jeton n'est plus dans la base. La personne en redemande un.
- **Les appels aux modèles faits entre-temps** restent facturés chez Anthropic et Hugging Face, mais ne sont plus dans `ai_usage` : le budget du mois repart du niveau de la sauvegarde, et la page des coûts de l'opérateur sous-estime le mois. La console du fournisseur fait foi.
- **`ADMIN_EMAIL` est relu au démarrage** : le compte de l'opérateur retrouve son rôle tout seul, même si la sauvegarde date d'avant.

## La copie hors serveur (kDrive)

La copie part chaque nuit, chiffrée par rclone. kDrive ne voit que des noms et des contenus illisibles, et le serveur ne garde aucun fichier de configuration : tout vient des secrets GitHub.

**Mise en place, une fois :**

1. **Dans kDrive** : créer un dossier dédié (par exemple `Sauvegardes`), puis un **mot de passe d'application** dans les paramètres du compte Infomaniak. Jamais le mot de passe du compte.
2. **Relever l'adresse WebDAV** du kDrive : `https://<identifiant>.connect.kdrive.infomaniak.com/<dossier>`. L'identifiant est visible dans l'adresse du kDrive.
3. **Choisir une phrase de chiffrement longue**, et un second secret de chiffrement, puis les ranger **hors du serveur**, dans un gestionnaire de mots de passe. Sans eux, les copies sont illisibles, y compris pour nous.
4. **Poser les secrets GitHub** :

   | Secret | Valeur |
   |---|---|
   | `OFFSITE_WEBDAV_URL` | l'adresse WebDAV |
   | `OFFSITE_WEBDAV_USER` | l'identifiant (e-mail du compte Infomaniak) |
   | `OFFSITE_WEBDAV_PASS` | le mot de passe d'application |
   | `OFFSITE_CRYPT_PASSWORD` | la phrase de chiffrement |
   | `OFFSITE_CRYPT_SALT` | le second secret |

   Facultatif : la variable `OFFSITE_RETENTION_DAYS` (90 par défaut).
5. **Éprouver** : Ops → `offsite-push` (recette), puis `offsite-pull` d'une sauvegarde de la liste. Le pull vérifie la copie rapatriée.

**Récupérer sans le serveur** : si le serveur est perdu, on installe rclone ailleurs et on le configure avec les mêmes valeurs (une destination WebDAV, et une destination `crypt` sur `remote:fuelr`). Cela permet de lister les copies, de les rapatrier, puis de les restaurer sur un nouveau serveur avec `restore.sh`.

## Le test

À faire **en recette**, au moins une fois par trimestre et avant toute mise en production qui touche aux migrations. Le journal de chaque étape (Actions) garde la trace du test.

1. **Sauvegarder** : Ops → `backup`, staging. Noter le nom (fin du journal : `BACKUP=…`).
2. **Vérifier à blanc** : Ops → `verify`, staging, backup = ce nom. Le journal recompte les tables et termine par `VERIFIED=…`.
3. **Changer quelque chose** : sur `https://staging.fuelr.celestinrumo.ch`, créer une recette « test restauration » avec une photo.
4. **Revenir à une version antérieure** : Ops → `rollback`, staging, version = le sha d'un commit plus ancien de `dev`, confirm `staging`. Vérifier que l'API répond, que l'application est bien l'ancienne (une fonction récente est absente) et que la recette de test est **toujours là** : un retour en arrière ne touche pas aux données.
5. **Restaurer** : Ops → `restore`, staging, backup = le nom de l'étape 1, version = le sha actuel de `dev`, confirm `staging`. Vérifier que l'API répond, que l'application est la version actuelle, que la recette de test a **disparu** et qu'une recette plus ancienne affiche encore sa photo.
6. **Défaire la restauration** : restaurer la sauvegarde `pre-restore` créée à l'étape 5. La recette de test revient, avec sa photo.
7. **Copie hors serveur** (une fois configurée) : `offsite-push`, puis `offsite-pull` de la sauvegarde de l'étape 1.
8. **Remettre la recette en ordre** : Ops → `rollback`, staging, version = le sha actuel de `dev`, ou pousser `dev`.

### Dernier test

| Date | Où | Résultat |
|---|---|---|
| 21.12.2026 | hors serveur, conteneurs jetables (« Tester les scripts sans serveur »), images de production construites depuis `dev`, `postgres:17` réglé comme en production | Sauvegarde (base à 34 migrations, 3 recettes, 3 photos en `0600` root), vérification à blanc, liste ; destruction (recettes et 500 aliments effacés, photos retirées) puis restauration : les lignes et les photos reviennent à l'identique, le backend reste arrêté, puis l'API répond, `smoke.sh` passe et une connexion par le frontend affiche les trois recettes. Échecs éprouvés : restauration sans `CONFIRM` refusée, base vide refusée sans laisser de dossier, sauvegarde tuée par `kill -9` (un `.partial` que ni `list`, ni `verify`, ni `restore latest` ne prennent, retiré par la rétention après deux heures), sommes de contrôle fausses, rétention 30 + 10 + 90 jours, copie hors serveur sans secrets (avertissement, code 0). Les redirections publiques de production ont été demandées au site en ligne. **Non éprouvés** : les workflows eux-mêmes (ils ne se répètent pas hors de GitHub), le retour en arrière vers une version antérieure, la copie hors serveur réelle. |

Pour un retour en arrière vers une image qui n'est plus sur le serveur, il faut pouvoir la tirer de ghcr.io : le workflow s'y connecte avec son propre jeton ; à la main, il faut un jeton `read:packages`.

## Tester les scripts sans serveur

Chaque valeur d'`env.sh` se surcharge par l'environnement. On peut donc éprouver les scripts sur des conteneurs jetables, sans toucher à rien. `PROJECT=t` suffit à tout renommer d'un coup — conteneurs `t-staging-database`, `t-staging-backend`, `t-staging-frontend`, volume `t-staging_recipe_media`, réseau `t-staging_app-internal`, base jetable `t-verify-…` :

```bash
docker network create t-staging_app-internal && docker volume create t-staging_recipe_media
docker run -d --name t-staging-database --network t-staging_app-internal \
  -e POSTGRES_DB=fuelr -e POSTGRES_USER=fuelr -e POSTGRES_PASSWORD=fuelr postgres:17
# le backend crée le schéma au démarrage (Flyway) ; lui donner le volume sur /var/lib/fuelr/media,
# DB_URL=jdbc:postgresql://t-staging-database:5432/fuelr, puis insérer quelques lignes et déposer un fichier
export PROJECT=t BACKUP_ROOT=/tmp/backups
scripts/ops/backup.sh staging manual
scripts/ops/verify.sh staging latest
CONFIRM=staging scripts/ops/restore.sh staging <nom>
```

Les échecs se répètent de la même façon : une base vide (`backup.sh` refuse et ne laisse aucun dossier), une sauvegarde tuée en chemin (`kill -9` pendant `backup.sh` : il reste un `.partial`, que `list.sh` ne montre pas et que `restore.sh … latest` ne prend pas), un fichier abîmé (`verify.sh` et `restore.sh` refusent sur les sommes de contrôle).

Avant de pousser une modification des scripts : `docker run --rm -v "$PWD":/mnt:ro -w /mnt koalaman/shellcheck:stable -x scripts/ops/*.sh` ne doit rien afficher.

Pour la copie hors serveur, un faux kDrive local suffit : `docker run -d -p 18099:8080 rclone/rclone:1.68 serve webdav /data --addr :8080 --user u --pass p`, avec `OFFSITE_WEBDAV_URL=http://172.17.0.1:18099`.

## En ligne de commande sur le serveur

```bash
# en tant qu'utilisateur du runner, depuis un clone du dépôt ou une copie de scripts/ops :
# git archive origin/dev scripts/ops | ssh <serveur> 'mkdir -p /tmp/fuelr-ops && tar x -C /tmp/fuelr-ops'
scripts/ops/backup.sh production manual
scripts/ops/list.sh production
scripts/ops/verify.sh production latest
CONFIRM=staging scripts/ops/restore.sh staging 20261221-013000-nightly   # laisse le backend arrêté
# puis lancer la version voulue : IMAGE_TAG dans .env, docker compose pull && up -d, scripts/ops/wait-api.sh staging
```
