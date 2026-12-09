# Monitoring des logs Docker — Grafana + Loki + Alloy

Stack autonome pour un serveur Docker Compose dont le reverse proxy (nginx-proxy) est déjà présent sur le réseau Docker externe `lb_web`. Les accès sont ouverts par périmètre via le SSO Keycloak : par exemple, le prestataire TCD ne voit que les logs de `fdr_tcd`, pas ceux de l'eau potable.

## Architecture

- **Alloy** lit en lecture seule les fichiers de logs Docker (`json-file`) et les envoie à Loki. Chaque ligne est rangée dans un **tenant Loki** égal au nom du projet Compose du conteneur (`fdr_tcd`, `fdr-eaupotable-v2`…), ou `sans-projet` à défaut.
- **Loki** stocke les logs, en mode multi-tenant (`auth_enabled: true`), uniquement sur le réseau interne.
- **Grafana** est la seule interface exposée au web. Chaque périmètre est une **organisation Grafana** dont la datasource Loki n'interroge que les tenants autorisés (en-tête `X-Scope-OrgID` fixé côté serveur, non modifiable par les utilisateurs).
- **Keycloak** authentifie en OIDC ; les groupes de l'utilisateur (claim `groups`) déterminent ses organisations Grafana et son rôle.

```text
conteneur fdr_tcd ──┐                       ┌─ tenant fdr_tcd ───────────── org « logs-tcd »        ◀─ groupe /logs-tcd
conteneur eau ──────┼─▶ Alloy ─▶ Loki ──────┼─ tenant fdr-eaupotable-v2 ─── org « logs-eaupotable » ◀─ groupe /logs-eaupotable
autres conteneurs ──┘                       └─ tenant sans-projet ┐
                                               tous les tenants ──┴──────── org 1 (Main Org.)       ◀─ groupe /grafana-admins
```

Aucun port n'est publié sur l'hôte et aucun socket Docker n'est monté.

| Fichier | Rôle |
| --- | --- |
| `docker-compose.yml` | Configuration de base : services, réseaux internes, SSO |
| `docker-compose.prod.yml` | Surcharge de production : `lb_web`, `VIRTUAL_HOST`, rotation des logs |
| `grafana/perimetres.conf` | Périmètres : organisation, groupes Keycloak, rôle, tenants Loki |
| `scripts/initialiser-grafana.sh` | Crée les organisations et leurs datasources (service `grafana-init`) |
| `alloy/config.alloy`, `loki/config.yaml` | Collecte et stockage multi-tenant |

## Déploiement : base + surcharge de production

Comme les autres projets FNCCR, la production combine deux fichiers :

```bash
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d
```

`docker-compose.prod.yml` ajoute au seul service exposé, Grafana :

- le réseau externe `lb_web` (déclaré `external: true`, il doit déjà exister) ;
- `VIRTUAL_HOST` (obligatoire : sans valeur, `docker compose` refuse de démarrer), `VIRTUAL_PORT=8000` (Grafana écoute sur 8000 via `GF_SERVER_HTTP_PORT`, comme les autres services derrière nginx-proxy) et `LETSENCRYPT_HOST` pour nginx-proxy ;
- l'URL publique `https://${VIRTUAL_HOST}/` et les cookies `Secure`.

Il fixe aussi la rotation des logs des conteneurs de la stack. Loki et Alloy ne rejoignent jamais `lb_web`.

Le `.env.example` définit `COMPOSE_FILE=docker-compose.yml:docker-compose.prod.yml` : toutes les commandes `docker compose` lancées dans ce dossier utilisent alors les deux fichiers. Les commandes de ce README supposent ce réglage. Le conserver sur le serveur : un `docker compose up` ou `run` sans la surcharge recréerait Grafana hors de `lb_web`.

## Prérequis

1. Le réseau `lb_web` existe : `docker network inspect lb_web`.
2. Docker utilise le driver `json-file` et le chemin standard `/var/lib/docker/containers` : `docker info --format '{{.LoggingDriver}}'` doit afficher `json-file`.
3. Les conteneurs à surveiller ajoutent leurs labels Compose aux logs (section suivante).
4. Le DNS de `VIRTUAL_HOST` pointe vers le reverse proxy.

## Collecte : rattacher chaque log à son projet

Les fichiers de logs Docker ne contiennent pas le nom du projet, sauf si l'option de log `labels` le demande. Docker ajoute alors à chaque ligne un champ `attrs` :

```json
{"log":"...","stream":"stdout","attrs":{"com.docker.compose.project":"fdr_tcd","com.docker.compose.service":"app"},"time":"..."}
```

Alloy en déduit le tenant (`fdr_tcd`) et les labels `compose_project` et `compose_service`. **Sans cette option, les logs vont dans le tenant `sans-projet`, visible des seuls administrateurs** : aucun log n'est exposé par erreur à un prestataire.

Deux façons d'activer l'option, au choix :

- **Pour tout le serveur (recommandé)**, dans `/etc/docker/daemon.json`, en concertation avec l'administrateur du serveur :

  ```json
  {
    "log-driver": "json-file",
    "log-opts": {
      "max-size": "10m",
      "max-file": "3",
      "labels": "com.docker.compose.project,com.docker.compose.service"
    }
  }
  ```

  Redémarrer le daemon Docker (`systemctl restart docker`, ce qui redémarre les conteneurs). Les options d'un service s'ajoutent à celles du daemon : un projet qui fixe déjà `max-size` dans son `logging` hérite quand même de `labels`.

- **Projet par projet**, dans son `docker-compose.prod.yml`, comme le fait cette stack :

  ```yaml
  logging:
    driver: json-file
    options:
      max-size: "10m"
      max-file: "3"
      labels: "com.docker.compose.project,com.docker.compose.service"
  ```

Dans les deux cas, l'option ne s'applique qu'aux **conteneurs recréés** (`docker compose up -d --force-recreate` dans le projet). Pour vérifier :

```bash
docker inspect --format '{{json .HostConfig.LogConfig}}' <conteneur>
sudo tail -n1 "$(docker inspect --format '{{.LogPath}}' <conteneur>)"   # doit contenir "attrs"
```

Le tenant est le **nom du projet Compose** : celui affiché par `docker compose ls` (par défaut le nom du dossier, par exemple `fdr_tcd` ou `fdr-eaupotable-v2`, sauf si le compose définit `name:`).

## Configuration Keycloak

Créer un client OIDC confidentiel `grafana` dans le realm :

- Client authentication : ON ; Standard flow : ON ; Direct access grants : OFF.
- Valid redirect URI : `https://<VIRTUAL_HOST>/login/generic_oauth`.
- Web origin : `https://<VIRTUAL_HOST>`.
- Copier le secret du client dans `KEYCLOAK_CLIENT_SECRET`.

Ajouter au client (onglet *Client scopes* > `grafana-dedicated` > *Add mapper* > *By configuration*) un mapper **Group Membership** :

| Champ | Valeur |
| --- | --- |
| Token Claim Name | `groups` |
| Full group path | ON (les groupes apparaissent sous la forme `/logs-tcd`) |
| Add to ID token | ON |
| Add to userinfo | ON |

Créer les groupes référencés dans `grafana/perimetres.conf` et y placer les utilisateurs : `/grafana-admins` (équipe FNCCR, accès à tout), `/logs-tcd` (prestataire TCD), `/logs-eaupotable`… Les noms de groupes ne doivent contenir ni espace ni `:`. Les sous-groupes s'écrivent avec leur chemin complet (`/prestataires/tcd`).

## Périmètres et droits

`grafana/perimetres.conf` décrit une organisation Grafana par ligne :

```text
# organisation  | groupes Keycloak  | rôle   | tenants Loki
1               | /grafana-admins   | Admin  | fdr_tcd,fdr-eaupotable-v2,monitoring,sans-projet
logs-tcd        | /logs-tcd         | Editor | fdr_tcd
logs-eaupotable | /logs-eaupotable  | Editor | fdr-eaupotable-v2
```

- L'organisation `1` (Main Org.) est réservée aux administrateurs ; lister **tous** les tenants à surveiller, y compris `sans-projet` et `monitoring` (cette stack).
- Une organisation peut regrouper plusieurs projets (`fdr-eaupotable,fdr-eaupotable-v2`) et plusieurs groupes Keycloak (`/logs-eau,/prestataire-eau`).
- **Rôle** : `Editor` est nécessaire pour utiliser *Explore* ; il permet aussi de créer des tableaux de bord dans l'organisation, mais ni de modifier la datasource ni d'en ajouter (réservé à `Admin`). `Viewer` ne donne accès qu'aux tableaux de bord existants.

Grafana affecte les organisations à chaque connexion (`org_mapping`), à partir du claim `groups` :

- un utilisateur dans plusieurs groupes rejoint plusieurs organisations et passe de l'une à l'autre par le sélecteur d'organisation ;
- un utilisateur sans groupe mappé est **refusé** (`role_attribute_strict`) ;
- retirer un utilisateur d'un groupe Keycloak lui retire l'organisation à sa **prochaine connexion**. Pour une révocation immédiate, fermer aussi ses sessions dans Keycloak et Grafana (*Administration > Users > Sessions*).

Le mapping groupes → organisations est passé à Grafana par `GRAFANA_ORG_MAPPING` dans le `.env`, et doit correspondre exactement à `perimetres.conf`. `grafana-init` vérifie cette cohérence et affiche la valeur attendue en cas d'écart. Si une organisation du mapping n'existe pas au démarrage de Grafana, celui-ci ignore **tout** le mapping : plus aucun utilisateur SSO ne peut se connecter (le compte administrateur local reste utilisable).

## Installation

```bash
cp .env.example .env
chmod 600 .env
# Éditer .env : VIRTUAL_HOST, secrets, URLs Keycloak, GRAFANA_ORG_MAPPING
# Éditer grafana/perimetres.conf
docker network inspect lb_web >/dev/null
docker compose config --quiet
docker compose pull
docker compose up -d
# Organisations et datasources (le service grafana-init ne démarre pas avec « up »)
docker compose run --rm grafana-init
# Grafana ne lit org_mapping qu'au démarrage
docker compose up -d --force-recreate grafana
docker compose ps
```

Grafana est alors accessible sur `https://${VIRTUAL_HOST}`. Avant l'étape `grafana-init`, seul le compte administrateur local peut se connecter.

## Ajouter un projet ou un périmètre

1. Activer l'option de log `labels` pour le projet et recréer ses conteneurs (voir « Collecte »).
2. Dans `grafana/perimetres.conf`, ajouter son tenant à l'organisation `1` et, si besoin, une ligne pour un nouveau périmètre.
3. Créer le groupe Keycloak correspondant et y placer les utilisateurs.
4. Mettre à jour `GRAFANA_ORG_MAPPING` dans le `.env` (`grafana-init` affiche la valeur attendue).
5. Appliquer :

   ```bash
   docker compose run --rm grafana-init
   docker compose up -d --force-recreate grafana
   ```

`grafana-init` est idempotent : il crée les organisations absentes et réécrit les datasources à chaque exécution. Il ne supprime ni organisation ni datasource retirée du fichier : le faire dans *Administration > Organizations*.

## Vérification de l'isolation

Avant d'ouvrir l'accès à un prestataire, se connecter avec un compte de test de son groupe et vérifier :

1. *Profil* : une seule organisation (`logs-tcd`), avec le bon rôle.
2. *Explore* > Loki > `{job="docker"}` : uniquement des lignes avec `compose_project="fdr_tcd"`.
3. Un compte sans groupe mappé est refusé à la connexion.

## Consultation des logs

Dans Grafana : *Explore* > datasource **Loki**.

```logql
{compose_project="fdr_tcd", compose_service="app"} |= "error"
```

Labels disponibles : `job`, `host`, `stream` (`stdout` / `stderr`), `filename`, `compose_project`, `compose_service`. Dans l'organisation des administrateurs, qui interroge plusieurs tenants, chaque ligne porte aussi `__tenant_id__`. Le suivi en direct (*Live*) ne fonctionne que sur une datasource à un seul tenant (limite de Loki).

## Sécurité / limites à connaître

- L'isolation repose sur les organisations Grafana et l'en-tête `X-Scope-OrgID` fixé dans chaque datasource. Loki n'est joignable que depuis le réseau interne de la stack : ne jamais le publier ni le relier à `lb_web`.
- Le tenant provient du label `com.docker.compose.project` du conteneur. Toute personne qui peut lancer des conteneurs sur le serveur peut donc écrire dans le tenant de son choix (mais pas en lire un autre) : ce droit est déjà équivalent à un accès administrateur.
- Le montage `/var/lib/docker/containers` est en lecture seule et ne donne pas accès à l'API Docker. En contrepartie, la collecte repose sur le driver `json-file` et son emplacement standard.
- Les logs peuvent contenir des secrets, tokens, données personnelles ou requêtes SQL. Éviter de les journaliser, filtrer si nécessaire et limiter les accès.
- Rétention Loki : 30 jours (`720h`), volume `loki_data`. Elle ne limite pas les fichiers JSON Docker du serveur : configurer leur rotation (`max-size`, `max-file`).
- Prévoir sauvegarde et surveillance de l'espace disque des volumes `loki_data` et `grafana_data`.
- Grafana conserve un compte administrateur local de secours (`GRAFANA_ADMIN_USER`). Mot de passe robuste, à ne pas communiquer aux prestataires.
- Les rôles viennent uniquement de `org_mapping` (pas de `role_attribute_path`). Grafana journalise donc à chaque connexion l'avertissement `role_attribute_path not set` : il est attendu.

## Mise à jour

Mettre à jour les versions d'images dans `.env` après lecture des notes de version, puis :

```bash
docker compose pull
docker compose up -d
```

Ne pas utiliser `docker compose down -v` : cela supprimerait les volumes persistants.

**Migration depuis la version mono-tenant** (`compose.yaml`, datasource `Loki` provisionnée) : supprimer l'ancien `compose.yaml` s'il subsiste (Compose le privilégierait). Repartir d'un volume Grafana vierge (`docker compose down && docker volume rm monitoring_grafana_data`) : l'ancienne datasource provisionnée, en lecture seule, empêcherait `grafana-init` de la remplacer. Les logs déjà stockés dans Loki sous l'ancien tenant unique (`fake`) ne sont plus consultables et disparaîtront avec la rétention.
