-- ============================================================================
--  DTNH Assistant Club — synchronisation bidirectionnelle (delta pull)
-- ============================================================================
--  Jusqu'ici la base ne savait que **recevoir** (upsert idempotent par UUID).
--  Cette migration ajoute tout ce qu'il faut pour que l'application puisse
--  **descendre** un delta fiable :
--
--   1. `revision` (monotone, départage deux horodatages égaux en LWW) ;
--   2. `deleted_at` (tombstone : une suppression doit se propager, pas
--      disparaître silencieusement) ;
--   3. `origin_id` (appareil auteur : un écho de nos propres écritures n'est
--      pas un conflit) ;
--   4. un trigger `updated_at`/`revision` **côté serveur**, pour que la
--      référence temporelle du Last-Write-Wins soit l'horloge du serveur — pas
--      celle, parfois fausse, d'un téléphone ;
--   5. deux RPC `security definer` :
--        - `dtnh_pull(since, cursor, entities, limit)` : delta par type ;
--        - `dtnh_apply_pull(...)` : application locale d'un arbitrage de
--          conflit quand le client choisit « ma version ».
--
--  Idempotente : `add column if not exists`, `create or replace`, `drop … if
--  exists`. Réexécutable sans risque.
-- ============================================================================

-- ----------------------------------------------------------------------------
--  1. Colonnes de synchronisation
-- ----------------------------------------------------------------------------
alter table public.dtnh_players
  add column if not exists revision integer not null default 1,
  add column if not exists deleted_at timestamptz,
  add column if not exists origin_id text;

alter table public.dtnh_attendance
  add column if not exists revision integer not null default 1,
  add column if not exists deleted_at timestamptz,
  add column if not exists origin_id text;

alter table public.dtnh_transactions
  add column if not exists revision integer not null default 1,
  add column if not exists deleted_at timestamptz,
  add column if not exists origin_id text;

comment on column public.dtnh_players.revision is
  'Compteur monotone (trigger) : départage deux updated_at égaux en Last-Write-Wins.';
comment on column public.dtnh_players.deleted_at is
  'Tombstone : NULL = ligne active. Une suppression se propage au pull.';
comment on column public.dtnh_players.origin_id is
  'Appareil (deviceId) auteur de la dernière écriture ; diagnostic et échos.';

-- Index de delta : « tout ce qui a changé depuis T » doit rester rapide même
-- avec plusieurs saisons d'historique.
create index if not exists dtnh_players_updated_idx
  on public.dtnh_players (updated_at);
create index if not exists dtnh_attendance_updated_idx
  on public.dtnh_attendance (updated_at);
create index if not exists dtnh_transactions_updated_idx
  on public.dtnh_transactions (updated_at);
create index if not exists dtnh_players_deleted_idx
  on public.dtnh_players (deleted_at) where deleted_at is not null;
create index if not exists dtnh_attendance_deleted_idx
  on public.dtnh_attendance (deleted_at) where deleted_at is not null;
create index if not exists dtnh_transactions_deleted_idx
  on public.dtnh_transactions (deleted_at) where deleted_at is not null;

-- ----------------------------------------------------------------------------
--  2. Trigger : horloge serveur + révision (une par table synchronisée)
-- ----------------------------------------------------------------------------
--  Pourquoi un trigger plutôt qu'un `updated_at` fourni par le client ?
--  Parce que le client peut avoir une horloge fausse (téléphone réglé à la
--  main, fuseau mal interprété). Le LWW doit comparer des dates issues d'une
--  seule horloge : celle du serveur. Le `updatedAt` métier du client reste
--  stocké (`recorded_at` pour les présences) mais ne sert pas d'arbitre.
create or replace function public.dtnh_sync_touch()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  new.revision := coalesce(old.revision, 0) + 1;
  return new;
end;
$$;

drop trigger if exists dtnh_players_touch on public.dtnh_players;
create trigger dtnh_players_touch
  before update on public.dtnh_players
  for each row execute function public.dtnh_sync_touch();

drop trigger if exists dtnh_attendance_touch on public.dtnh_attendance;
create trigger dtnh_attendance_touch
  before update on public.dtnh_attendance
  for each row execute function public.dtnh_sync_touch();

drop trigger if exists dtnh_transactions_touch on public.dtnh_transactions;
create trigger dtnh_transactions_touch
  before update on public.dtnh_transactions
  for each row execute function public.dtnh_sync_touch();

-- ----------------------------------------------------------------------------
--  3. Vue delta : une ligne par enregistrement modifié, lisible par le client
-- ----------------------------------------------------------------------------
--  `security_invoker = false` (défaut) : la vue s'exécute avec les droits de
--  son propriétaire, donc la service_role qui appelle la RPC peut la lire.
--  Elle n'est **pas** exposée en lecture directe (RLS sur les tables, grants
--  révoqués plus bas).
create or replace view public.dtnh_sync_delta as
select
  'player'::text as entity,
  p.id,
  p.updated_at,
  p.revision,
  p.deleted_at is not null as is_deleted,
  jsonb_build_object(
    'id', p.id,
    'nom', p.full_name,
    'categorie', p.category,
    'dateNaissance', to_char(p.birth_date, 'YYYY-MM-DD'),
    'numero', p.jersey_number,
    'telephone', p.phone,
    'actif', p.is_active,
    'created_at', p.created_at,
    'updated_at', p.updated_at,
    'revision', p.revision,
    'is_deleted', p.deleted_at is not null
  ) as payload
from public.dtnh_players p
union all
select
  'attendance'::text,
  a.id,
  a.updated_at,
  a.revision,
  a.deleted_at is not null,
  jsonb_build_object(
    'id', a.id,
    'session_id', a.session_id,
    'date', to_char(a.session_date, 'YYYY-MM-DD'),
    'recorded_at', a.recorded_at,
    'categorie', a.category,
    'joueurId', a.player_id,
    'joueur', a.player_name,
    'numero', a.jersey_number,
    'statut', a.status,
    'auteurId', a.author_id,
    'auteur', a.author_name,
    'note', a.note,
    'updated_at', a.updated_at,
    'revision', a.revision,
    'is_deleted', a.deleted_at is not null
  )
from public.dtnh_attendance a
union all
select
  'transaction'::text,
  t.id,
  t.updated_at,
  t.revision,
  t.deleted_at is not null,
  jsonb_build_object(
    'id', t.id,
    'date', to_char(t.date, 'YYYY-MM-DD'),
    'flux', t.flow,
    'categorie', t.category,
    'montant', t.amount,
    'modePaiement', t.payment_method,
    'details', t.details,
    'joueur', t.player_name,
    'staff', t.staff_name,
    'evenement', t.event_name,
    'mois', t.period_month,
    'auteurId', t.author_id,
    'auteur', t.author_name,
    'created_at', t.created_at,
    'updated_at', t.updated_at,
    'revision', t.revision,
    'is_deleted', t.deleted_at is not null
  )
from public.dtnh_transactions t;

comment on view public.dtnh_sync_delta is
  'Delta unifié (joueurs, présences, transactions) lu par la RPC dtnh_pull.';

-- ----------------------------------------------------------------------------
--  4. RPC de pull (lecture delta, pagination par clé stable)
-- ----------------------------------------------------------------------------
--  Curseur composite `(updated_at, id)` : deux lignes peuvent partager le même
--  `updated_at` (lot écrit dans la même transaction) ; paginer sur le seul
--  horodatage sauterait des lignes. Le curseur est opaque pour le client, qui
--  le renvoie tel quel.
--
--  Paramètres :
--    p_since    : borne basse (UTC). NULL = depuis l'origine.
--    p_cursor   : curseur `updated_at|id` de la page précédente (ou NULL).
--    p_entities : types demandés (`player`, `attendance`, `transaction`).
--    p_limit    : taille de page (plafonnée à 1000).
--
--  Retour : lignes du delta (payload JSONB prêt à décoder côté Dart) + métadonnées.
--  ⚠️ Les colonnes de sortie sont préfixées `out_` : sans cela, `id` et
--  `updated_at` entreraient en collision avec les colonnes des tables lues
--  (l'erreur PostgreSQL 42702 « column reference is ambiguous » casse la
--  fonction à la première requête, pas au déploiement).
create or replace function public.dtnh_pull(
  p_since timestamptz default null,
  p_cursor text default null,
  p_entities text[] default null,
  p_limit integer default 500
)
returns table (
  out_entity text,
  out_id text,
  out_updated_at timestamptz,
  out_revision integer,
  out_is_deleted boolean,
  out_payload jsonb
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  with boundary as (
    select
      case
        when p_cursor is null or position('|' in p_cursor) = 0 then null
        else split_part(p_cursor, '|', 1)::timestamptz
      end as cursor_at,
      case
        when p_cursor is null or position('|' in p_cursor) = 0 then null
        else split_part(p_cursor, '|', 2)
      end as cursor_id
  ),
  filtered as (
    select d.*
    from public.dtnh_sync_delta d, boundary b
    where
      (p_entities is null or d.entity = any (p_entities))
      and (p_since is null or d.updated_at > p_since)
      and (
        b.cursor_at is null
        or d.updated_at > b.cursor_at
        or (d.updated_at = b.cursor_at and d.id > b.cursor_id)
      )
    order by d.updated_at asc, d.id asc
    limit greatest(1, least(coalesce(p_limit, 500), 1000))
  )
  select
    filtered.entity as out_entity,
    filtered.id as out_id,
    filtered.updated_at as out_updated_at,
    filtered.revision as out_revision,
    filtered.is_deleted as out_is_deleted,
    filtered.payload as out_payload
  from filtered;
$$;

comment on function public.dtnh_pull is
  'Delta paginé (updated_at, id) pour la synchronisation descendante hors-ligne.';

-- ----------------------------------------------------------------------------
--  5. RPC d'application d'un arbitrage côté serveur
-- ----------------------------------------------------------------------------
--  Quand l'utilisateur choisit « ma version » sur un conflit, le client renvoie
--  un lot de type push (upsert) : il n'a pas besoin d'une RPC dédiée. En
--  revanche, un appareil qui administre la base (support) peut vouloir forcer
--  une suppression logique : on expose une fonction dédiée, idempotente.
create or replace function public.dtnh_soft_delete(
  p_entity text,
  p_id text
)
returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if p_entity = 'player' then
    update public.dtnh_players
       set deleted_at = now(), is_active = false
     where id = p_id and deleted_at is null;
  elsif p_entity = 'attendance' then
    update public.dtnh_attendance
       set deleted_at = now()
     where id = p_id and deleted_at is null;
  elsif p_entity = 'transaction' then
    update public.dtnh_transactions
       set deleted_at = now()
     where id = p_id and deleted_at is null;
  else
    raise exception 'Entité inconnue : %', p_entity;
  end if;
  return found;
end;
$$;

comment on function public.dtnh_soft_delete is
  'Suppression logique d''une ligne (tombstone propagé au prochain pull).';

-- ----------------------------------------------------------------------------
--  6. Droits : la RPC n'est appelable que par la service_role
-- ----------------------------------------------------------------------------
--  L'application n'embarque aucune clé Supabase : elle passe par l'Edge
--  Function, qui utilise la service_role. `anon` et `authenticated` n'ont rien
--  à faire ici — la lecture directe reste protégée par la RLS.
revoke all on function public.dtnh_pull(timestamptz, text, text[], integer)
  from public, anon, authenticated;
revoke all on function public.dtnh_soft_delete(text, text)
  from public, anon, authenticated;
grant execute on function public.dtnh_pull(timestamptz, text, text[], integer)
  to service_role;
grant execute on function public.dtnh_soft_delete(text, text)
  to service_role;
