# Gestion des erreurs n8n : notification Email et Teams

Importer [gestion-erreurs.json](./gestion-erreurs.json) dans l'interface n8n (**Import from File**). Ce workflow d'erreur est commun à tous les flows : quand l'un d'eux échoue lors d'une exécution automatique, il envoie une alerte par email et dans un canal Microsoft Teams.

Il utilise uniquement des nœuds natifs disponibles dans n8n Community : Error Trigger, Code, Send Email et HTTP Request. Aucune variable d'environnement n8n, aucun module externe ni nœud communautaire n'est nécessaire. Le workflow est livré sans credentials et avec des valeurs `A_RENSEIGNER`.

```text
Erreur d'un workflow ─▶ Configuration et message ─┬─▶ Envoyer l'email (SMTP)
                                                  └─▶ Publier dans Teams
```

## 1. Contenu de l'alerte

| Champ | Description |
| --- | --- |
| Workflow | Nom et identifiant du workflow en échec |
| Type | **Échec d'exécution** (erreur dans un nœud) ou **Erreur au déclenchement** (le déclencheur n'a pas pu démarrer, par exemple une planification invalide ou une connexion refusée) |
| Nœud en erreur | Dernier nœud exécuté, ou nœud déclencheur en cause |
| Message | Message d'erreur renvoyé par n8n |
| Mode | Mode d'exécution (`trigger`, `webhook`, `retry`…) |
| Relance | Indique si l'exécution est une relance d'une exécution précédente |
| Date | Date et heure de l'erreur, fuseau Europe/Paris |
| Lien | Lien vers l'exécution dans n8n, absent pour une erreur au déclenchement |

L'email contient en plus le début de la pile d'appels (3 000 caractères au maximum), dans une section repliable. Les valeurs sont échappées en HTML. Dans Teams, l'alerte s'affiche sous forme de carte adaptative avec un bouton **Ouvrir l'exécution**.

Le lien vers l'exécution utilise l'URL publique de n8n. Si le lien pointe vers `localhost`, définir la variable d'environnement `WEBHOOK_URL` (ou `N8N_EDITOR_BASE_URL`) de l'instance n8n.

## 2. Configuration

### Nœud « Configuration et message »

Renseigner l'objet `config` au début du code :

| Paramètre | Valeur |
| --- | --- |
| `destinatairesEmail` | Adresses des destinataires, séparées par des virgules |
| `expediteurEmail` | Adresse d'expédition, autorisée par le serveur SMTP |
| `teamsWebhookUrl` | URL du webhook Teams (voir ci-dessous) |
| `prefixeObjet` | Préfixe de l'objet de l'email et du titre de la carte Teams (`[n8n]` par défaut) |

### Credential SMTP

Dans le nœud **Envoyer l'email**, créer ou sélectionner un credential **SMTP** (hôte, port, utilisateur, mot de passe, SSL/TLS). Ne pas mettre le mot de passe dans le code du workflow.

### Webhook Teams

1. Dans le canal Teams cible, ouvrir **⋯ → Workflows**.
2. Choisir le modèle **« Publier dans un canal lorsqu'une requête webhook est reçue »** (*Post to a channel when a webhook request is received*).
3. Sélectionner l'équipe et le canal, puis copier l'URL générée dans `teamsWebhookUrl`.

Utiliser ce modèle plutôt que les anciens connecteurs Office 365 « Incoming Webhook », que Microsoft est en train de retirer. Le workflow envoie une charge utile `message` contenant une carte adaptative 1.4, le format attendu par ce modèle.

**Sécurité.** L'URL du webhook Teams permet à quiconque la possède de publier dans le canal. Une fois renseignée, ne pas versionner le JSON exporté depuis n8n et ne pas partager l'URL. En cas de fuite, supprimer le workflow Teams et en recréer un nouveau.

## 3. Rattacher les flows à surveiller

1. Publier ou activer le workflow **Gestion des erreurs - notification Email et Teams**.
2. Dans **chaque** workflow à surveiller, ouvrir **⋯ → Settings**.
3. Dans **Error workflow**, sélectionner **Gestion des erreurs - notification Email et Teams**.
4. Enregistrer.

Ce rattachement se fait workflow par workflow : penser à le configurer pour chaque nouveau flow.

## 4. Comportement en cas d'échec de l'alerte

- Chaque envoi (email et Teams) est retenté **3 fois**, à 5 secondes d'intervalle.
- Les deux nœuds d'envoi sont configurés en **On Error → Continue** : si l'email échoue, la publication dans Teams a quand même lieu, et inversement.
- Si une valeur `A_RENSEIGNER` n'a pas été remplacée, l'envoi correspondant échoue. L'autre canal est quand même tenté.
- Les exécutions de ce workflow sont conservées (succès et erreurs) : en cas d'alerte non reçue, consulter ses exécutions dans n8n pour voir l'erreur d'envoi.

## 5. Limites

- **Les lancements manuels ne déclenchent pas d'alerte.** Avec **Execute workflow** dans l'éditeur, l'Error Trigger ne s'exécute pas : seules les exécutions automatiques (planification, webhook, déclencheur d'application) sont surveillées.
- **Les erreurs gérées dans un flow ne sont pas signalées.** Un nœud configuré en **On Error → Continue** ou **Continue (using error output)** ne fait pas échouer l'exécution. Pour forcer une alerte dans ce cas, ajouter un nœud **Stop And Error** sur la branche d'erreur, si l'erreur ne doit pas rester silencieuse.
- **Une panne de n8n n'est pas détectée.** Si n8n, sa base de données ou le serveur sont arrêtés, aucune alerte ne part. Prévoir une supervision externe (par exemple une sonde HTTP sur `/healthz`).
- **Données sensibles.** Le message d'erreur et la pile d'appels peuvent contenir des données traitées par le flow en échec (emails, identifiants, extraits de réponses d'API). Limiter les destinataires et le canal Teams aux personnes autorisées.

## 6. Vérification après import

1. Configurer `config` et le credential SMTP, puis publier ou activer le workflow d'erreur.
2. Créer un workflow de test : **Schedule Trigger** (toutes les minutes) → **Stop And Error** avec le message `Test d'alerte n8n`.
3. Dans ses paramètres, sélectionner le workflow d'erreur dans **Error workflow**, puis le publier ou l'activer.
4. Attendre l'exécution planifiée : vérifier la réception de l'email et de la carte Teams, et que le lien **Ouvrir l'exécution** ouvre bien l'exécution en échec.
5. Désactiver puis supprimer le workflow de test.

Références : [workflows d'erreur n8n](https://docs.n8n.io/flow-logic/error-handling/), [nœud Error Trigger](https://docs.n8n.io/integrations/builtin/core-nodes/n8n-nodes-base.errortrigger/), [nœud Send Email](https://docs.n8n.io/integrations/builtin/core-nodes/n8n-nodes-base.sendemail/), [webhooks Teams via Workflows](https://support.microsoft.com/fr-fr/office/cr%C3%A9er-des-flux-de-travail-%C3%A0-partir-de-mod%C3%A8les-de-webhook-entrants-dans-microsoft-teams-8ae491c7-0394-4861-ba59-055e33f75498).
