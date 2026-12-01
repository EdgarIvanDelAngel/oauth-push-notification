-- App 04 (lost_found_oauth_fcm_app) - Fase 4A
-- Migración 002: Políticas Row Level Security (RLS) e integridad de propietarios.
-- No ejecutar automáticamente sin revisión y autorización expresa.

BEGIN;

-- Habilitar RLS en todas las tablas de dominio.
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.publications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.threads ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.thread_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.notification_events ENABLE ROW LEVEL SECURITY;

-- ============================================================================
-- 1. PROFILES
-- ============================================================================
DROP POLICY IF EXISTS "profiles_select_own" ON public.profiles;
CREATE POLICY "profiles_select_own"
  ON public.profiles
  FOR SELECT
  TO authenticated
  USING (id = auth.uid());

DROP POLICY IF EXISTS "profiles_insert_own" ON public.profiles;
CREATE POLICY "profiles_insert_own"
  ON public.profiles
  FOR INSERT
  TO authenticated
  WITH CHECK (id = auth.uid());

DROP POLICY IF EXISTS "profiles_update_own" ON public.profiles;
CREATE POLICY "profiles_update_own"
  ON public.profiles
  FOR UPDATE
  TO authenticated
  USING (id = auth.uid())
  WITH CHECK (id = auth.uid());

-- ============================================================================
-- 2. PUBLICATIONS
-- ============================================================================
-- Lectura pública de publicaciones visibles (no eliminadas lógicamente);
-- el propietario también puede consultar sus registros con deleted_at para sincronización.
DROP POLICY IF EXISTS "publications_select_visible" ON public.publications;
CREATE POLICY "publications_select_visible"
  ON public.publications
  FOR SELECT
  TO anon, authenticated
  USING (deleted_at IS NULL OR owner_id = auth.uid());

DROP POLICY IF EXISTS "publications_insert_owner" ON public.publications;
CREATE POLICY "publications_insert_owner"
  ON public.publications
  FOR INSERT
  TO authenticated
  WITH CHECK (owner_id = auth.uid());

DROP POLICY IF EXISTS "publications_update_owner" ON public.publications;
CREATE POLICY "publications_update_owner"
  ON public.publications
  FOR UPDATE
  TO authenticated
  USING (owner_id = auth.uid())
  WITH CHECK (owner_id = auth.uid());

DROP POLICY IF EXISTS "publications_delete_owner" ON public.publications;
CREATE POLICY "publications_delete_owner"
  ON public.publications
  FOR DELETE
  TO authenticated
  USING (owner_id = auth.uid());

-- ============================================================================
-- 3. THREADS
-- ============================================================================
-- Protección adicional para evitar que un participante altere columnas inmutables del hilo.
CREATE OR REPLACE FUNCTION public.protect_thread_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.publication_id IS DISTINCT FROM OLD.publication_id
     OR NEW.owner_id IS DISTINCT FROM OLD.owner_id
     OR NEW.requester_id IS DISTINCT FROM OLD.requester_id THEN
    RAISE EXCEPTION 'No está permitido modificar publication_id, owner_id ni requester_id de una conversación.';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_threads_immutable_columns ON public.threads;
CREATE TRIGGER trg_threads_immutable_columns
  BEFORE UPDATE ON public.threads
  FOR EACH ROW
  EXECUTE FUNCTION public.protect_thread_immutable_columns();

DROP POLICY IF EXISTS "threads_select_participants" ON public.threads;
CREATE POLICY "threads_select_participants"
  ON public.threads
  FOR SELECT
  TO authenticated
  USING (owner_id = auth.uid() OR requester_id = auth.uid());

DROP POLICY IF EXISTS "threads_insert_requester" ON public.threads;
CREATE POLICY "threads_insert_requester"
  ON public.threads
  FOR INSERT
  TO authenticated
  WITH CHECK (
    requester_id = auth.uid()
    AND owner_id <> auth.uid()
    AND EXISTS (
      SELECT 1
      FROM public.publications p
      WHERE p.id = threads.publication_id
        AND p.owner_id = threads.owner_id
        AND p.deleted_at IS NULL
    )
  );

DROP POLICY IF EXISTS "threads_update_participants" ON public.threads;
CREATE POLICY "threads_update_participants"
  ON public.threads
  FOR UPDATE
  TO authenticated
  USING (owner_id = auth.uid() OR requester_id = auth.uid())
  WITH CHECK (owner_id = auth.uid() OR requester_id = auth.uid());

-- ============================================================================
-- 4. THREAD_MESSAGES
-- ============================================================================
DROP POLICY IF EXISTS "thread_messages_select_participants" ON public.thread_messages;
CREATE POLICY "thread_messages_select_participants"
  ON public.thread_messages
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.threads t
      WHERE t.id = thread_messages.thread_id
        AND (t.owner_id = auth.uid() OR t.requester_id = auth.uid())
    )
  );

DROP POLICY IF EXISTS "thread_messages_insert_participant" ON public.thread_messages;
CREATE POLICY "thread_messages_insert_participant"
  ON public.thread_messages
  FOR INSERT
  TO authenticated
  WITH CHECK (
    sender_id = auth.uid()
    AND EXISTS (
      SELECT 1
      FROM public.threads t
      WHERE t.id = thread_messages.thread_id
        AND (t.owner_id = auth.uid() OR t.requester_id = auth.uid())
    )
  );

-- ============================================================================
-- 5. NOTIFICATION_EVENTS
-- ============================================================================
-- La inserción remota queda reservada al backend/service_role para evitar suplantación.
-- H-03: Solo se permite modificar read y read_at; el resto de columnas son inmutables.
CREATE OR REPLACE FUNCTION public.protect_notification_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.recipient_id IS DISTINCT FROM OLD.recipient_id
     OR NEW.kind IS DISTINCT FROM OLD.kind
     OR NEW.title IS DISTINCT FROM OLD.title
     OR NEW.body IS DISTINCT FROM OLD.body
     OR NEW.target_route IS DISTINCT FROM OLD.target_route
     OR NEW.dedup_key IS DISTINCT FROM OLD.dedup_key
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'Solo se permite actualizar el estado de lectura de la notificación.';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_notification_events_immutable_columns ON public.notification_events;
CREATE TRIGGER trg_notification_events_immutable_columns
  BEFORE UPDATE ON public.notification_events
  FOR EACH ROW
  EXECUTE FUNCTION public.protect_notification_immutable_columns();

DROP POLICY IF EXISTS "notification_events_select_own" ON public.notification_events;
CREATE POLICY "notification_events_select_own"
  ON public.notification_events
  FOR SELECT
  TO authenticated
  USING (recipient_id = auth.uid());

DROP POLICY IF EXISTS "notification_events_update_read_own" ON public.notification_events;
CREATE POLICY "notification_events_update_read_own"
  ON public.notification_events
  FOR UPDATE
  TO authenticated
  USING (recipient_id = auth.uid())
  WITH CHECK (recipient_id = auth.uid());

COMMIT;
