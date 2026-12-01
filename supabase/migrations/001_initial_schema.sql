-- App 04 (lost_found_oauth_fcm_app) - Fase 4A
-- Migración 001: Esquema inicial PostgreSQL compatible con Supabase Auth y SQLite Offline-First.
-- No ejecutar automáticamente sin revisión y autorización expresa.
--
-- Reglas de compatibilidad y sincronización (H-04, H-06):
-- 1. Los perfiles locales de desarrollo ('local_dev', IDs 'dev-...') son exclusivamente locales
--    en SQLite y NUNCA deben enviarse a PostgreSQL.
-- 2. Antes de sincronizar publicaciones, hilos o mensajes hacia Supabase, el cliente debe
--    garantizar el upsert del perfil autenticado en public.profiles(id = auth.uid()).

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- Función auxiliar para mantener updated_at en UTC (H-05: search_path fijo).
CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;

-- 1. Perfiles de usuario vinculados a Supabase Auth (auth.users).
CREATE TABLE IF NOT EXISTS public.profiles (
  id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  name text NOT NULL CHECK (char_length(trim(name)) > 0),
  email text NOT NULL,
  photo_url text,
  auth_source text NOT NULL DEFAULT 'google_oauth'
    CHECK (auth_source = 'google_oauth'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

DROP TRIGGER IF EXISTS trg_profiles_updated_at ON public.profiles;
CREATE TRIGGER trg_profiles_updated_at
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 2. Publicaciones de objetos perdidos y encontrados.
-- H-04: Se omite owner_email en la tabla pública para evitar exposición de correos personales;
-- el contacto entre usuarios se realiza mediante conversaciones privadas (threads).
CREATE TABLE IF NOT EXISTS public.publications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  owner_name text NOT NULL DEFAULT 'Usuario registrado',
  kind text NOT NULL CHECK (kind IN ('lost', 'found')),
  name text NOT NULL CHECK (char_length(trim(name)) > 0),
  description text NOT NULL CHECK (char_length(trim(description)) > 0),
  category text NOT NULL CHECK (char_length(trim(category)) > 0),
  location text NOT NULL CHECK (char_length(trim(location)) > 0),
  event_date timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  resolved_at timestamptz,
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'recovered', 'delivered')),
  photo_path text,
  deleted_at timestamptz
);

CREATE INDEX IF NOT EXISTS idx_publications_status_created_at
  ON public.publications (status, created_at DESC)
  WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_publications_owner_id
  ON public.publications (owner_id, updated_at DESC);

CREATE INDEX IF NOT EXISTS idx_publications_updated_at
  ON public.publications (updated_at DESC);

DROP TRIGGER IF EXISTS trg_publications_updated_at ON public.publications;
CREATE TRIGGER trg_publications_updated_at
  BEFORE UPDATE ON public.publications
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 3. Conversaciones privadas 1:1 asociadas a una publicación.
CREATE TABLE IF NOT EXISTS public.threads (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  publication_id uuid NOT NULL REFERENCES public.publications(id) ON DELETE CASCADE,
  publication_name text NOT NULL,
  owner_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  owner_name text NOT NULL,
  requester_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  requester_name text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  last_message_preview text NOT NULL DEFAULT '',
  CONSTRAINT threads_distinct_participants CHECK (owner_id <> requester_id),
  CONSTRAINT threads_unique_pub_requester UNIQUE (publication_id, requester_id)
);

CREATE INDEX IF NOT EXISTS idx_threads_owner_updated_at
  ON public.threads (owner_id, updated_at DESC);

CREATE INDEX IF NOT EXISTS idx_threads_requester_updated_at
  ON public.threads (requester_id, updated_at DESC);

DROP TRIGGER IF EXISTS trg_threads_updated_at ON public.threads;
CREATE TRIGGER trg_threads_updated_at
  BEFORE UPDATE ON public.threads
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 4. Mensajes privados dentro de una conversación.
CREATE TABLE IF NOT EXISTS public.thread_messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  thread_id uuid NOT NULL REFERENCES public.threads(id) ON DELETE CASCADE,
  sender_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  sender_name text NOT NULL,
  content text NOT NULL CHECK (char_length(trim(content)) > 0),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_thread_messages_thread_created_at
  ON public.thread_messages (thread_id, created_at ASC);

CREATE INDEX IF NOT EXISTS idx_thread_messages_sender_id
  ON public.thread_messages (sender_id);

-- 5. Eventos de notificación (coincidencias, mensajes y cambios de estado) con deduplicación.
CREATE TABLE IF NOT EXISTS public.notification_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  recipient_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  kind text NOT NULL CHECK (kind IN ('match', 'message', 'status')),
  title text NOT NULL,
  body text NOT NULL,
  target_route text NOT NULL,
  dedup_key text NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now(),
  read boolean NOT NULL DEFAULT false,
  read_at timestamptz
);

CREATE INDEX IF NOT EXISTS idx_notification_events_recipient_created_at
  ON public.notification_events (recipient_id, created_at DESC);

COMMIT;
