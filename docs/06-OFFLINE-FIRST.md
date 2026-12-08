# 06 — Architecture Offline-First

> **Statut** : implémenté. Ce document décrit le socle hors-ligne du DTNH
> Assistant Club : pourquoi il existe, comment il est construit, et ce qu'il
> garantit — en particulier la promesse centrale : **aucune saisie n'est
> jamais perdue**, même si le téléphone reste trois jours en zone blanche.

---

## 1. Le problème réel

Le club travaille sur un terrain, souvent avec un réseau qui va et vient. Les
cahiers des charges classiques (« appeler l'API, afficher le résultat »)
échouent dans exactement les moments qui comptent :

| Situation | Ce qui se passe sans socle hors-ligne |
|---|---|
| Pointage dans une salle sans réseau | l'écran tourne, puis « erreur réseau » : le coach ressaisit |
| Coupure pendant l'envoi | on ne sait pas si la donnée est arrivée — doublon ou perte |
| Deux coachs pointent la même séance | la dernière écriture écrase l'autre, silencieusement |
| Redémarrage du téléphone | l'utilisateur est déconnecté, tout est à refaire |
| Retour au réseau 2 h plus tard | rien ne part : il faut penser à appuyer sur un bouton |

Le socle décrit ici renverse la logique : **la base locale est la source de
vérité pour l'interface**, le serveur est une destination asynchrone. L'UI
ne parle jamais au réseau ; elle lit et écrit localement. Un moteur de
synchronisation fait converger local et serveur en tâche de fond.

---

## 2. Vocabulaire

| Terme | Sens dans ce projet |
|---|---|
| **Entité synchronisable** | joueur, présence, transaction — tout objet `SyncAware` |
| **Outbox** (`sync_queue`) | file locale des mutations non encore confirmées |
| **Push** | envoi de l'outbox vers le serveur |
| **Pull** | récupération du **delta** serveur → local |
| **Delta** | uniquement ce qui a changé depuis le dernier pull |
| **Tombstone** | ligne marquée `is_deleted`, conservée pour propager la suppression |
| **LWW** | *Last-Write-Wins* : la date la plus récente gagne |
| **Watermark** | borne temporelle du prochain delta = date la plus récente reçue |

---

## 3. Vue d'ensemble

```
┌─────────────────────────────────────────────────────────────────────┐
│  UI (écrans Riverpod)                                               │
│  attendance · finance · roster · history · sync · settings          │
│      │ lecture                    │ écriture                        │
│      ▼                            ▼                                 │
│  providers de lecture        repositories (use cases)               │
│  (streams Hive)              PlayerRepository.save() etc.           │
└──────┬─────────────────────────────────┬────────────────────────────┘
       │                                 │
       │                                 │ 1. écriture locale (atomique)
       │                                 │ 2. insertion dans l'outbox
       ▼                                 ▼
┌──────────────────────────┐   ┌──────────────────────────────────────┐
│  Hive (source de vérité  │   │  sync_queue_v1  (outbox)             │
│  pour l'UI)              │   │  entity_type · entity_id · operation │
│  players_v1              │◄──┤  payload    · seq        · attempts  │
│  attendance_entries_v1   │   │  next_attempt_at · idempotency_key   │
│  financial_transactions_v1│  └───────────────┬──────────────────────┘
│  settings_v1 (device,    │                   │
│   session)               │                   │ 3. consommation
│  sync_state_v1 (curseur) │                   ▼
└──────────────────────────┘   ┌──────────────────────────────────────┐
                               │  SyncEngine                         │
                               │   push  : lots FIFO, idempotence     │
                               │   pull  : delta, tombstones          │
                               └───────────────┬──────────────────────┘
                                               │ HTTPS
                                               ▼
                               ┌──────────────────────────────────────┐
                               │  Edge Function `dtnh-sync`           │
                               │   push → PostgreSQL (upsert par UUID)│
                               │   pull → RPC dtnh_pull (delta)       │
                               └───────────────┬──────────────────────┘
                                               │
                          ┌────────────────────┴───────────────────┐
                          ▼                                        ▼
                 PostgreSQL (Supabase)                  Apps Script → Sheets
                 (autorité, tombstones,                (cible historique,
                  RLS, service_role)                     push seul)
```

### Déclencheurs de synchronisation

| Déclencheur | Délai |
|---|---|
| Retour en ligne (offline → online) | debounce **2–3 s** |
| Écriture locale | debounce **2 s** |
| Reprise de l'application (`resumed`) | immédiat |
| Périodique en arrière-plan (WorkManager) | 15 min si file non vide |
| Périodique au premier plan | 5 min (push), 10 min (pull) |
| Bouton manuel | immédiat, **ignore le backoff** |

---

## 4. Schéma local

### 4.1 Métadonnées de synchronisation (`SyncMeta`)

Chaque entité synchronisable embarque cinq champs :

| Champ | Type | Rôle |
|---|---|---|
| `id` | UUID v4 (client) | clé primaire locale **et** clé d'idempotence serveur |
| `status` | `SyncStatus` | `localOnly · synced · pendingCreate · pendingUpdate · pendingDelete · conflict` |
| `localUpdatedAt` | ISO 8601 UTC | date de la dernière écriture locale (arbitre LWW) |
| `serverUpdatedAt` | ISO 8601 UTC \| null | date de la dernière confirmation serveur |
| `isDeleted` | bool | tombstone : la ligne n'est plus affichée, la trace reste |

Deux champs complémentaires, techniques : `revision` (compteur monotone
départageant deux dates égales) et `conflictFields` (champs où les deux côtés
ont divergé, affichés à l'utilisateur).

> **Pourquoi UTC partout ?** Antananarivo est à UTC+3. Un téléphone mal réglé
> ou dans un autre fuseau produirait des dates incomparables. Toutes les dates
> de synchronisation sont normalisées en UTC (`toUtc()`) avant comparaison ;
> seules les dates *métier* (date de séance, date d'opération) restent en heure
> locale.

### 4.2 Outbox (`sync_queue_v1`)

```dart
class SyncQueueItem {
  final String id;              // UUID de l'item de file
  final SyncEntityType entityType;  // player | attendance | transaction
  final String entityId;        // clé de coalescence
  final SyncOperation operation;    // create | update | delete | patch
  final Map<String, dynamic> payload;  // JSON nommé, prêt à envoyer
  final int seq;                // ordre FIFO strict (monotone)
  final SyncStatus syncStatus;  // pending_create | pending_update | ...
  final int attempts;           // nombre d'échecs consécutifs
  final DateTime? nextAttemptAt;// backoff exponentiel
  final String? idempotencyKey; // en-tête X-Idempotency-Key
  final DateTime createdAt;
  final DateTime updatedAt;
}
```

**Invariants**

1. **FIFO strict** : `seq` est un compteur monotone, pas un `DateTime.now()`
   (deux écritures peuvent partager la même milliseconde sur un téléphone
   rapide).
2. **Coalescence** :
   - `create` puis `update` → **un seul** envoi `create` avec la charge finale ;
   - `create` puis `delete` → **l'entrée disparaît** (le serveur n'a jamais vu
     l'objet : rien à propager) ;
   - `update` puis `delete` → **un seul** envoi `delete`.
3. **Aucune perte** : un item n'est retiré de la file **qu'après** confirmation
   serveur (`markSynced`). Une coupure pendant l'envoi laisse l'item en place.
4. **Backoff** : après `n` échecs, l'item est inéligible pendant
   `2 s × 2^(n-1)`, plafonné à **16 min**.

### 4.3 État du pull (`sync_state_v1`)

Une seule ligne, persistée **après** application des enregistrements :

```dart
class SyncStateEntity {
  final DateTime? lastPulledAt;   // watermark = date la plus récente REÇUE
  final String? cursor;           // curseur opaque (updated_at|id)
  final int lastPullCount;
  final String? lastError;
  final int consecutiveFailures;
}
```

> **Point critique : `lastPulledAt` n'est jamais l'« heure serveur ».**
> C'est la date la plus récente **effectivement reçue**. Si l'on persistait
> l'heure de traitement de la requête (postérieure aux lignes), une écriture
> faite pendant la pagination disparaîtrait du delta suivant — une perte
> silencieuse, exactement ce que ce socle doit exclure. Voir
> `_maxUpdatedAt` dans `pull_service.dart` et le test
> « une ligne écrite pendant la synchro n'est jamais sautée ».

### 4.4 Schéma serveur

Colonnes ajoutées à chaque table synchronisée
(`supabase/migrations/20261208000000_dtnh_delta_sync.sql`) :

| Colonne | Rôle |
|---|---|
| `revision` | compteur monotone (trigger) — départage les dates égales |
| `deleted_at` | tombstone serveur (NULL = active) |
| `origin_id` | appareil auteur (diagnostic, échos) |
| `updated_at` | **posé par un trigger** : l'horloge du serveur est l'arbitre LWW |

RPC `dtnh_pull(since, cursor, entities, limit)` : delta paginé par
`(updated_at, id)` — deux lignes peuvent partager le même `updated_at`
(lot dans une transaction), paginer sur le seul horodatage sauterait des
lignes. Réservée à `service_role`.

---

## 5. Le moteur de synchronisation

### 5.1 Push

```
pendingBatch(force: false)
  → items triés par seq, filtrés par nextAttemptAt <= now
  → lots de N (contrainte de l'endpoint)
  → POST { action: push, batchId, items[] }   ⚠ X-Idempotency-Key: batchId
  → results[] par item
      ok / duplicate → markSynced  (retiré de la file)
      error          → markError   (reste en file, backoff)
```

- **Idempotence à deux niveaux** : l'UUID client est la clé primaire serveur
  (un rejeu ne crée jamais de doublon), et `batchId` permet à l'Edge Function
  de répondre `duplicate` sans réécrire (réponse perdue puis nouvelle
  tentative).
- **Opérations indépendantes** : un item en erreur n'empêche pas les autres
  de partir. Aucun blocage en tête de file.
- **Non-blocage** : un échec réseau lève l'exception, le moteur la capture,
  marque les items et rend la main. L'UI n'est jamais bloquée.

### 5.2 Pull

```
watermark = sync_state.lastPulledAt
boucle (max 5 pages) :
  POST { action: pull, since: watermark, cursor, entities, limit }
  → { records: { player: [...], attendance: [...], transaction: [...] },
      hasMore, cursor, serverTime }
  pour chaque ligne :
    si écriture locale non poussée plus récente → skip (jamais écrasée)
    si is_deleted → tombstone local
    sinon → applyRemote (statut synced)
  watermark = max(received.updated_at)
persister sync_state (curseur + watermark)  ← APRÈS application
```

**Règle d'or** : *le pull n'efface jamais une saisie non envoyée*. Une entité
dont la mutation locale est encore en file est conservée si sa date locale est
plus récente que l'écho serveur (`ConflictPolicy.shouldApplyRemote`).

### 5.3 Résolution de conflits

Politique : **LWW horodaté UTC**, avec fusion au niveau des champs quand
c'est possible.

| Cas | Résolution |
|---|---|
| Aucune mutation locale en attente | le serveur fait foi |
| Le serveur n'a pas bougé depuis notre dernière synchro | delta local conservé |
| Date distante plus récente | version distante appliquée |
| Date locale plus récente | version locale conservée, repart au push |
| Dates égales → révision supérieure | la révision départage |
| Dates **et** révisions égales, champs modifiés **disjoints** | **fusion** (aucune perte) |
| Dates et révisions égales, même champ modifié | serveur appliqué, champ **signalé en conflit** |
| Suppression distante plus récente | on s'aligne (pas de résurrection) |
| Écriture locale plus récente qu'une suppression | la ligne « ressuscite », arbitrage **signalé** |

Un conflit n'est **jamais** résolu silencieusement quand une saisie est en jeu :
l'écran Synchro affiche l'entité, et l'utilisateur choisit :
- **« Version serveur »** → `discard(queue)` + `pull(full: true)` ;
- **« Ma version »** → `resetForRetry` + `syncNow`.

### 5.4 Authentification hors-ligne

- La session est persistée dans `settings_v1` (clé `auth_session`) : jeton,
  date d'expiration, rôles et permissions. Redémarrer l'application ne
  déconnecte pas.
- Avant un passage, si le JWT est proche de l'expiration
  (`AuthTokenSource.isNearExpiry`), le moteur tente un rafraîchissement.
  **Un échec de rafraîchissement n'est pas bloquant** : on synchronise avec le
  jeton encore valide si possible, sinon on retente plus tard.
- Un jeton expiré ne déconnecte pas l'utilisateur : les données restent
  lisibles et modifiables hors-ligne ; le prochain passage authentifié
  poussera le delta.
- Les rôles/permissions ne sont conservés que pour le **même** `userId` : un
  changement de compte repart d'une base de droits vide.

> Le jeton est stocké dans Hive (non chiffré). Le contrat `AuthSessionStore`
> est abstrait : passer à `flutter_secure_storage` (Keychain/Keystore) ne
> touche aucun autre fichier — c'est la prochaine étape de durcissement.

---

## 6. Interface utilisateur

### Badge d'état global

| État | Libellé | Couleur |
|---|---|---|
| À jour | `À jour` | vert |
| Hors-ligne, rien en attente | `Hors-ligne · sauvegardé` | ambre |
| Hors-ligne, N saisies | `Hors-ligne · N en attente` | ambre |
| Synchro en cours | `Synchronisation… (N)` | bleu |
| Conflits | `N conflit(s)` | rouge |
| Erreurs | `N erreur(s)` | rouge |
| En attente, en ligne | `N en attente` | orange |

Priorité : conflit > synchro > hors-ligne > erreur > en attente > à jour.
Un conflit demande une décision humaine : il n'est jamais masqué par une
animation de synchronisation.

### Indicateur par élément

Rien n'est affiché quand l'élément est synchronisé (l'absence d'icône est le
signal « tout va bien »). Sinon : `cloud_upload` (création), `cloud_sync`
(modification), `delete` (suppression en attente), `merge_type` (conflit).

### Bandeau de santé (coquille)

Un bandeau discret apparaît au-dessus du contenu uniquement quand quelque
chose mérite l'attention (hors-ligne, serveur injoignable, conflits). Il
disparaît entièrement en fonctionnement nominal.

---

## 7. Ce que le socle garantit (et comment c'est testé)

| Garantie | Test |
|---|---|
| Créer / modifier / supprimer hors-ligne | `test/sync/offline_first_scenarios_test.dart` |
| Aucune perte sur coupure pendant l'envoi | idem — « une coupure laisse la file intacte » |
| Rejeu idempotent (pas de doublon) | idem — rejeu du même `batchId` |
| Coalescence create+update / create+delete | idem |
| FIFO strict | idem |
| Backoff exponentiel plafonné | idem — « le backoff double à chaque échec » |
| Delta : second pull vide | idem |
| Tombstones propagés | idem |
| Le pull n'écrase pas une saisie locale | idem |
| Coupure de pull : curseur non avancé | idem |
| Aucune ligne sautée pendant la pagination | idem — « une ligne écrite pendant la synchro » |
| Politique de conflits LWW | `test/domain/conflict_policy_test.dart` |
| Session persistante hors-ligne | `test/data/auth_session_store_test.dart` |
| Libellés du badge | `test/core/sync_status_widgets_test.dart` |
| Déclencheurs (démarrage, retour en ligne, reprise) | `test/sync/sync_scheduler_test.dart` |
| Pull serveur (groupement, curseur, idempotence) | `supabase/functions/dtnh-sync/index_test.ts` |

Exécution :

```bash
cd app && flutter test              # socle Dart
deno test supabase/functions/dtnh-sync/   # Edge Function
node apps-script/test/webhook_test.mjs    # webhook Sheets
```

---

## 8. Limites assumées

1. **Médias** : le dépôt n'en contient aucun (aucun stockage de fichier, aucune
   pièce jointe). Si des photos de reçus apparaissent, il faudra une file
   d'upload locale distincte, avec cache sur disque et reprise par plage.
2. **Apps Script reste push-only** : la cible Google Sheets ne sert que
   d'archive. La synchronisation descendante exige l'Edge Function Supabase
   (`SyncTarget.supportsPull`).
3. **LWW au niveau de l'entité** pour les présences et transactions ; la fusion
   par champ (joueur) est activable par entité.
4. **Mémoire d'idempotence côté Edge** : par instance, pas distribuée.
   L'idempotence *forte* reste garantie par l'UUID en clé primaire.
5. **Jeton en clair** dans Hive (voir §5.4) — durcissement prévu via
   `flutter_secure_storage`.
6. **Fusion de fields** : `changedFields` est calculé côté client ; le serveur
   ne renvoie pas encore la liste des champs modifiés par écriture distante,
   ce qui limite la fusion aux cas où le client connaît ses propres champs
   sales.

---

## 9. Ajouter une entité synchronisable

1. La faire implémenter `SyncAware` (`meta`, `withMeta`).
2. Ajouter un adapter Hive + un `HiveTypeIds` **nouveau** (jamais réutilisé).
3. Dans son repository, hériter du mixin `OfflineRepository` : l'écriture
   locale + l'enqueue sont alors gérées ensemble.
4. Ajouter la sérialisation dans `SyncPayloads` (aller et retour).
5. Ajouter la colonne serveur (`revision`, `deleted_at`, `origin_id`) et sa
   branche dans `dtnh_sync_delta` + `dtnh_soft_delete`.
6. Ajouter le type à `SyncEntityType` (avec son `sheetName` si Sheets).
7. Écrire le scénario correspondant dans `offline_first_scenarios_test.dart`.
