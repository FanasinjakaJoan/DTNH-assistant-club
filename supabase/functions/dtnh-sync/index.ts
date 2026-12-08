// DTNH Assistant Club — Edge Function de synchronisation (v4).
//
// Reçoit le même contrat que le webhook Google Apps Script (action + secret +
// items nommés) mais écrit dans PostgreSQL (Supabase).
//
// Actions :
//   - `ping`   : test de vie + identité reconnue (et heure serveur, pour la
//                détection de dérive d'horloge côté appareil) ;
//   - `config` : renvoie la configuration du club (URL `/exec` et secret du
//                webhook Google Sheets, ID de la feuille) au membre authentifié.
//                C'est ce qui permet à l'utilisateur de **simplement se
//                connecter avec Google** : plus aucune saisie dans l'app, et
//                plus aucun secret Sheets dans le bundle public ;
//   - `push`   : upsert idempotent du lot dans PostgreSQL (idempotence par UUID
//                client, suppressions logiques par tombstone) ;
//   - `pull`   : **delta descendant** depuis `since` / `cursor`, pagination
//                stable `(updated_at, id)`, tombstones inclus. C'est ce qui
//                rend l'application réellement bidirectionnelle : un pointage
//                saisi sur un téléphone arrive sur les autres appareils du
//                staff sans qu'ils aient à rouvrir l'application.
//
// Deux modes d'authentification, cumulables :
//   1. **Session Google** (`Authorization: Bearer <jwt>`, standard, et/ou
//      `X-DTNH-Auth: Bearer <jwt>`, historique) : identité vérifiée,
//      l'`author_id` de chaque ligne est rattaché à `auth.uid()`. C'est le mode
//      privilégié : une session suffit, aucun secret n'est requis.
//   2. **Secret partagé** (`DTNH_SHARED_SECRET`) : mode hors-ligne historique,
//      conservé pour que l'application reste utilisable sans compte.
//
// Une requête est acceptée si l'un des deux est valide. `verify_jwt` reste
// désactivé : les navigateurs envoient le jeton dans un en-tête personnalisé
// (pas via `Authorization`, réservé au préflight `apikey`) et l'appareil non
// connecté n'a pas de JWT du tout.
//
// Déploiement : fonctions Supabase, slug `dtnh-sync`. Secrets attendus :
//   DTNH_SHARED_SECRET        (repli appareil non connecté)
//   DTNH_SHEETS_WEBHOOK_URL   (publiée par Apps Script > setup())
//   DTNH_SHEETS_WEBHOOK_SECRET
//   DTNH_SHEET_ID             (facultatif, informatif)
//   DTNH_ALLOWED_ORIGINS      (facultatif, liste CORS ; défaut : *)

const SHARED_SECRET = Deno.env.get("DTNH_SHARED_SECRET") ?? "";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICE_KEY =
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ??
  Deno.env.get("SUPABASE_SECRET_KEY") ??
  "";
const SHEETS_WEBHOOK_URL = Deno.env.get("DTNH_SHEETS_WEBHOOK_URL") ?? "";
const SHEETS_WEBHOOK_SECRET = Deno.env.get("DTNH_SHEETS_WEBHOOK_SECRET") ?? "";
const SHEET_ID = Deno.env.get("DTNH_SHEET_ID") ?? "";
const ALLOWED_ORIGINS = (Deno.env.get("DTNH_ALLOWED_ORIGINS") ?? "*")
  .split(",")
  .map((value) => value.trim())
  .filter((value) => value !== "");

function corsHeaders(origin: string | null): Record<string, string> {
  const allowAll = ALLOWED_ORIGINS.includes("*") || ALLOWED_ORIGINS.length === 0;
  const allowed = allowAll || (origin !== null && ALLOWED_ORIGINS.includes(origin));
  return {
    "Access-Control-Allow-Origin": allowed ? (allowAll ? "*" : origin ?? "*") : "null",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers":
      "authorization, x-client-info, apikey, content-type, x-dtnh-auth",
    "Access-Control-Max-Age": "86400",
    Vary: "Origin",
  };
}

const CORS_HEADERS: Record<string, string> = corsHeaders(null);

interface SyncItem {
  id?: string;
  entity?: string;
  sheet?: string;
  operation?: string;
  data?: Record<string, unknown>;
}

interface SyncPayload {
  action?: string;
  secret?: string;
  deviceId?: string;
  batchId?: string;
  sentAt?: string;
  items?: SyncItem[];
  /** Borne basse du delta (ISO 8601 UTC). Absente = depuis l'origine. */
  since?: string;
  /** Curseur opaque renvoyé par la page précédente. */
  cursor?: string;
  /** Types demandés : `player`, `attendance`, `transaction`. */
  entities?: string[];
  /** Taille de page demandée (plafonnée à 1000). */
  limit?: number;
}

function json(
  body: unknown,
  status = 200,
  origin: string | null = null,
): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...(origin === null ? CORS_HEADERS : corsHeaders(origin)),
      "Content-Type": "application/json; charset=utf-8",
    },
  });
}

function str(value: unknown): string | null {
  if (value === null || value === undefined) return null;
  const text = String(value).trim();
  return text === "" ? null : text;
}

function num(value: unknown): number | null {
  const parsed = Number(value);
  return Number.isFinite(parsed) ? parsed : null;
}

function bool(value: unknown, fallback: boolean): boolean {
  if (typeof value === "boolean") return value;
  if (value === "true" || value === "1" || value === 1) return true;
  if (value === "false" || value === "0" || value === 0) return false;
  return fallback;
}

function dateOnly(value: unknown): string | null {
  const text = str(value);
  if (!text) return null;
  const iso = text.match(/^(\d{4}-\d{2}-\d{2})/);
  return iso ? iso[1] : null;
}

function isoDate(value: unknown): string | null {
  const text = str(value);
  if (!text) return null;
  const parsed = new Date(text);
  return Number.isNaN(parsed.getTime()) ? null : parsed.toISOString();
}

function dbHeaders(extra: Record<string, string> = {}): Record<string, string> {
  return {
    apikey: SERVICE_KEY,
    Authorization: `Bearer ${SERVICE_KEY}`,
    "Content-Type": "application/json",
    ...extra,
  };
}

/**
 * Extrait le JWT d'un en-tête `Bearer <jwt>` (insensible à la casse).
 *
 * Renvoie une chaîne vide si l'en-tête est absent ou mal formé : l'appelant
 * retombe alors sur le secret partagé.
 */
function bearerToken(header: string | null): string {
  if (!header) return "";
  const text = header.trim();
  if (!text.toLowerCase().startsWith("bearer ")) return "";
  return text.slice(7).trim();
}

/**
 * Vérifie le JWT présenté et renvoie l'identifiant Supabase (`sub`), ou `null`.
 * On interroge `/auth/v1/user` : la vérification de signature et d'expiration
 * reste faite par Supabase, jamais par ce code.
 */
async function resolveUser(token: string): Promise<{ id: string; email: string | null } | null> {
  try {
    const response = await fetch(`${SUPABASE_URL}/auth/v1/user`, {
      headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${token}` },
    });
    if (!response.ok) return null;
    const user = await response.json();
    const id = str(user?.id);
    if (!id) return null;
    return { id, email: str(user?.email) };
  } catch {
    return null;
  }
}

/**
 * Configuration du club telle que la voient les clients.
 *
 * Ordre de priorité : ligne `dtnh_club_config` (modifiable en SQL, sans
 * redéploiement) puis variables d'environnement (compatibilité avec les
 * déploiements existants). Une table absente n'est pas une erreur : on retombe
 * silencieusement sur l'environnement.
 */
interface ClubConfigSource {
  webhookUrl: string;
  webhookSecret: string;
  sheetId: string;
}

async function readClubConfigFromDb(): Promise<ClubConfigSource | null> {
  if (!SUPABASE_URL || !SERVICE_KEY) return null;
  try {
    const response = await fetch(
      `${SUPABASE_URL}/rest/v1/dtnh_club_config?id=eq.1&select=sheets_webhook_url,sheets_webhook_secret,sheet_id`,
      { headers: dbHeaders() },
    );
    if (!response.ok) return null;
    const rows = await response.json();
    if (!Array.isArray(rows) || rows.length === 0) return null;
    const row = rows[0] as Record<string, unknown>;
    return {
      webhookUrl: str(row.sheets_webhook_url) ?? "",
      webhookSecret: str(row.sheets_webhook_secret) ?? "",
      sheetId: str(row.sheet_id) ?? "",
    };
  } catch {
    return null;
  }
}

/** UPSERT idempotent : les ids sont des UUID générés par l'application. */
async function upsert(
  table: string,
  rows: Record<string, unknown>[],
  conflictColumn: string,
): Promise<number> {
  if (rows.length === 0) return 0;
  const response = await fetch(
    `${SUPABASE_URL}/rest/v1/${table}?on_conflict=${conflictColumn}`,
    {
      method: "POST",
      headers: dbHeaders({ Prefer: "resolution=merge-duplicates,return=minimal" }),
      body: JSON.stringify(rows),
    },
  );
  if (!response.ok) {
    const detail = await response.text();
    throw new Error(`${table}: HTTP ${response.status} ${detail.slice(0, 300)}`);
  }
  return rows.length;
}

export function mapAttendance(
  data: Record<string, unknown>,
  userId: string | null,
): Record<string, unknown> | null {
  const id = str(data.id);
  const sessionDate = dateOnly(data.date);
  if (!id || !sessionDate) return null;
  return {
    id,
    session_id: str(data.sessionId) ?? `${sessionDate}#${str(data.categorie) ?? "NA"}`,
    session_date: sessionDate,
    recorded_at: isoDate(data.updatedAt) ?? `${sessionDate}T${str(data.heure) ?? "00:00"}:00Z`,
    category: str(data.categorie) ?? "NA",
    player_id: str(data.joueurId) ?? "unknown",
    player_name: str(data.joueur) ?? "Inconnu",
    jersey_number: num(data.numero),
    status: str(data.statut) ?? "ABSENT",
    // Identité : compte Google vérifié > identifiant local envoyé par l'app.
    author_id: userId ?? str(data.auteurId) ?? "unknown",
    author_name: str(data.auteur) ?? "Inconnu",
    note: str(data.note),
    updated_at: isoDate(data.updatedAt) ?? new Date().toISOString(),
    synced_at: new Date().toISOString(),
  };
}

export function mapTransaction(
  data: Record<string, unknown>,
  userId: string | null,
): Record<string, unknown> | null {
  const id = str(data.id);
  const date = dateOnly(data.date);
  if (!id || !date) return null;
  return {
    id,
    date,
    flow: str(data.flux) ?? "OUT",
    category: str(data.categorie) ?? "AUTRE_SORTIE",
    amount: num(data.montant) ?? 0,
    payment_method: str(data.modePaiement) ?? "ESPECES",
    details: str(data.details),
    player_name: str(data.joueur),
    staff_name: str(data.staff),
    event_name: str(data.evenement),
    period_month: str(data.mois),
    author_id: userId ?? str(data.auteurId) ?? "unknown",
    author_name: str(data.auteur) ?? "Inconnu",
    created_at: isoDate(data.createdAt) ?? new Date().toISOString(),
    updated_at: isoDate(data.updatedAt) ?? new Date().toISOString(),
    synced_at: new Date().toISOString(),
  };
}

export function mapPlayer(
  data: Record<string, unknown>,
  userId: string | null,
): Record<string, unknown> | null {
  const id = str(data.id);
  const name = str(data.nom);
  if (!id || !name) return null;
  return {
    id,
    full_name: name,
    category: str(data.categorie) ?? "NA",
    birth_date: dateOnly(data.dateNaissance),
    jersey_number: num(data.numero),
    phone: str(data.telephone),
    is_active: bool(data.actif, true),
    created_at: isoDate(data.createdAt) ?? new Date().toISOString(),
    updated_at: isoDate(data.updatedAt) ?? new Date().toISOString(),
    // Renseigné quand le joueur est créé par un membre connecté : sert de base
    // aux politiques RLS par propriétaire.
    owner_id: userId,
  };
}

export interface ClubConfigInput {
  sheetsWebhookUrl: string;
  sheetsWebhookSecret: string;
  sheetId: string;
  supabaseUrl: string;
  serverTime: string;
  identity: string;
  userId: string | null;
}

/**
 * Construit la réponse `action: "config"`.
 *
 * Fonction **pure** (aucun accès réseau) : elle ne renvoie un secret de webhook
 * que si le serveur en possède un. Quand `DTNH_SHEETS_WEBHOOK_URL` est vide, la
 * réponse est valide et indique simplement que le club synchronise tout vers
 * PostgreSQL — l'application ne doit pas traiter ce cas comme une erreur.
 */
export function buildClubConfig(input: ClubConfigInput): Record<string, unknown> {
  const sheetsConfigured = str(input.sheetsWebhookUrl) !== null;
  return {
    ok: true,
    message: sheetsConfigured
      ? "Configuration du club disponible."
      : "Configuration du club : cible Supabase uniquement.",
    serverTime: input.serverTime,
    target: "supabase",
    identity: input.identity,
    userId: input.userId,
    supabaseUrl: input.supabaseUrl
      ? `${input.supabaseUrl}/functions/v1/dtnh-sync`
      : null,
    sheets: {
      webhookUrl: sheetsConfigured ? str(input.sheetsWebhookUrl) : null,
      webhookSecret: sheetsConfigured ? str(input.sheetsWebhookSecret) : null,
      sheetId: str(input.sheetId),
    },
  };
}

/** Entités synchronisables exposées par le pull. */
const PULL_ENTITIES = ["player", "attendance", "transaction"] as const;

/** Identifiants de lots déjà traités, conservés en mémoire de l'instance. */
const processedBatches = new Set<string>();
const PROCESSED_BATCH_LIMIT = 500;

/**
 * Réponse idempotente pour un lot déjà traité.
 *
 * Scénario réel : le téléphone envoie un lot, le serveur l'écrit, la réponse se
 * perd (tunnel, micro-coupure). Le client rejoue **le même** `batchId` ; sans
 * cette mémoire, la requête serait retraitée (coût inutile, doublons de
 * journal). Avec elle, le serveur répond immédiatement `ok` pour chaque item.
 *
 * ⚠️ Limite assumée : la mémoire est propre à l'instance Edge (elle survit à
 * plusieurs requêtes, pas à un redéploiement). L'idempotence *forte* reste
 * garantie par l'UUID client en clé primaire : rejouer un lot ne duplique
 * jamais une ligne, même si ce cache est vide.
 */
export function idempotentReplay(
  batchId: string | null,
  items: SyncItem[],
  serverTime: string,
): Record<string, unknown> | null {
  if (!batchId || !processedBatches.has(batchId)) return null;
  return {
    ok: true,
    message: "Lot déjà traité (rejeu idempotent).",
    serverTime,
    replayed: true,
    results: items.map((item) => ({
      id: str(item.id) ?? "",
      status: "duplicate",
    })),
  };
}

/** Mémorise un lot traité (borne la mémoire de l'instance). */
export function rememberBatch(batchId: string | null): void {
  if (!batchId) return;
  processedBatches.add(batchId);
  if (processedBatches.size > PROCESSED_BATCH_LIMIT) {
    const oldest = processedBatches.values().next().value;
    if (oldest !== undefined) processedBatches.delete(oldest);
  }
}

/** `true` si le corps demande une suppression logique. */
export function isDeleteItem(item: SyncItem): boolean {
  return (item.operation ?? "upsert").toLowerCase() === "delete";
}

/**
 * Colonnes envoyées pour une **suppression logique**.
 *
 * On ne supprime jamais physiquement une ligne côté serveur : l'historique du
 * club (présences, finances) doit rester auditable, et un autre appareil doit
 * pouvoir recevoir la suppression via le pull. Le `deleted_at` est le tombstone.
 */
export function softDeleteRow(entity: string): Record<string, unknown> | null {
  const now = new Date().toISOString();
  if (entity === "player") {
    return { is_active: false, deleted_at: now };
  }
  if (entity === "attendance" || entity === "transaction") {
    return { deleted_at: now };
  }
  return null;
}

/** Normalise les entités demandées par un client (liste blanche). */
export function normalizePullEntities(entities: unknown): string[] {
  const requested = Array.isArray(entities)
    ? entities.map((value) => String(value ?? "").trim().toLowerCase())
    : [];
  const valid = PULL_ENTITIES.filter((entity) => requested.includes(entity));
  return valid.length > 0 ? valid : [...PULL_ENTITIES];
}

/** Borne la taille de page demandée (1 … 1000). */
export function clampPullLimit(limit: unknown): number {
  const parsed = num(limit);
  if (parsed === null) return 500;
  return Math.max(1, Math.min(Math.trunc(parsed), 1000));
}

/** Construit le curseur opaque `updated_at|id` de la dernière ligne reçue. */
export function buildCursor(
  row: Record<string, unknown> | undefined,
): string | null {
  if (!row) return null;
  const updatedAt = isoDate(row.out_updated_at);
  const id = str(row.out_id);
  if (!updatedAt || !id) return null;
  return `${updatedAt}|${id}`;
}

/**
 * Transforme les lignes de la RPC `dtnh_pull` en corps de réponse publique.
 *
 * Fonction **pure** : testable sans Supabase (voir `index_test.ts`).
 */
export function buildPullResponse(
  rows: Record<string, unknown>[],
  options: { limit: number; since: string; serverTime: string },
): Record<string, unknown> {
  const records: Record<string, Record<string, unknown>[]> = {};
  for (const entity of PULL_ENTITIES) {
    records[entity] = [];
  }
  for (const row of rows) {
    const entity = str(row.out_entity);
    if (!entity || !(entity in records)) continue;
    const payload = row.out_payload;
    if (payload === null || typeof payload !== "object") continue;
    records[entity].push({
      ...(payload as Record<string, unknown>),
      // Métadonnées d'autorité : elles viennent du serveur, jamais du client.
      updated_at: isoDate(row.out_updated_at),
      revision: num(row.out_revision) ?? 0,
      is_deleted: row.out_is_deleted === true,
    });
  }
  const hasMore = rows.length >= options.limit;
  return {
    ok: true,
    message: hasMore ? "Page suivante disponible." : "Delta appliqué.",
    serverTime: options.serverTime,
    since: options.since,
    hasMore,
    cursor: hasMore ? buildCursor(rows[rows.length - 1]) : null,
    count: rows.length,
    records,
  };
}

/** Lit un delta via la RPC `dtnh_pull` (service_role uniquement). */
async function readDelta(
  payload: SyncPayload,
): Promise<Record<string, unknown>[]> {
  const limit = clampPullLimit(payload.limit);
  const response = await fetch(`${SUPABASE_URL}/rest/v1/rpc/dtnh_pull`, {
    method: "POST",
    headers: dbHeaders(),
    body: JSON.stringify({
      p_since: isoDate(payload.since),
      p_cursor: str(payload.cursor),
      p_entities: normalizePullEntities(payload.entities),
      p_limit: limit,
    }),
  });
  if (!response.ok) {
    const detail = await response.text();
    throw new Error(`pull: HTTP ${response.status} ${detail.slice(0, 300)}`);
  }
  const rows = await response.json();
  return Array.isArray(rows) ? rows : [];
}

const handleRequest = async (request: Request): Promise<Response> => {
  if (request.method === "OPTIONS") {
    return new Response("ok", { headers: CORS_HEADERS });
  }
  if (request.method !== "POST") {
    return json({ ok: false, message: "Utilisez une requête POST." }, 405);
  }
  if (!SUPABASE_URL || !SERVICE_KEY) {
    return json({ ok: false, message: "Configuration Supabase incomplète." }, 500);
  }

  let payload: SyncPayload;
  try {
    payload = await request.json();
  } catch {
    return json({ ok: false, message: "Corps JSON invalide." }, 400);
  }

  // --- Authentification : session Google d'abord, secret partagé ensuite ----
  // Deux en-têtes sont acceptés pour le JWT : `Authorization` (standard, utilisé
  // par le web) et `X-DTNH-Auth` (historique, natif). C'est ce qui rend la
  // connexion Google suffisante : aucun secret n'est nécessaire.
  const bearer = bearerToken(
    request.headers.get("authorization") ?? request.headers.get("x-dtnh-auth"),
  );
  const user = bearer ? await resolveUser(bearer) : null;

  const secretOk =
    SHARED_SECRET !== "" && (payload.secret ?? "") === SHARED_SECRET;

  if (!user && !secretOk) {
    if (!SHARED_SECRET) {
      return json(
        {
          ok: false,
          message:
            "Session Google absente ou expirée, et DTNH_SHARED_SECRET n'est pas " +
            "configuré. Connectez-vous avec Google pour synchroniser.",
        },
        401,
      );
    }
    return json(
      {
        ok: false,
        message: bearer
          ? "Session Google invalide ou expirée, et secret partagé incorrect."
          : "Secret invalide.",
      },
      401,
    );
  }

  const origin = request.headers.get("origin");

  const userId = user?.id ?? null;
  const identity = user ? "google" : "secret";
  const action = (payload.action ?? "push").toLowerCase();
  const serverTime = new Date().toISOString();

  if (action === "ping") {
    return json({
      ok: true,
      message: user
        ? `Supabase connecté (DTNH) — compte ${user.email ?? user.id}.`
        : "Supabase connecté (DTNH).",
      serverTime,
      target: "supabase",
      identity,
      userId,
      tables: ["dtnh_players", "dtnh_attendance", "dtnh_transactions"],
    });
  }

  // --- Configuration du club -------------------------------------------------
  // Distribuée uniquement à une requête authentifiée (session Google ou secret).
  // C'est ce qui permet à l'utilisateur de simplement se connecter : l'app
  // reçoit l'URL et le secret du webhook Sheets sans aucune saisie, et ces
  // valeurs ne sont jamais présentes dans un bundle public.
  if (action === "config") {
    const stored = await readClubConfigFromDb();
    return json(
      buildClubConfig({
        sheetsWebhookUrl: stored?.webhookUrl || SHEETS_WEBHOOK_URL,
        sheetsWebhookSecret: stored?.webhookSecret || SHEETS_WEBHOOK_SECRET,
        sheetId: stored?.sheetId || SHEET_ID,
        supabaseUrl: SUPABASE_URL,
        serverTime,
        identity,
        userId,
      }),
      200,
      origin,
    );
  }

  // --- Synchronisation descendante (delta) ---------------------------------
  // Le client ne reçoit que ce qui a changé depuis son dernier pull. Les
  // tombstones (`is_deleted: true`) sont inclus : une suppression doit se
  // propager, sinon un appareil ferait « réapparaître » une ligne supprimée.
  if (action === "pull") {
    try {
      const rows = await readDelta(payload);
      return json(
        buildPullResponse(rows, {
          limit: clampPullLimit(payload.limit),
          since: isoDate(payload.since) ?? "",
          serverTime,
        }),
        200,
        origin,
      );
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      return json(
        {
          ok: false,
          message: `Lecture du delta impossible : ${message}`,
          retryable: true,
          serverTime,
        },
        502,
        origin,
      );
    }
  }

  if (action !== "push") {
    return json({ ok: false, message: `Action inconnue : ${action}` }, 400);
  }

  const items = Array.isArray(payload.items) ? payload.items : [];

  // Rejeu d'un lot déjà traité (réponse perdue puis nouvelle tentative) :
  // on répond sans réécrire, avec le détail par item.
  const replay = idempotentReplay(str(payload.batchId), items, serverTime);
  if (replay) {
    return json(replay, 200, origin);
  }
  if (items.length === 0) {
    return json({ ok: false, message: "Aucun élément à synchroniser." }, 400);
  }

  const results: Array<Record<string, unknown>> = [];
  const buckets: Record<string, Record<string, unknown>[]> = {
    players: [],
    attendance: [],
    transactions: [],
  };

  for (const item of items) {
    const id = str(item.id);
    const entity = str(item.entity) ?? "";
    const data = (item.data ?? {}) as Record<string, unknown>;

    if (!id) {
      results.push({ id, status: "error", error: "Identifiant manquant" });
      continue;
    }

    // Suppression logique : tombstone (`deleted_at`) sur la ligne existante,
    // propagé aux autres appareils par le pull suivant. Les lignes ne sont
    // jamais supprimées physiquement : l'historique du club reste auditable.
    if (isDeleteItem(item)) {
      const tombstone = softDeleteRow(entity);
      if (!tombstone) {
        results.push({ id, status: "error", error: `Entité inconnue : ${entity}` });
        continue;
      }
      if (entity === "player") {
        buckets.players.push({
          id,
          full_name: str(data.nom) ?? "Joueur archivé",
          category: str(data.categorie) ?? "NA",
          is_active: false,
          deleted_at: tombstone.deleted_at,
          updated_at: new Date().toISOString(),
        });
      } else if (entity === "attendance") {
        buckets.attendance.push({
          id,
          session_id: str(data.sessionId) ?? "archived",
          session_date: dateOnly(data.date) ?? "1970-01-01",
          recorded_at: new Date().toISOString(),
          category: str(data.categorie) ?? "NA",
          player_id: str(data.joueurId) ?? "unknown",
          player_name: str(data.joueur) ?? "Inconnu",
          status: str(data.statut) ?? "ABSENT",
          author_id: userId ?? str(data.auteurId) ?? "unknown",
          author_name: str(data.auteur) ?? "Inconnu",
          updated_at: new Date().toISOString(),
          deleted_at: tombstone.deleted_at,
        });
      } else {
        buckets.transactions.push({
          id,
          date: dateOnly(data.date) ?? "1970-01-01",
          flow: str(data.flux) ?? "OUT",
          category: str(data.categorie) ?? "AUTRE_SORTIE",
          amount: num(data.montant) ?? 0,
          payment_method: str(data.modePaiement) ?? "ESPECES",
          author_id: userId ?? str(data.auteurId) ?? "unknown",
          author_name: str(data.auteur) ?? "Inconnu",
          updated_at: new Date().toISOString(),
          deleted_at: tombstone.deleted_at,
        });
      }
      results.push({ id, status: "ok" });
      continue;
    }

    try {
      if (entity === "attendance") {
        const row = mapAttendance(data, userId);
        if (!row) throw new Error("Champs obligatoires manquants (id, date)");
        buckets.attendance.push(row);
      } else if (entity === "transaction") {
        const row = mapTransaction(data, userId);
        if (!row) throw new Error("Champs obligatoires manquants (id, date)");
        buckets.transactions.push(row);
      } else if (entity === "player") {
        const row = mapPlayer(data, userId);
        if (!row) throw new Error("Champs obligatoires manquants (id, nom)");
        buckets.players.push(row);
      } else {
        throw new Error(`Entité inconnue : ${entity}`);
      }
      results.push({ id, status: "ok" });
    } catch (error) {
      results.push({
        id,
        status: "error",
        error: error instanceof Error ? error.message : String(error),
      });
    }
  }

  try {
    await upsert("dtnh_players", buckets.players, "id");
    await upsert("dtnh_attendance", buckets.attendance, "id");
    await upsert("dtnh_transactions", buckets.transactions, "id");

    rememberBatch(str(payload.batchId));

    await fetch(`${SUPABASE_URL}/rest/v1/dtnh_sync_log`, {
      method: "POST",
      headers: dbHeaders({ Prefer: "return=minimal" }),
      body: JSON.stringify({
        batch_id: str(payload.batchId),
        device_id: str(payload.deviceId),
        action,
        item_count: items.length,
        user_id: userId,
      }),
    });
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    return json({ ok: false, message: `Écriture Supabase impossible : ${message}` }, 502);
  }

  return json({
    ok: true,
    message: "Lot enregistré dans Supabase.",
    serverTime,
    identity,
    results,
  });
};

// Le service n'est pas ouvert lorsque les tests importent ce module
// (`DTNH_DISABLE_SERVE=1 deno test ...`) : sans cette garde, `deno test`
// laisserait un port ouvert. En production la variable est absente, donc la
// fonction démarre normalement.
if (Deno.env.get("DTNH_DISABLE_SERVE") !== "1") {
  Deno.serve(handleRequest);
}
