-- App 04 (lost_found_oauth_fcm_app) - Fase 4B (Etapa 1 - Revisión)
-- Migración 004: Registro multidispositivo FCM (public.user_fcm_devices), RLS, privilegios y RPC segura.
-- Requiere que public.set_updated_at() exista (creada en 001_initial_schema.sql).
-- No altera las cinco tablas de la Fase 4A.
-- No ejecutar automáticamente sin revisión y autorización expresa.

BEGIN;

-- 1. Tabla de dispositivos FCM por usuario autenticado.
CREATE TABLE IF NOT EXISTS public.user_fcm_devices (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  fcm_token text NOT NULL CHECK (char_length(trim(fcm_token)) > 0),
  platform text NOT NULL DEFAULT 'unknown'
    CHECK (platform IN ('android', 'ios', 'web', 'unknown')),
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT user_fcm_devices_token_unique UNIQUE (fcm_token)
);

CREATE INDEX IF NOT EXISTS idx_user_fcm_devices_user_active
  ON public.user_fcm_devices (user_id, is_active, updated_at DESC);

DROP TRIGGER IF EXISTS trg_user_fcm_devices_updated_at ON public.user_fcm_devices;
CREATE TRIGGER trg_user_fcm_devices_updated_at
  BEFORE UPDATE ON public.user_fcm_devices
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- 2. Privilegios explícitos de tabla (sin acceso para anon; authenticated sujeto a RLS).
REVOKE ALL ON TABLE public.user_fcm_devices FROM PUBLIC;
REVOKE ALL ON TABLE public.user_fcm_devices FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.user_fcm_devices TO authenticated;
GRANT ALL ON TABLE public.user_fcm_devices TO service_role;

-- 3. Seguridad RLS: cada usuario autenticado gestiona exclusivamente sus propios dispositivos.
ALTER TABLE public.user_fcm_devices ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "user_fcm_devices_select_own" ON public.user_fcm_devices;
CREATE POLICY "user_fcm_devices_select_own"
  ON public.user_fcm_devices
  FOR SELECT
  TO authenticated
  USING (user_id = auth.uid());

DROP POLICY IF EXISTS "user_fcm_devices_insert_own" ON public.user_fcm_devices;
CREATE POLICY "user_fcm_devices_insert_own"
  ON public.user_fcm_devices
  FOR INSERT
  TO authenticated
  WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "user_fcm_devices_update_own" ON public.user_fcm_devices;
CREATE POLICY "user_fcm_devices_update_own"
  ON public.user_fcm_devices
  FOR UPDATE
  TO authenticated
  USING (user_id = auth.uid())
  WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "user_fcm_devices_delete_own" ON public.user_fcm_devices;
CREATE POLICY "user_fcm_devices_delete_own"
  ON public.user_fcm_devices
  FOR DELETE
  TO authenticated
  USING (user_id = auth.uid());

-- 4. RPC controlada para registrar/renovar/reasignar token FCM en un dispositivo:
-- - Usa SECURITY DEFINER con SET search_path = '' únicamente para permitir la reasignación
--   controlada de un fcm_token cuando cambia la cuenta autenticada en el mismo dispositivo.
-- - Supuesto y riesgo de diseño: la posesión del fcm_token es la condición utilizada para
--   permitir su reasignación; conocer un token ajeno permitiría reclamarlo, por lo que
--   los tokens FCM nunca deben exponerse en logs, errores ni consultas públicas.
-- - Solo modifica la fila del token nuevo recibido y desactiva p_previous_fcm_token
--   únicamente cuando pertenece al usuario autenticado (auth.uid()).
CREATE OR REPLACE FUNCTION public.register_fcm_device(
  p_fcm_token text,
  p_platform text DEFAULT 'unknown',
  p_previous_fcm_token text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid;
  v_token text;
  v_prev_token text;
  v_platform text;
  v_device_id uuid;
BEGIN
  v_uid := auth.uid();
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Autenticación requerida para registrar un dispositivo FCM.';
  END IF;

  v_token := pg_catalog.btrim(COALESCE(p_fcm_token, ''));
  IF pg_catalog.char_length(v_token) = 0 THEN
    RAISE EXCEPTION 'El token FCM no puede estar vacío.';
  END IF;

  v_platform := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_platform, 'unknown')));
  IF v_platform NOT IN ('android', 'ios', 'web', 'unknown') THEN
    v_platform := 'unknown';
  END IF;

  v_prev_token := pg_catalog.btrim(COALESCE(p_previous_fcm_token, ''));
  IF pg_catalog.char_length(v_prev_token) > 0 AND v_prev_token <> v_token THEN
    UPDATE public.user_fcm_devices
    SET is_active = false,
        updated_at = pg_catalog.now()
    WHERE fcm_token = v_prev_token
      AND user_id = v_uid
      AND is_active = true;
  END IF;

  INSERT INTO public.user_fcm_devices (
    user_id,
    fcm_token,
    platform,
    is_active,
    last_seen_at
  )
  VALUES (
    v_uid,
    v_token,
    v_platform,
    true,
    pg_catalog.now()
  )
  ON CONFLICT (fcm_token) DO UPDATE
  SET
    user_id = EXCLUDED.user_id,
    platform = EXCLUDED.platform,
    is_active = true,
    last_seen_at = pg_catalog.now(),
    updated_at = pg_catalog.now()
  RETURNING id INTO v_device_id;

  RETURN v_device_id;
END;
$$;

REVOKE ALL ON FUNCTION public.register_fcm_device(text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.register_fcm_device(text, text, text) FROM anon;
GRANT EXECUTE ON FUNCTION public.register_fcm_device(text, text, text) TO authenticated;

COMMIT;
