# Rôle `backup` — sauvegarde quotidienne de La Grenaille

Sauvegarde les **données des clients** du VPS de La Grenaille et les envoie, chiffrées, **hors du serveur**, chez **Swiss Backup** (Infomaniak, Suisse).

> **Inerte par défaut.** Ce dépôt sert aussi à d'autres serveurs. Le rôle ne fait rien tant que `backup_enabled: true` n'est pas dans `group_vars/vps.yml` du serveur concerné.

## Ce qui est sauvegardé

| Quoi | Comment |
|---|---|
| Toutes les bases PostgreSQL du conteneur `postgres` | un `pg_dump -Fc` par base, vérifié lisible (`pg_restore --list`), plus les rôles (`pg_dumpall --globals-only`) |
| Fichiers des clients (KBIS, douanes, factures, STL, moules) | copie du dossier de données du conteneur `minio` (`docker cp`) |

**Ce qui ne l'est pas** : le code (GitHub), les secrets (secrets GitHub et `group_vars`), les certificats Let's Encrypt (refaits au démarrage de Traefik), les journaux.

Le script ne **lit** que la production : il n'écrit ni dans la base ni dans MinIO.

## Comment

- Un timer systemd (`lagrenaille-backup.timer`) lance chaque nuit à 03:30 (heure du serveur) le service `lagrenaille-backup.service`, qui exécute `/usr/local/sbin/lagrenaille-backup`.
- [restic](https://restic.net) chiffre côté serveur (la clé reste chez nous), déduplique, et envoie vers un conteneur Swift de Swiss Backup (`swift:lagrenaille-backups:/`).
- Rotation : 14 jours, 8 semaines, 12 mois. Le dimanche : `restic check`.
- Par défaut, les dumps restent trois jours sur le serveur. Sur La Grenaille, `backup_keep_local_dumps: 0` limite les copies locales à la durée du traitement. La restauration dépend de Swiss Backup.
- En cas de réussite, `/var/lib/lagrenaille-backup/last-success` reçoit l'horodatage : c'est ce que lit la surveillance.

## Variables

Dans `group_vars/vps.yml` (gitignoré) ; modèle dans `group_vars/vps.example.yml`. Valeurs par défaut dans `defaults/main.yml`.

- `backup_enabled: true`
- `backup_os_auth_url`, `backup_os_username`, `backup_os_password`, `backup_os_project_name` : la page de l'appareil dans Swiss Backup, onglet « Informations de connexion ». Le mot de passe se génère sur cette page.
- `backup_restic_password` : **la clé de chiffrement. Sans elle, les sauvegardes sont définitivement illisibles.** La garder dans un gestionnaire de mots de passe, **hors de ce Mac et hors du VPS** : si les deux disparaissent avec le serveur, les sauvegardes aussi.

## Installer (opération sur la production : autorisation humaine requise)

```bash
# 1. Voir l'écart sans rien appliquer (se connecte au serveur)
ansible-playbook playbook.yml --tags backup --check --diff

# 2. Installer, sans lancer de sauvegarde
ansible-playbook playbook.yml --tags backup

# 3. Première sauvegarde + test de restauration
ansible-playbook playbook.yml --tags backup -e backup_run_now=true
```

Toujours avec `--tags backup` : le playbook contient d'autres rôles qui ne concernent pas ce serveur.

Ce que l'installation modifie : installe le paquet `restic`, crée `/var/lib/lagrenaille-backup`, `/etc/lagrenaille-backup.env` (0600, root), deux scripts dans `/usr/local/sbin`, un service et un timer systemd. **Rien ne redémarre** : ni Docker, ni les conteneurs, ni l'application. Retour arrière : `systemctl disable --now lagrenaille-backup.timer`, puis supprimer ces fichiers ; les sauvegardes déjà envoyées restent chez Swiss Backup.

Pendant l'installation, la tâche « Lire le pilote de stockage de l'API » affiche une alerte si `STORAGE_DRIVER` n'est pas `minio` : les fichiers des clients seraient alors dans le conteneur de l'API, **absents de cette sauvegarde et perdus à chaque déploiement**.

## Vérifier que ça tourne

```bash
systemctl list-timers lagrenaille-backup.timer     # prochaine exécution
journalctl -u lagrenaille-backup.service -n 50     # dernière exécution
cat /var/lib/lagrenaille-backup/last-success       # date de la dernière réussite
sudo bash -c '. /etc/lagrenaille-backup.env && restic snapshots'   # ce qui est chez Swiss Backup
```

## Tester la restauration (à faire après l'installation, puis régulièrement)

```bash
sudo /usr/local/sbin/lagrenaille-restore-test
```

Restaure la dernière sauvegarde depuis Swiss Backup dans une **base jetable** (conteneur éphémère, même image que la production), compare les nombres de lignes table par table avec la production, vérifie que les fichiers MinIO sont présents. Termine par `TEST DE RESTAURATION RÉUSSI`, ou échoue.

## Restaurer pour de bon (serveur perdu ou données corrompues)

1. Refaire un serveur avec ce dépôt (rôles `setup`, `traefik`, `postgres`, `minio`) puis redéployer l'application par la CI.
2. Installer `restic` et recréer `/etc/lagrenaille-backup.env` (le rôle le fait) avec **la même clé `backup_restic_password`**.
3. Récupérer la sauvegarde :
   ```bash
   sudo bash -c '. /etc/lagrenaille-backup.env && restic restore latest --host lagrenaille --target /tmp/restauration'
   ```
   (ou `restic snapshots` pour choisir une date, puis `restic restore <id> …`).
4. Base : pour chaque `…/staging/postgres/<base>.dump`, **dans une base vide** :
   ```bash
   docker exec -i postgres createdb -U "$POSTGRES_USER" <base>
   docker exec -i postgres pg_restore -U "$POSTGRES_USER" --no-owner -d <base> < <base>.dump
   ```
   Ne jamais restaurer par-dessus la base en production sans l'avoir sauvegardée juste avant.
5. Fichiers : copier `…/staging/minio/.` dans le dossier de données du conteneur `minio` (`docker cp <dossier>/. minio:/data/`), puis `docker restart minio`.
6. Vérifier dans l'application : connexion, une commande, un document.

## Si la sauvegarde échoue avec « Authorization Failed »

Le mot de passe de l'appareil Swiss Backup est refusé (changé, régénéré ou expiré). Le script s'arrête avant d'envoyer quoi que ce soit : ni la base ni MinIO ne sont touchées, le dossier temporaire est supprimé.

1. Dans le manager Infomaniak : Swiss Backup → l'appareil → « Informations de connexion » → **Générer un nouveau mot de passe**. L'ancien cesse de fonctionner.
2. Le mettre dans `backup_os_password` (`group_vars/vps.yml`), puis rejouer `ansible-playbook playbook.yml --tags backup` pour réécrire `/etc/lagrenaille-backup.env`.
3. Relancer `ansible-playbook playbook.yml --tags backup -e backup_run_now=true`.

La clé de chiffrement `backup_restic_password` n'a rien à voir avec ce mot de passe : ne jamais la changer une fois un dépôt créé.

## Limites connues

- La copie de MinIO est faite sur un MinIO en marche. Les écritures sont rares (téléversements par les administrateurs) et la sauvegarde passe à 03:30 ; un fichier téléversé pile pendant la copie peut manquer, il sera pris la nuit suivante.
- Rien ne prévient si le **serveur lui-même** ne lance plus la sauvegarde. La surveillance (`backup-watchdog` dans le dépôt back) lit `last-success` chaque matin et échoue si la dernière réussite a plus de 25 h.
