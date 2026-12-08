/**
 * ============================================================================
 *  Tests locaux de l'Edge Function `dtnh-sync` — sans Supabase, sans réseau
 * ============================================================================
 *  Le mapping des lignes (JSON nommé -> colonnes PostgreSQL) est le point où
 *  une régression est la plus coûteuse : elle n'apparaît qu'au moment de
 *  l'écriture réelle, côté serveur. On teste donc ces fonctions pures ici.
 *
 *  Usage :  deno test supabase/functions/dtnh-sync/
 *  Sortie : code 0 si tout passe, 1 sinon (utilisable en CI).
 * ============================================================================
 */
import {
  buildClubConfig,
  buildCursor,
  buildPullResponse,
  clampPullLimit,
  idempotentReplay,
  isDeleteItem,
  mapAttendance,
  mapPlayer,
  mapTransaction,
  normalizePullEntities,
  rememberBatch,
  softDeleteRow,
} from "./index.ts";
import { assertEquals, assert, assertExists } from "./asserts.ts";

Deno.test("buildClubConfig : la config Sheets est distribuée", () => {
  const body = buildClubConfig({
    sheetsWebhookUrl: "https://script.google.com/macros/s/ABC/exec",
    sheetsWebhookSecret: "secret-sheet",
    sheetId: "sheet-1",
    supabaseUrl: "https://example.supabase.co",
    serverTime: "2026-11-17T08:00:00.000Z",
    identity: "google",
    userId: "user-uuid",
  });
  assertEquals(body.ok, true);
  assertEquals(body.identity, "google");
  assertEquals(body.userId, "user-uuid");
  assertEquals(body.supabaseUrl, "https://example.supabase.co/functions/v1/dtnh-sync");
  const sheets = body.sheets as Record<string, unknown>;
  assertEquals(sheets.webhookUrl, "https://script.google.com/macros/s/ABC/exec");
  assertEquals(sheets.webhookSecret, "secret-sheet");
  assertEquals(sheets.sheetId, "sheet-1");
  assertExists(body.serverTime);
});

Deno.test("buildClubConfig : sans webhook, réponse valide et sans secret", () => {
  const body = buildClubConfig({
    sheetsWebhookUrl: "  ",
    sheetsWebhookSecret: "ne-doit-pas-fuiter",
    sheetId: "",
    supabaseUrl: "https://example.supabase.co",
    serverTime: "2026-11-17T08:00:00.000Z",
    identity: "google",
    userId: null,
  });
  assertEquals(body.ok, true);
  const sheets = body.sheets as Record<string, unknown>;
  assertEquals(sheets.webhookUrl, null);
  assertEquals(sheets.webhookSecret, null);
  assertEquals(sheets.sheetId, null);
});

Deno.test("mapPlayer : la date de naissance devient birth_date", () => {
  const row = mapPlayer(
    {
      id: "p-1",
      nom: "Rakoto Jean",
      categorie: "U16",
      dateNaissance: "2010-04-17",
      numero: 7,
      telephone: "0340000000",
      actif: true,
      createdAt: "2026-11-05T08:00:00.000Z",
      updatedAt: "2026-11-05T08:00:00.000Z",
    },
    null,
  );
  assertEquals(row?.birth_date, "2010-04-17");
  assertEquals(row?.jersey_number, 7);
  assertEquals(row?.is_active, true);
});

Deno.test("mapPlayer : date de naissance absente -> null", () => {
  const row = mapPlayer(
    { id: "p-2", nom: "Sans Date", categorie: "U12" },
    null,
  );
  assertEquals(row?.birth_date, null);
});

Deno.test("mapPlayer : date partielle rejetée, jamais inventée", () => {
  // `dateOnly` n'accepte que `yyyy-MM-dd` : une saisie libre ne doit pas
  // produire une date approximative en base.
  const row = mapPlayer(
    { id: "p-3", nom: "Partiel", categorie: "U12", dateNaissance: "17/04/2010" },
    null,
  );
  assertEquals(row?.birth_date, null);
});

Deno.test("mapPlayer : identifiant et nom obligatoires", () => {
  assertEquals(mapPlayer({ nom: "Sans ID" }, null), null);
  assertEquals(mapPlayer({ id: "p-4" }, null), null);
});

Deno.test("mapPlayer : owner_id suit la session fournie", () => {
  const row = mapPlayer(
    { id: "p-5", nom: "Membre", categorie: "U16" },
    "user-uuid",
  );
  assertEquals(row?.owner_id, "user-uuid");
});

Deno.test("mapAttendance : champs de traçabilité conservés", () => {
  const row = mapAttendance(
    {
      id: "a-1",
      date: "2026-11-05",
      categorie: "U16",
      joueur: "Rakoto Jean",
      statut: "Présent",
      auteur: "Coach Naina",
      heure: "16:30",
      joueurId: "p-1",
      sessionId: "s-1",
      numero: 7,
      auteurId: "local-author",
      updatedAt: "2026-11-05T16:30:00.000Z",
    },
    null,
  );
  assertEquals(row?.session_date, "2026-11-05");
  assertEquals(row?.player_name, "Rakoto Jean");
  assertEquals(row?.author_id, "local-author");
  assert(row?.recorded_at !== undefined);
});

Deno.test("mapTransaction : montant et mois conservés", () => {
  const row = mapTransaction(
    {
      id: "t-1",
      date: "2026-11-04",
      flux: "Entrée",
      categorie: "Écolage",
      montant: 50000,
      mois: "2026-11",
      updatedAt: "2026-11-04T10:00:00.000Z",
    },
    null,
  );
  assertEquals(row?.amount, 50000);
  assertEquals(row?.period_month, "2026-11");
});

// ---------------------------------------------------------------------------
//  Synchronisation descendante (delta pull) et robustesse du push
// ---------------------------------------------------------------------------

Deno.test("normalizePullEntities : liste blanche, jamais d'invention", () => {
  assertEquals(normalizePullEntities(["player", "PLAYER", " Attendance "]), [
    "player",
    "attendance",
  ]);
  // Entité inconnue ignorée ; liste vide -> toutes les entités.
  assertEquals(normalizePullEntities(["inconnue"]), [
    "player",
    "attendance",
    "transaction",
  ]);
  assertEquals(normalizePullEntities(undefined), [
    "player",
    "attendance",
    "transaction",
  ]);
});

Deno.test("clampPullLimit : borné entre 1 et 1000, défaut 500", () => {
  assertEquals(clampPullLimit(undefined), 500);
  assertEquals(clampPullLimit(0), 1);
  assertEquals(clampPullLimit(-40), 1);
  assertEquals(clampPullLimit(5000), 1000);
  assertEquals(clampPullLimit(120.9), 120);
  assertEquals(clampPullLimit("250"), 250);
});

Deno.test("buildCursor : curseur composite stable", () => {
  const row = {
    out_id: "player-1",
    out_updated_at: "2026-12-08T06:00:01.000Z",
  };
  assertEquals(buildCursor(row), "2026-12-08T06:00:01.000Z|player-1");
  assertEquals(buildCursor(undefined), null);
  assertEquals(buildCursor({ out_id: "x" }), null);
});

Deno.test("buildPullResponse : regroupe par entité et garde le tombstone", () => {
  const body = buildPullResponse(
    [
      {
        out_entity: "player",
        out_id: "p1",
        out_updated_at: "2026-12-08T06:00:01.000Z",
        out_revision: 3,
        out_is_deleted: false,
        out_payload: { id: "p1", nom: "Rakoto" },
      },
      {
        out_entity: "player",
        out_id: "p2",
        out_updated_at: "2026-12-08T06:00:02.000Z",
        out_revision: 4,
        out_is_deleted: true,
        out_payload: { id: "p2", nom: "Supprimé" },
      },
    ],
    {
      limit: 500,
      since: "2026-12-08T00:00:00.000Z",
      serverTime: "2026-12-08T07:00:00.000Z",
    },
  );

  assertEquals(body.ok, true);
  assertEquals(body.hasMore, false);
  assertEquals(body.count, 2);
  const records = body.records as Record<string, Record<string, unknown>[]>;
  assertEquals(records.player.length, 2);
  assertEquals(records.player[1].is_deleted, true);
  // Les métadonnées d'autorité viennent du serveur, pas du payload client.
  assertEquals(records.player[1].revision, 4);
  assertEquals(records.attendance.length, 0);
});

Deno.test("buildPullResponse : page pleine -> hasMore et curseur", () => {
  const rows = [
    {
      out_entity: "attendance",
      out_id: "a1",
      out_updated_at: "2026-12-08T06:00:01.000Z",
      out_revision: 1,
      out_is_deleted: false,
      out_payload: { id: "a1" },
    },
    {
      out_entity: "attendance",
      out_id: "a2",
      out_updated_at: "2026-12-08T06:00:02.000Z",
      out_revision: 1,
      out_is_deleted: false,
      out_payload: { id: "a2" },
    },
  ];
  const body = buildPullResponse(rows, {
    limit: 2,
    since: "2026-12-08T00:00:00.000Z",
    serverTime: "2026-12-08T07:00:00.000Z",
  });
  assertEquals(body.hasMore, true);
  assertEquals(body.cursor, "2026-12-08T06:00:02.000Z|a2");
});

Deno.test("softDeleteRow : tombstone par entité, inconnue rejetée", () => {
  const player = softDeleteRow("player");
  assertExists(player);
  assertEquals(player!.is_active, false);
  assertExists(player!.deleted_at);

  const attendance = softDeleteRow("attendance");
  assertExists(attendance!.deleted_at);
  assertEquals("is_active" in attendance!, false);

  const transaction = softDeleteRow("transaction");
  assertExists(transaction!.deleted_at);

  assertEquals(softDeleteRow("inconnue"), null);
});

Deno.test("isDeleteItem : delete reconnu, upsert par défaut", () => {
  assertEquals(isDeleteItem({ id: "x", operation: "delete" }), true);
  assertEquals(isDeleteItem({ id: "x", operation: "DELETE" }), true);
  assertEquals(isDeleteItem({ id: "x", operation: "upsert" }), false);
  assertEquals(isDeleteItem({ id: "x" }), false);
});

Deno.test("idempotentReplay : rien avant mémorisation, duplicate après", () => {
  const items = [{ id: "item-1" }, { id: "item-2" }];
  // Lot inconnu : pas de rejeu (le premier envoi doit être traité).
  assertEquals(idempotentReplay("batch-x", items, "2026-12-08T07:00:00Z"), null);

  rememberBatch("batch-x");
  const replay = idempotentReplay("batch-x", items, "2026-12-08T07:00:00Z");
  assertExists(replay);
  assertEquals(replay!.replayed, true);
  const results = replay!.results as Record<string, unknown>[];
  assertEquals(results.length, 2);
  // L'id renvoyé est celui de l'item de file, celui que le client attend.
  assertEquals(results[0].id, "item-1");
  assertEquals(results[0].status, "duplicate");

  // Sans `batchId`, jamais de rejeu (compatibilité anciens clients).
  assertEquals(idempotentReplay(null, items, "2026-12-08T07:00:00Z"), null);
});
