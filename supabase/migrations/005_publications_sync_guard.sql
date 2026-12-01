-- App 04 (lost_found_oauth_fcm_app) - Fase 4C (Subetapa 4C.1)
-- Migración 005: Control global de concurrencia (server_revision), registro histórico de idempotencia
-- (public.publication_mutation_log), cierre de escrituras directas sobre public.publications,
-- revocación estricta de privilegios excesivos (incluyendo TRUNCATE a service_role),
-- protección contra borrado físico/TRUNCATE/cascadas huérfanas y RPC public.sync_publication_mutation.
--
-- Requiere que las migraciones 001_initial_schema.sql, 002_rls_policies.sql,
-- 003_storage_policies.sql y 004_user_fcm_devices.sql estén aplicadas.
-- Compatible con la política H-14 de Storage (003_storage_policies.sql) conservando SELECT
-- y la política "publications_select_visible" sobre public.publications.
-- No ejecutar ni desplegar automáticamente sin revisión y autorización expresa del usuario.

BEGIN;

-- ============================================================================
-- 1. COLUMNAS DE CONCURRENCIA GLOBAL EN public.publications
-- ============================================================================
-- Las filas preexistentes reciben automáticamente server_revision = 1 y last_mutation_id = NULL.
ALTER TABLE public.publications
  ADD COLUMN IF NOT EXISTS server_revision bigint NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS last_mutation_id uuid;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_constraint AS c
    WHERE c.conname = 'publications_server_revision_positive'
      AND c.conrelid = 'public.publications'::pg_catalog.regclass
  ) THEN
    ALTER TABLE public.publications
      ADD CONSTRAINT publications_server_revision_positive
      CHECK (server_revision >= 1);
  END IF;
END;
$$;

-- ============================================================================
-- 2. TABLA DE IDEMPOTENCIA HISTÓRICA: public.publication_mutation_log
-- ============================================================================
-- Retiene el 100% de las mutaciones confirmadas durante 30 días reales (clock_timestamp)
-- sin poda por conteo. Acceso directo revocado a PUBLIC, anon, authenticated y service_role
-- (la RPC public.sync_publication_mutation opera exclusivamente como propietario postgres).
CREATE TABLE IF NOT EXISTS public.publication_mutation_log (
  owner_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  mutation_id uuid NOT NULL,
  publication_id uuid NOT NULL REFERENCES public.publications(id) ON DELETE CASCADE,
  operation text NOT NULL
    CHECK (operation IN ('upsert', 'delete')),
  original_outcome text NOT NULL
    CHECK (original_outcome IN ('applied', 'applied_tombstone')),
  resulting_server_revision bigint NOT NULL
    CHECK (resulting_server_revision >= 1),
  resulting_deleted_at timestamptz,
  previous_photo_path text,
  client_issued_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
  CONSTRAINT pk_publication_mutation_log PRIMARY KEY (owner_id, mutation_id)
);

ALTER TABLE public.publication_mutation_log OWNER TO postgres;

CREATE INDEX IF NOT EXISTS idx_pub_mutation_log_owner_created
  ON public.publication_mutation_log (owner_id, created_at ASC);

CREATE INDEX IF NOT EXISTS idx_pub_mutation_log_pub_created
  ON public.publication_mutation_log (publication_id, created_at DESC);

-- RLS habilitada SIN FORCE ROW LEVEL SECURITY y con 0 políticas permisivas (default-deny):
-- el propietario postgres (mediante la RPC SECURITY DEFINER y ON DELETE CASCADE desde auth.users)
-- opera limpiamente; PUBLIC, anon, authenticated y service_role carecen de todo privilegio directo.
ALTER TABLE public.publication_mutation_log ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.publication_mutation_log NO FORCE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.publication_mutation_log FROM PUBLIC;
REVOKE ALL ON TABLE public.publication_mutation_log FROM anon;
REVOKE ALL ON TABLE public.publication_mutation_log FROM authenticated;
REVOKE ALL ON TABLE public.publication_mutation_log FROM service_role;

-- ============================================================================
-- 3. CIERRE DE ESCRITURAS DIRECTAS Y PRIVILEGIOS MÍNIMOS EN publications Y profiles
-- ============================================================================
-- Asegura propietario postgres y ausencia de FORCE ROW LEVEL SECURITY para operación de la RPC.
ALTER TABLE public.publications OWNER TO postgres;
ALTER TABLE public.publications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.publications NO FORCE ROW LEVEL SECURITY;

ALTER TABLE public.profiles OWNER TO postgres;
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profiles NO FORCE ROW LEVEL SECURITY;

-- En public.publications: se revoca TODO privilegio heredado por DEFAULT PRIVILEGES (incluyendo
-- INSERT, UPDATE, DELETE y TRUNCATE tanto a clientes como a service_role) y se otorga únicamente
-- SELECT a anon, authenticated y service_role. Ni clientes ni service_role pueden eludir la RPC
-- ni ejecutar TRUNCATE / DELETE físico.
REVOKE ALL ON TABLE public.publications FROM PUBLIC;
REVOKE ALL ON TABLE public.publications FROM anon;
REVOKE ALL ON TABLE public.publications FROM authenticated;
REVOKE ALL ON TABLE public.publications FROM service_role;
GRANT SELECT ON TABLE public.publications TO anon, authenticated, service_role;

DROP POLICY IF EXISTS "publications_insert_owner" ON public.publications;
DROP POLICY IF EXISTS "publications_update_owner" ON public.publications;
DROP POLICY IF EXISTS "publications_delete_owner" ON public.publications;

-- En public.profiles: se revoca TODO privilegio heredado por DEFAULT PRIVILEGES (eliminando
-- especialmente DELETE y TRUNCATE para PUBLIC, anon, authenticated y service_role).
-- authenticated conserva únicamente SELECT, INSERT, UPDATE (bajo políticas 002_rls_policies.sql)
-- y service_role conserva únicamente SELECT de lectura administrativa/backend sin escritura ni TRUNCATE.
REVOKE ALL ON TABLE public.profiles FROM PUBLIC;
REVOKE ALL ON TABLE public.profiles FROM anon;
REVOKE ALL ON TABLE public.profiles FROM authenticated;
REVOKE ALL ON TABLE public.profiles FROM service_role;
GRANT SELECT, INSERT, UPDATE ON TABLE public.profiles TO authenticated;
GRANT SELECT ON TABLE public.profiles TO service_role;

-- ============================================================================
-- 4. TRIGGERS DE PROTECCIÓN DE REVISIONES, TOMBSTONES, CASCADAS Y TRUNCATE
-- ============================================================================

-- 4.1 Guardián de monotonicidad de server_revision, identidad y carácter terminal de deleted_at.
-- Se dispara alfabéticamente antes de trg_publications_updated_at ('s' < 'u').
CREATE OR REPLACE FUNCTION public.enforce_publication_sync_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.server_revision := 1;
    IF NEW.deleted_at IS NOT NULL THEN
      NEW.photo_path := NULL;
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.owner_id IS DISTINCT FROM OLD.owner_id THEN
    RAISE EXCEPTION 'PUBLICATION_IMMUTABLE_IDENTITY: no se permite modificar id ni owner_id de una publicación.'
      USING ERRCODE = 'P0001';
  END IF;

  IF OLD.deleted_at IS NOT NULL THEN
    IF NEW.deleted_at IS NULL THEN
      RAISE EXCEPTION 'TOMBSTONE_TERMINAL: no se permite reactivar una publicación eliminada.'
        USING ERRCODE = 'P0001';
    END IF;
    RAISE EXCEPTION 'TOMBSTONE_TERMINAL: una publicación eliminada es terminal y no admite modificaciones.'
      USING ERRCODE = 'P0001';
  END IF;

  IF NEW.deleted_at IS NOT NULL THEN
    NEW.photo_path := NULL;
  END IF;

  NEW.server_revision := OLD.server_revision + 1;
  RETURN NEW;
END;
$$;

ALTER FUNCTION public.enforce_publication_sync_guard() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.enforce_publication_sync_guard() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.enforce_publication_sync_guard() FROM anon;
REVOKE ALL ON FUNCTION public.enforce_publication_sync_guard() FROM authenticated;
REVOKE ALL ON FUNCTION public.enforce_publication_sync_guard() FROM service_role;

DROP TRIGGER IF EXISTS trg_publications_sync_guard ON public.publications;
CREATE TRIGGER trg_publications_sync_guard
  BEFORE INSERT OR UPDATE ON public.publications
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_publication_sync_guard();

-- 4.2 Protección de public.profiles frente a eliminación aislada mientras exista la cuenta en auth.users.
-- Permite únicamente el ON DELETE CASCADE originado al eliminar el usuario raíz en auth.users.
CREATE OR REPLACE FUNCTION public.prevent_orphan_profile_delete()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM auth.users AS au
    WHERE au.id = OLD.id
  ) THEN
    RAISE EXCEPTION 'PROFILE_DELETE_FORBIDDEN_WHILE_AUTH_USER_EXISTS: no se permite eliminar el perfil mientras exista la cuenta en auth.users.'
      USING ERRCODE = 'P0001';
  END IF;

  RETURN OLD;
END;
$$;

ALTER FUNCTION public.prevent_orphan_profile_delete() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.prevent_orphan_profile_delete() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.prevent_orphan_profile_delete() FROM anon;
REVOKE ALL ON FUNCTION public.prevent_orphan_profile_delete() FROM authenticated;
REVOKE ALL ON FUNCTION public.prevent_orphan_profile_delete() FROM service_role;

DROP TRIGGER IF EXISTS trg_profiles_prevent_orphan_delete ON public.profiles;
CREATE TRIGGER trg_profiles_prevent_orphan_delete
  BEFORE DELETE ON public.profiles
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_orphan_profile_delete();

-- 4.3 Protección de public.publications frente a borrado físico individual.
-- Permite únicamente el ON DELETE CASCADE cuando tanto auth.users como public.profiles fueron eliminados.
CREATE OR REPLACE FUNCTION public.prevent_publication_physical_delete()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM auth.users AS au
    WHERE au.id = OLD.owner_id
  ) OR EXISTS (
    SELECT 1
    FROM public.profiles AS prof
    WHERE prof.id = OLD.owner_id
  ) THEN
    RAISE EXCEPTION 'PHYSICAL_DELETE_FORBIDDEN_USE_TOMBSTONE: el borrado físico de publicaciones está prohibido; utilice tombstone lógico mediante sync_publication_mutation.'
      USING ERRCODE = 'P0001';
  END IF;

  RETURN OLD;
END;
$$;

ALTER FUNCTION public.prevent_publication_physical_delete() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.prevent_publication_physical_delete() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.prevent_publication_physical_delete() FROM anon;
REVOKE ALL ON FUNCTION public.prevent_publication_physical_delete() FROM authenticated;
REVOKE ALL ON FUNCTION public.prevent_publication_physical_delete() FROM service_role;

DROP TRIGGER IF EXISTS trg_publications_prevent_physical_delete ON public.publications;
CREATE TRIGGER trg_publications_prevent_physical_delete
  BEFORE DELETE ON public.publications
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_publication_physical_delete();

-- 4.4 Defensa en profundidad frente a TRUNCATE directo o TRUNCATE ... CASCADE (incluso por propietario):
-- PostgreSQL no ejecuta triggers FOR EACH ROW BEFORE DELETE ante TRUNCATE, pero sí ejecuta triggers
-- FOR EACH STATEMENT BEFORE TRUNCATE en todas las tablas afectadas directa o indirectamente por CASCADE.
-- No interfiere con la baja legítima en auth.users (que utiliza DELETE en cascada, nunca TRUNCATE).
CREATE OR REPLACE FUNCTION public.prevent_protected_sync_truncate()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'TRUNCATE_FORBIDDEN_SYNC_GUARD: TRUNCATE está prohibido sobre %.% para preservar tombstones e historial de mutaciones.',
    TG_TABLE_SCHEMA,
    TG_TABLE_NAME
    USING ERRCODE = 'P0001';
END;
$$;

ALTER FUNCTION public.prevent_protected_sync_truncate() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.prevent_protected_sync_truncate() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.prevent_protected_sync_truncate() FROM anon;
REVOKE ALL ON FUNCTION public.prevent_protected_sync_truncate() FROM authenticated;
REVOKE ALL ON FUNCTION public.prevent_protected_sync_truncate() FROM service_role;

DROP TRIGGER IF EXISTS trg_profiles_prevent_truncate ON public.profiles;
CREATE TRIGGER trg_profiles_prevent_truncate
  BEFORE TRUNCATE ON public.profiles
  FOR EACH STATEMENT
  EXECUTE FUNCTION public.prevent_protected_sync_truncate();

DROP TRIGGER IF EXISTS trg_publications_prevent_truncate ON public.publications;
CREATE TRIGGER trg_publications_prevent_truncate
  BEFORE TRUNCATE ON public.publications
  FOR EACH STATEMENT
  EXECUTE FUNCTION public.prevent_protected_sync_truncate();

DROP TRIGGER IF EXISTS trg_pub_mutation_log_prevent_truncate ON public.publication_mutation_log;
CREATE TRIGGER trg_pub_mutation_log_prevent_truncate
  BEFORE TRUNCATE ON public.publication_mutation_log
  FOR EACH STATEMENT
  EXECUTE FUNCTION public.prevent_protected_sync_truncate();

-- ============================================================================
-- 5. RPC TRANSACCIONAL AUTORIZADA: public.sync_publication_mutation
-- ============================================================================
CREATE OR REPLACE FUNCTION public.sync_publication_mutation(
  p_id uuid,
  p_operation text,
  p_expected_server_revision bigint,
  p_mutation_id uuid,
  p_mutation_issued_at timestamptz,
  p_superseded_mutation_id uuid DEFAULT NULL,
  p_owner_name text DEFAULT NULL,
  p_kind text DEFAULT NULL,
  p_name text DEFAULT NULL,
  p_description text DEFAULT NULL,
  p_category text DEFAULT NULL,
  p_location text DEFAULT NULL,
  p_event_date timestamptz DEFAULT NULL,
  p_resolved_at timestamptz DEFAULT NULL,
  p_status text DEFAULT NULL,
  p_photo_path text DEFAULT NULL
)
RETURNS TABLE (
  outcome text,
  applied_server_revision bigint,
  current_server_revision bigint,
  deleted_at timestamptz,
  previous_photo_path text,
  server_now timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
#variable_conflict use_column
DECLARE
  v_uid uuid;
  v_op text;
  v_wall_now timestamptz;
  v_row public.publications%ROWTYPE;
  v_new public.publications%ROWTYPE;
  v_log public.publication_mutation_log%ROWTYPE;
  v_row_exists boolean := false;
  v_version_matches boolean := false;
  v_owner_name text;
  v_kind text;
  v_name text;
  v_description text;
  v_category text;
  v_location text;
  v_event_date timestamptz;
  v_status text;
  v_photo_path text;
  v_expected_prefix text;
  v_prev_photo text;
BEGIN
  -- 5.1 Autenticación obligatoria y validación de parámetros estructurales.
  v_uid := auth.uid();
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'UNAUTHENTICATED: se requiere sesión autenticada para sincronizar publicaciones.'
      USING ERRCODE = '28000';
  END IF;

  IF p_id IS NULL OR p_mutation_id IS NULL THEN
    RAISE EXCEPTION 'INVALID_MUTATION_ARGS: p_id y p_mutation_id son obligatorios.'
      USING ERRCODE = '22023';
  END IF;

  v_op := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_operation, '')));
  IF v_op NOT IN ('upsert', 'delete') THEN
    RAISE EXCEPTION 'INVALID_OPERATION: p_operation debe ser upsert o delete.'
      USING ERRCODE = '22023';
  END IF;

  IF p_expected_server_revision IS NULL OR p_expected_server_revision < 0 THEN
    RAISE EXCEPTION 'INVALID_EXPECTED_REVISION: p_expected_server_revision debe ser >= 0.'
      USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.profiles AS prof
    WHERE prof.id = v_uid
  ) THEN
    RAISE EXCEPTION 'PROFILE_REQUIRED: el perfil del usuario autenticado debe existir en public.profiles antes de sincronizar.'
      USING ERRCODE = '23503';
  END IF;

  -- 5.2 Serialización transaccional por UUID (cubre carrera de inserción cuando aún no existe fila)
  -- y captura de hora real del servidor posterior a cualquier espera por lock.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('publications:' || p_id::text, 0)
  );
  v_wall_now := pg_catalog.clock_timestamp();

  -- 5.3 Bloqueo de fila existente y verificación estricta de propiedad.
  SELECT pub.*
  INTO v_row
  FROM public.publications AS pub
  WHERE pub.id = p_id
  FOR UPDATE;

  v_row_exists := FOUND;

  IF v_row_exists AND v_row.owner_id <> v_uid THEN
    RAISE EXCEPTION 'FORBIDDEN_PUBLICATION_OWNER: la publicación pertenece a otro usuario.'
      USING ERRCODE = '42501';
  END IF;

  -- 5.4 Idempotencia histórica exacta (evaluada antes de p_mutation_issued_at):
  -- cubre M1 -> M2 -> reintento M1 durante 30 días reales y respaldo O(1) en last_mutation_id.
  SELECT pml.*
  INTO v_log
  FROM public.publication_mutation_log AS pml
  WHERE pml.owner_id = v_uid
    AND pml.mutation_id = p_mutation_id;

  IF FOUND THEN
    IF v_log.publication_id <> p_id THEN
      RAISE EXCEPTION 'MUTATION_ID_REUSED_ACROSS_ENTITIES: mutation_id ya fue registrado para otra publicación.'
        USING ERRCODE = '22023';
    END IF;

    RETURN QUERY
    SELECT
      CASE
        WHEN v_log.original_outcome = 'applied_tombstone' THEN 'already_deleted'::text
        ELSE 'already_applied'::text
      END,
      v_log.resulting_server_revision,
      CASE
        WHEN v_row_exists THEN v_row.server_revision
        ELSE v_log.resulting_server_revision
      END,
      CASE
        WHEN v_row_exists THEN v_row.deleted_at
        ELSE v_log.resulting_deleted_at
      END,
      v_log.previous_photo_path,
      pg_catalog.clock_timestamp();
    RETURN;
  END IF;

  IF v_row_exists
     AND v_row.last_mutation_id IS NOT NULL
     AND v_row.last_mutation_id = p_mutation_id THEN
    RETURN QUERY
    SELECT
      CASE
        WHEN v_row.deleted_at IS NOT NULL THEN 'already_deleted'::text
        ELSE 'already_applied'::text
      END,
      v_row.server_revision,
      v_row.server_revision,
      v_row.deleted_at,
      NULL::text,
      pg_catalog.clock_timestamp();
    RETURN;
  END IF;

  -- 5.5 Validación del contrato temporal cooperativo ([-14 days, +15 minutes] respecto a clock_timestamp).
  IF p_mutation_issued_at IS NULL THEN
    RAISE EXCEPTION 'INVALID_ISSUED_AT: p_mutation_issued_at es obligatorio.'
      USING ERRCODE = '22023';
  END IF;

  IF p_mutation_issued_at > (v_wall_now + interval '15 minutes') THEN
    RETURN QUERY
    SELECT
      'clock_skew_rejected'::text,
      NULL::bigint,
      CASE WHEN v_row_exists THEN v_row.server_revision ELSE NULL::bigint END,
      CASE WHEN v_row_exists THEN v_row.deleted_at ELSE NULL::timestamptz END,
      NULL::text,
      pg_catalog.clock_timestamp();
    RETURN;
  END IF;

  IF p_mutation_issued_at < (v_wall_now - interval '14 days') THEN
    RETURN QUERY
    SELECT
      'expired_mutation'::text,
      NULL::bigint,
      CASE WHEN v_row_exists THEN v_row.server_revision ELSE NULL::bigint END,
      CASE WHEN v_row_exists THEN v_row.deleted_at ELSE NULL::timestamptz END,
      NULL::text,
      pg_catalog.clock_timestamp();
    RETURN;
  END IF;

  -- 5.6 Validación de campos de dominio cuando la operación es upsert.
  IF v_op = 'upsert' THEN
    v_owner_name := COALESCE(NULLIF(pg_catalog.btrim(COALESCE(p_owner_name, '')), ''), 'Usuario registrado');
    v_kind := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_kind, '')));
    v_name := pg_catalog.btrim(COALESCE(p_name, ''));
    v_description := pg_catalog.btrim(COALESCE(p_description, ''));
    v_category := pg_catalog.btrim(COALESCE(p_category, ''));
    v_location := pg_catalog.btrim(COALESCE(p_location, ''));
    v_status := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_status, '')));
    v_photo_path := NULLIF(pg_catalog.btrim(COALESCE(p_photo_path, '')), '');

    IF v_kind NOT IN ('lost', 'found') THEN
      RAISE EXCEPTION 'INVALID_KIND: kind debe ser lost o found.'
        USING ERRCODE = '22023';
    END IF;

    IF pg_catalog.char_length(v_name) = 0
       OR pg_catalog.char_length(v_description) = 0
       OR pg_catalog.char_length(v_category) = 0
       OR pg_catalog.char_length(v_location) = 0 THEN
      RAISE EXCEPTION 'INVALID_PUBLICATION_FIELDS: name, description, category y location no pueden estar vacíos.'
        USING ERRCODE = '22023';
    END IF;

    IF p_event_date IS NULL THEN
      RAISE EXCEPTION 'INVALID_EVENT_DATE: event_date es obligatorio en upsert.'
        USING ERRCODE = '22023';
    END IF;

    IF v_status NOT IN ('pending', 'recovered', 'delivered') THEN
      RAISE EXCEPTION 'INVALID_STATUS: status debe ser pending, recovered o delivered.'
        USING ERRCODE = '22023';
    END IF;

    IF v_photo_path IS NOT NULL THEN
      v_expected_prefix := v_uid::text || '/' || p_id::text || '/';
      IF pg_catalog.strpos(v_photo_path, v_expected_prefix) <> 1
         OR pg_catalog.strpos(v_photo_path, '..') > 0
         OR pg_catalog.char_length(v_photo_path) <= pg_catalog.char_length(v_expected_prefix) THEN
        RAISE EXCEPTION 'INVALID_PHOTO_PATH: photo_path debe cumplir {owner_id}/{publication_id}/{archivo}.'
          USING ERRCODE = '22023';
      END IF;
    END IF;
  END IF;

  -- 5.7 Rama A: La publicación aún no existe en public.publications.
  IF NOT v_row_exists THEN
    IF v_op = 'upsert' AND p_expected_server_revision > 0 THEN
      RETURN QUERY
      SELECT
        'conflict_missing'::text,
        NULL::bigint,
        NULL::bigint,
        NULL::timestamptz,
        NULL::text,
        pg_catalog.clock_timestamp();
      RETURN;
    END IF;

    IF v_op = 'delete' AND p_expected_server_revision > 0 THEN
      RETURN QUERY
      SELECT
        'already_deleted'::text,
        NULL::bigint,
        NULL::bigint,
        NULL::timestamptz,
        NULL::text,
        pg_catalog.clock_timestamp();
      RETURN;
    END IF;

    IF v_op = 'upsert' THEN
      INSERT INTO public.publications (
        id,
        owner_id,
        owner_name,
        kind,
        name,
        description,
        category,
        location,
        event_date,
        resolved_at,
        status,
        photo_path,
        deleted_at,
        server_revision,
        last_mutation_id
      )
      VALUES (
        p_id,
        v_uid,
        v_owner_name,
        v_kind,
        v_name,
        v_description,
        v_category,
        v_location,
        p_event_date,
        p_resolved_at,
        v_status,
        v_photo_path,
        NULL,
        1,
        p_mutation_id
      )
      ON CONFLICT (id) DO NOTHING
      RETURNING * INTO v_new;

      IF FOUND THEN
        INSERT INTO public.publication_mutation_log (
          owner_id,
          mutation_id,
          publication_id,
          operation,
          original_outcome,
          resulting_server_revision,
          resulting_deleted_at,
          previous_photo_path,
          client_issued_at,
          created_at
        )
        VALUES (
          v_uid,
          p_mutation_id,
          p_id,
          'upsert',
          'applied',
          v_new.server_revision,
          NULL,
          NULL,
          p_mutation_issued_at,
          v_wall_now
        );

        DELETE FROM public.publication_mutation_log AS pml
        WHERE (pml.owner_id, pml.mutation_id) IN (
          SELECT expired.owner_id, expired.mutation_id
          FROM public.publication_mutation_log AS expired
          WHERE expired.owner_id = v_uid
            AND expired.created_at < (v_wall_now - interval '30 days')
          ORDER BY expired.created_at ASC, expired.mutation_id ASC
          FOR UPDATE SKIP LOCKED
        );

        RETURN QUERY
        SELECT
          'applied'::text,
          v_new.server_revision,
          v_new.server_revision,
          NULL::timestamptz,
          NULL::text,
          pg_catalog.clock_timestamp();
        RETURN;
      END IF;
    ELSE
      -- v_op = 'delete' con p_expected_server_revision = 0 (tombstone-insert ante resultado remoto incierto).
      v_owner_name := COALESCE(NULLIF(pg_catalog.btrim(COALESCE(p_owner_name, '')), ''), 'Usuario registrado');
      v_kind := CASE
        WHEN pg_catalog.lower(pg_catalog.btrim(COALESCE(p_kind, ''))) IN ('lost', 'found')
          THEN pg_catalog.lower(pg_catalog.btrim(p_kind))
        ELSE 'lost'
      END;
      v_name := COALESCE(NULLIF(pg_catalog.btrim(COALESCE(p_name, '')), ''), '[Publicación eliminada]');
      v_description := COALESCE(NULLIF(pg_catalog.btrim(COALESCE(p_description, '')), ''), '[Eliminada antes de sincronización]');
      v_category := COALESCE(NULLIF(pg_catalog.btrim(COALESCE(p_category, '')), ''), 'General');
      v_location := COALESCE(NULLIF(pg_catalog.btrim(COALESCE(p_location, '')), ''), 'No especificada');
      v_event_date := COALESCE(p_event_date, v_wall_now);
      v_status := CASE
        WHEN pg_catalog.lower(pg_catalog.btrim(COALESCE(p_status, ''))) IN ('pending', 'recovered', 'delivered')
          THEN pg_catalog.lower(pg_catalog.btrim(p_status))
        ELSE 'pending'
      END;

      INSERT INTO public.publications (
        id,
        owner_id,
        owner_name,
        kind,
        name,
        description,
        category,
        location,
        event_date,
        resolved_at,
        status,
        photo_path,
        deleted_at,
        server_revision,
        last_mutation_id
      )
      VALUES (
        p_id,
        v_uid,
        v_owner_name,
        v_kind,
        v_name,
        v_description,
        v_category,
        v_location,
        v_event_date,
        p_resolved_at,
        v_status,
        NULL,
        v_wall_now,
        1,
        p_mutation_id
      )
      ON CONFLICT (id) DO NOTHING
      RETURNING * INTO v_new;

      IF FOUND THEN
        INSERT INTO public.publication_mutation_log (
          owner_id,
          mutation_id,
          publication_id,
          operation,
          original_outcome,
          resulting_server_revision,
          resulting_deleted_at,
          previous_photo_path,
          client_issued_at,
          created_at
        )
        VALUES (
          v_uid,
          p_mutation_id,
          p_id,
          'delete',
          'applied_tombstone',
          v_new.server_revision,
          v_new.deleted_at,
          NULL,
          p_mutation_issued_at,
          v_wall_now
        );

        DELETE FROM public.publication_mutation_log AS pml
        WHERE (pml.owner_id, pml.mutation_id) IN (
          SELECT expired.owner_id, expired.mutation_id
          FROM public.publication_mutation_log AS expired
          WHERE expired.owner_id = v_uid
            AND expired.created_at < (v_wall_now - interval '30 days')
          ORDER BY expired.created_at ASC, expired.mutation_id ASC
          FOR UPDATE SKIP LOCKED
        );

        RETURN QUERY
        SELECT
          'applied_tombstone'::text,
          v_new.server_revision,
          v_new.server_revision,
          v_new.deleted_at,
          NULL::text,
          pg_catalog.clock_timestamp();
        RETURN;
      END IF;
    END IF;

    -- Defensa en profundidad si un INSERT externo ganó la PK:
    -- relee con FOR UPDATE, verifica propiedad y continúa hacia la Rama B.
    SELECT pub.*
    INTO v_row
    FROM public.publications AS pub
    WHERE pub.id = p_id
    FOR UPDATE;

    v_row_exists := FOUND;

    IF NOT v_row_exists THEN
      RAISE EXCEPTION 'CONCURRENT_INSERT_READ_FAILED: no se pudo releer la fila tras colisión concurrente.'
        USING ERRCODE = '40001';
    END IF;

    IF v_row.owner_id <> v_uid THEN
      RAISE EXCEPTION 'FORBIDDEN_PUBLICATION_OWNER: la publicación pertenece a otro usuario.'
        USING ERRCODE = '42501';
    END IF;

    IF v_row.last_mutation_id IS NOT NULL AND v_row.last_mutation_id = p_mutation_id THEN
      RETURN QUERY
      SELECT
        CASE
          WHEN v_row.deleted_at IS NOT NULL THEN 'already_deleted'::text
          ELSE 'already_applied'::text
        END,
        v_row.server_revision,
        v_row.server_revision,
        v_row.deleted_at,
        NULL::text,
        pg_catalog.clock_timestamp();
      RETURN;
    END IF;
  END IF;

  -- 5.8 Rama B: La publicación ya existe y pertenece a v_uid (bloqueada con FOR UPDATE).
  IF v_row.deleted_at IS NOT NULL THEN
    IF v_op = 'delete' THEN
      RETURN QUERY
      SELECT
        'already_deleted'::text,
        NULL::bigint,
        v_row.server_revision,
        v_row.deleted_at,
        NULL::text,
        pg_catalog.clock_timestamp();
      RETURN;
    END IF;

    RETURN QUERY
    SELECT
      'conflict_deleted'::text,
      NULL::bigint,
      v_row.server_revision,
      v_row.deleted_at,
      NULL::text,
      pg_catalog.clock_timestamp();
    RETURN;
  END IF;

  v_version_matches := (p_expected_server_revision = v_row.server_revision)
    OR (
      v_op = 'delete'
      AND p_expected_server_revision = 0
      AND p_superseded_mutation_id IS NOT NULL
      AND v_row.last_mutation_id = p_superseded_mutation_id
    );

  IF NOT v_version_matches THEN
    RETURN QUERY
    SELECT
      'conflict_version'::text,
      NULL::bigint,
      v_row.server_revision,
      NULL::timestamptz,
      NULL::text,
      pg_catalog.clock_timestamp();
    RETURN;
  END IF;

  IF v_op = 'upsert' THEN
    v_prev_photo := CASE
      WHEN v_row.photo_path IS DISTINCT FROM v_photo_path THEN v_row.photo_path
      ELSE NULL
    END;

    UPDATE public.publications AS pub
    SET
      owner_name = v_owner_name,
      kind = v_kind,
      name = v_name,
      description = v_description,
      category = v_category,
      location = v_location,
      event_date = p_event_date,
      resolved_at = p_resolved_at,
      status = v_status,
      photo_path = v_photo_path,
      last_mutation_id = p_mutation_id
    WHERE pub.id = p_id
      AND pub.owner_id = v_uid
    RETURNING * INTO v_new;

    INSERT INTO public.publication_mutation_log (
      owner_id,
      mutation_id,
      publication_id,
      operation,
      original_outcome,
      resulting_server_revision,
      resulting_deleted_at,
      previous_photo_path,
      client_issued_at,
      created_at
    )
    VALUES (
      v_uid,
      p_mutation_id,
      p_id,
      'upsert',
      'applied',
      v_new.server_revision,
      NULL,
      v_prev_photo,
      p_mutation_issued_at,
      v_wall_now
    );

    DELETE FROM public.publication_mutation_log AS pml
    WHERE (pml.owner_id, pml.mutation_id) IN (
      SELECT expired.owner_id, expired.mutation_id
      FROM public.publication_mutation_log AS expired
      WHERE expired.owner_id = v_uid
        AND expired.created_at < (v_wall_now - interval '30 days')
      ORDER BY expired.created_at ASC, expired.mutation_id ASC
      FOR UPDATE SKIP LOCKED
    );

    RETURN QUERY
    SELECT
      'applied'::text,
      v_new.server_revision,
      v_new.server_revision,
      NULL::timestamptz,
      v_prev_photo,
      pg_catalog.clock_timestamp();
    RETURN;
  END IF;

  -- v_op = 'delete' sobre fila activa: transición a tombstone terminal conservando campos válidos de 001.
  v_prev_photo := v_row.photo_path;

  UPDATE public.publications AS pub
  SET
    deleted_at = v_wall_now,
    photo_path = NULL,
    last_mutation_id = p_mutation_id
  WHERE pub.id = p_id
    AND pub.owner_id = v_uid
  RETURNING * INTO v_new;

  INSERT INTO public.publication_mutation_log (
    owner_id,
    mutation_id,
    publication_id,
    operation,
    original_outcome,
    resulting_server_revision,
    resulting_deleted_at,
    previous_photo_path,
    client_issued_at,
    created_at
  )
  VALUES (
    v_uid,
    p_mutation_id,
    p_id,
    'delete',
    'applied_tombstone',
    v_new.server_revision,
    v_new.deleted_at,
    v_prev_photo,
    p_mutation_issued_at,
    v_wall_now
  );

  DELETE FROM public.publication_mutation_log AS pml
  WHERE (pml.owner_id, pml.mutation_id) IN (
    SELECT expired.owner_id, expired.mutation_id
    FROM public.publication_mutation_log AS expired
    WHERE expired.owner_id = v_uid
      AND expired.created_at < (v_wall_now - interval '30 days')
    ORDER BY expired.created_at ASC, expired.mutation_id ASC
    FOR UPDATE SKIP LOCKED
  );

  RETURN QUERY
  SELECT
    'applied_tombstone'::text,
    v_new.server_revision,
    v_new.server_revision,
    v_new.deleted_at,
    v_prev_photo,
    pg_catalog.clock_timestamp();
  RETURN;
END;
$$;

ALTER FUNCTION public.sync_publication_mutation(
  uuid, text, bigint, uuid, timestamptz, uuid,
  text, text, text, text, text, text, timestamptz, timestamptz, text, text
) OWNER TO postgres;

REVOKE ALL ON FUNCTION public.sync_publication_mutation(
  uuid, text, bigint, uuid, timestamptz, uuid,
  text, text, text, text, text, text, timestamptz, timestamptz, text, text
) FROM PUBLIC;

REVOKE ALL ON FUNCTION public.sync_publication_mutation(
  uuid, text, bigint, uuid, timestamptz, uuid,
  text, text, text, text, text, text, timestamptz, timestamptz, text, text
) FROM anon;

REVOKE ALL ON FUNCTION public.sync_publication_mutation(
  uuid, text, bigint, uuid, timestamptz, uuid,
  text, text, text, text, text, text, timestamptz, timestamptz, text, text
) FROM service_role;

GRANT EXECUTE ON FUNCTION public.sync_publication_mutation(
  uuid, text, bigint, uuid, timestamptz, uuid,
  text, text, text, text, text, text, timestamptz, timestamptz, text, text
) TO authenticated;

COMMIT;

-- ============================================================================
-- GUÍA DE VERIFICACIÓN POST-DESPLIEGUE (NO SE EJECUTA AUTOMÁTICAMENTE)
-- Ejecutar únicamente tras autorización expresa y despliegue de 005, dentro de
-- transacciones de prueba con ROLLBACK para no persistir datos sintéticos:
--
-- 1. Auditoría de privilegios efectivos (has_table_privilege):
--    - service_role:
--      * public.publication_mutation_log -> SELECT=false, INSERT=false, UPDATE=false, DELETE=false, TRUNCATE=false
--      * public.publications             -> SELECT=true,  INSERT=false, UPDATE=false, DELETE=false, TRUNCATE=false
--      * public.profiles                 -> SELECT=true,  INSERT=false, UPDATE=false, DELETE=false, TRUNCATE=false
--    - authenticated:
--      * public.publication_mutation_log -> todos false
--      * public.publications             -> solo SELECT=true
--      * public.profiles                 -> solo SELECT=true, INSERT=true, UPDATE=true (DELETE=false, TRUNCATE=false)
--
-- 2. Pruebas negativas de TRUNCATE directo y TRUNCATE ... CASCADE con service_role y postgres:
--    - SET LOCAL ROLE service_role; TRUNCATE TABLE public.publications;               -> 42501 permission denied
--    - SET LOCAL ROLE service_role; TRUNCATE TABLE public.publications CASCADE;       -> 42501 permission denied
--    - SET LOCAL ROLE service_role; TRUNCATE TABLE public.profiles;                   -> 42501 permission denied
--    - SET LOCAL ROLE service_role; TRUNCATE TABLE public.profiles CASCADE;           -> 42501 permission denied
--    - SET LOCAL ROLE service_role; TRUNCATE TABLE public.publication_mutation_log;   -> 42501 permission denied
--    - Como postgres: TRUNCATE TABLE public.profiles CASCADE / public.publications;   -> P0001 TRUNCATE_FORBIDDEN_SYNC_GUARD
--
-- 3. Pruebas de tombstones, historial y cascada legítima (dentro de BEGIN ... ROLLBACK):
--    - sync_publication_mutation(upsert -> delete): conserva fila física con deleted_at IS NOT NULL,
--      photo_path IS NULL, server_revision incrementada y registro en publication_mutation_log.
--    - DELETE FROM public.publications / DELETE FROM public.profiles con auth.users existente:
--      rechazado con PHYSICAL_DELETE_FORBIDDEN_USE_TOMBSTONE / PROFILE_DELETE_FORBIDDEN_WHILE_AUTH_USER_EXISTS
--      (0 publicaciones ni entradas de historial perdidas).
--    - DELETE FROM auth.users WHERE id = <test_uid>: cascada limpia sobre profiles, publications y
--      publication_mutation_log sin activar los triggers BEFORE TRUNCATE ni bloquear la baja de cuenta.
-- ============================================================================
