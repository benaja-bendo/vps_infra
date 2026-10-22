# Registre des décisions — infrastructure de production (vps_infra)

> Statut : à jour au 28 septembre 2026 · **Fait autorité sur** : les décisions en vigueur qui ne changent que ce dépôt (provisioning Ansible du VPS). Les décisions qui touchent plusieurs dépôts (écritures en production, CDN devant mibeko.fr, sauvegardes et effacement des comptes…) sont dans le registre transverse (`docs/decisions.md` du monorepo, dépôt `mibeko-docs`), qui donne aussi le gabarit et les règles (D-001).

Identifiants `INFRA-NNN`, jamais réutilisés ; une nouvelle décision s'ajoute à la fin. Les décisions reprises le 28/09/2026 ne portent « Écarté » et « On rouvre si » que si l'original les donnait ; texte d'origine : `docs/_archive/2026-09-28-journal-decisions-2026-07-a-09.md` (dépôt `mibeko-docs`).

### INFRA-001 · 2026-08-13 · Portainer et MinIO ne sont plus publiés sur l'internet
**Statut** : en vigueur · **Réf.** : `docs/_archive/2026-08-13-audit-vps-infrastructure.md` (dépôt `mibeko-docs`)

**Décision** : les routeurs Traefik sont retirés ; l'accès passe uniquement par un tunnel SSH. MinIO garde le réseau `proxy`, par lequel l'application, la file, le scheduler et le Python joignent le stockage. Portainer est publié sur `127.0.0.1:9002`.
**Contexte** : les deux services répondaient 200 sur l'internet public, protégés par des mots de passe restés aux valeurs par défaut. Portainer monte le socket Docker : c'était un accès root à l'hôte.
**Écarté** : ajouter une authentification basique (la route publique ne servait à rien).
**Conséquences** : la serrure n'est pas changée. Un même mot de passe par défaut sert encore à plusieurs services, et la rotation ainsi que les comptes de moindre privilège restent à faire.

### INFRA-002 · 2026-08-16 · Le corpus MinIO est sauvegardé hors du VPS, en historique versionné, jamais en miroir destructif
**Statut** : en vigueur · **Réf.** : rôle `corpus_backup`, dashboard#32

**Décision** : un service `systemd` exécute `mc`, épinglé par digest, avec un compte source en lecture seule, vers Infomaniak Object Storage (versionnage Swift activé). On lance `mc mirror --overwrite --retry`, jamais `--remove` : une suppression à la source ne doit pas effacer la dernière copie hors site. Un orphelin sous un préfixe immuable (les PDF d'origine, dans `source/`) fait échouer la vérification. Une disparition légitime s'acquitte nommément (`corpus_backup_acknowledged_orphans`).
**Écarté** : `mibeko:backup-minio`, qui monte le ZIP du bucket en mémoire et dépasse celle du VPS.

### INFRA-003 · 2026-08-31 · Chaque conteneur borne ses logs, journald a un plafond, l'alerte disque a son propre rôle
**Statut** : en vigueur · **Réf.** : rôle `host_guardrails`, dashboard#30

**Décision** :
- **logs Docker** : rotation `20m` × 3 déclarée dans chaque Compose, pas dans `daemon.json`, pour éviter un redémarrage global du démon ;
- **journald** : plafond permanent de 500 Mo ;
- **alerte disque** : un timer de cinq minutes, seuils 80 % et 90 %, qui pingue Healthchecks.io, dans le rôle `host_guardrails`, jamais dans `setup` (le rejouer ferait un `dist-upgrade`). Le canal de l'alerte disque reste distinct de celui des sauvegardes.

**Contexte** : le disque a saturé le 10/08 et a mis PostgreSQL en panne.

### INFRA-004 · 2026-09-23 · Le journal Traefik garde trois en-têtes, sur environ dix jours
**Statut** : en vigueur · **Réf.** : D-011

**Décision** : on conserve `Cf-Connecting-Ip`, `Cf-Ipcountry` et `User-Agent`, avec `defaultmode=drop` pour le reste. Traefik est la seule exception à la borne de logs : `50m` × 10, fichiers compressés. `Cf-Connecting-Ip` ne fait foi que si `ClientHost` appartient aux plages de Cloudflare.
**Contexte** : depuis le CDN, une vague de sondes XSS (22 et 23/09) était impossible à attribuer.
**Écarté** : `forwardedHeaders.trustedIPs` (change ce que reçoivent les backends, et donc les quotas) ; une rétention plus longue sur un disque qui a déjà saturé.
**Conséquences** : l'IP et le User-Agent sont des données personnelles, gardées une dizaine de jours pour la sécurité. Allonger cette durée exige une nouvelle décision.

### INFRA-005 · 2026-10-22 · Les données de La Grenaille sont sauvegardées chaque nuit, chiffrées, chez Swiss Backup
**Statut** : proposée (rôle écrit et testé en local, pas encore appliqué à la production) · **Réf.** : rôle `backup`

**Décision** : un timer systemd lance chaque nuit un `pg_dump` de chaque base du conteneur `postgres` et une copie du dossier de données du conteneur `minio`, qu'`restic` chiffre puis envoie à Swiss Backup (Infomaniak, Suisse, 200 Go inclus avec le VPS Lite). Rotation 14 jours / 8 semaines / 12 mois. Le rôle est inerte sauf `backup_enabled: true`. Le script ne fait que lire la production.
**Contexte** : le VPS Lite n'a pas de snapshots (« Snapshots : non » sur la page produit Infomaniak) et rien d'autre ne sauvegardait la base ni les fichiers des clients : Swiss Backup était à 0 Go utilisé.
**Écarté** : VPS Cloud pour obtenir un snapshot (environ 38 CHF/mois contre 2,70 CHF) ; un snapshot de disque seul, incohérent pour une base en marche et sans test de restauration ; `mc mirror` pour les fichiers (perd les métadonnées d'objet et sert un seul usage).
**Conséquences** : la clé `backup_restic_password` doit être conservée hors du serveur et de la machine Ansible. Un test de restauration (`lagrenaille-restore-test`) est livré avec le rôle et doit être rejoué de temps en temps. Rien ne prévient si le timer ne tourne plus : la surveillance est dans le dépôt back (`backup-watchdog`).

