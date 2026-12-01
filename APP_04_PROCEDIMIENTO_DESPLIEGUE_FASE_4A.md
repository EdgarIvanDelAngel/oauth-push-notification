# App 04 — Procedimiento de Despliegue Controlado en Supabase (Fase 4A)

**Proyecto Flutter:** `lost_found_oauth_fcm_app`  
**Proyecto Supabase destino:** `lost-found-app`  
**Referencia Supabase:** `oowlnllociimusravqfy`  
**Fecha:** 2026-11-30  

> **Importante:** Este documento define el procedimiento para ejecutar las migraciones cuando el usuario lo autorice. **No** ejecuta SQL ni modifica el proyecto remoto por sí mismo.

---

## 1. Inspección local confirmada

- Existen únicamente los **3** scripts SQL aprobados en `supabase/migrations/`:
  1. `supabase/migrations/001_initial_schema.sql`
  2. `supabase/migrations/002_rls_policies.sql`
  3. `supabase/migrations/003_storage_policies.sql`
- **Alcance de Fase 4A:** **5 tablas públicas** (`profiles`, `publications`, `threads`, `thread_messages`, `notification_events`). *(La tabla `user_fcm_devices` corresponde a la Fase 4B).*

---

## A. Precondiciones y detección de conflictos

1. **Identificación del proyecto:** confirmar en Supabase Dashboard que la URL corresponde a `oowlnllociimusravqfy` y el nombre del proyecto es `lost-found-app`.
2. **Aislamiento:** verificar que no se está conectado a otro proyecto de Supabase ni modificando otras aplicaciones del workspace.
3. **Permisos:** operar con rol administrador en **Supabase SQL Editor** (`postgres` con privilegios sobre `public` y `storage`).
4. **Respaldo previo:** verificar en **Database → Backups** un respaldo o punto de recuperación antes de ejecutar DDL.
5. **Comprobación amplia de objetos preexistentes (solo lectura):** ejecutar antes de iniciar:

```sql
-- 1. Tablas y columnas existentes en public
SELECT t.tablename, c.column_name, c.data_type
FROM pg_tables t
LEFT JOIN information_schema.columns c
  ON c.table_schema = t.schemaname AND c.table_name = t.tablename
WHERE t.schemaname = 'public'
  AND t.tablename IN ('profiles', 'publications', 'threads', 'thread_messages', 'notification_events')
ORDER BY t.tablename, c.ordinal_position;

-- 2. Funciones (firmas y lenguaje) y triggers sobre las 5 tablas
SELECT
  p.proname,
  pg_get_function_identity_arguments(p.oid) AS firma_args,
  l.lanname AS lenguaje,
  p.prosecdef AS is_security_definer,
  p.proconfig
FROM pg_proc p
JOIN pg_language l ON l.oid = p.prolang
WHERE p.pronamespace = 'public'::regnamespace
  AND p.proname IN ('set_updated_at', 'protect_thread_immutable_columns', 'protect_notification_immutable_columns')
ORDER BY p.proname, firma_args;

SELECT event_object_table AS tabla, trigger_name, action_timing, event_manipulation, action_orientation, action_statement
FROM information_schema.triggers
WHERE trigger_schema = 'public'
  AND (
    event_object_table IN ('profiles', 'publications', 'threads', 'thread_messages', 'notification_events')
    OR trigger_name IN (
      'trg_profiles_updated_at', 'trg_publications_updated_at', 'trg_threads_updated_at',
      'trg_threads_immutable_columns', 'trg_notification_events_immutable_columns'
    )
  )
ORDER BY event_object_table, trigger_name;

-- 3. Políticas RLS preexistentes en public
SELECT tablename, policyname, permissive, cmd, roles, qual, with_check
FROM pg_policies
WHERE schemaname = 'public'
  AND tablename IN ('profiles', 'publications', 'threads', 'thread_messages', 'notification_events')
ORDER BY tablename, policyname;

-- 4. Bucket y TODAS las políticas existentes en storage.objects (H-11)
SELECT id, name, public, file_size_limit, allowed_mime_types
FROM storage.buckets
WHERE id = 'publication-photos';

SELECT policyname, permissive, cmd, roles, qual, with_check
FROM pg_policies
WHERE schemaname = 'storage'
  AND tablename = 'objects'
ORDER BY policyname;
```

### Criterio de clasificación de objetos preexistentes
- **Compatibles (permiten continuar):** entorno limpio (`0` filas en `public`) o reejecución idempotente de Fase 4A; políticas en `storage.objects` de otros buckets cuya revisión manual demuestre aislamiento respecto a `publication-photos`.
- **Bloqueantes (detener despliegue):** tablas homónimas con esquema incompatible (p. ej. `id text` o `owner_email`), sobrecargas de funciones, triggers duplicados/mal asociados, o políticas en `storage.objects` que afecten o puedan ampliar acceso a `publication-photos`.

---

## B. Ejecución secuencial en Supabase SQL Editor

> **Regla:** Ejecutar cada archivo por separado, en orden estricto. **No** combinar las tres migraciones en una sola ejecución.

1. Ejecutar `supabase/migrations/001_initial_schema.sql` y confirmar resultado `Success`.
2. Ejecutar `supabase/migrations/002_rls_policies.sql` y confirmar resultado `Success`.
3. Ejecutar `supabase/migrations/003_storage_policies.sql` y confirmar resultado `Success`.

---

## C. Validaciones posteriores (consultas SQL de solo lectura)

### C.0 Resumen comparativo de cantidades, propiedades y desviaciones
```sql
WITH expected_triggers(tabla, trigger_name, action_timing, event_manipulation, action_orientation, fn_suffix) AS (
  VALUES
    ('profiles', 'trg_profiles_updated_at', 'BEFORE', 'UPDATE', 'ROW', 'EXECUTE FUNCTION set_updated_at()'),
    ('publications', 'trg_publications_updated_at', 'BEFORE', 'UPDATE', 'ROW', 'EXECUTE FUNCTION set_updated_at()'),
    ('threads', 'trg_threads_updated_at', 'BEFORE', 'UPDATE', 'ROW', 'EXECUTE FUNCTION set_updated_at()'),
    ('threads', 'trg_threads_immutable_columns', 'BEFORE', 'UPDATE', 'ROW', 'EXECUTE FUNCTION protect_thread_immutable_columns()'),
    ('notification_events', 'trg_notification_events_immutable_columns', 'BEFORE', 'UPDATE', 'ROW', 'EXECUTE FUNCTION protect_notification_immutable_columns()')
),
actual_triggers AS (
  SELECT
    event_object_table AS tabla,
    trigger_name,
    action_timing,
    event_manipulation,
    action_orientation,
    replace(action_statement, 'public.', '') AS fn_norm
  FROM information_schema.triggers
  WHERE trigger_schema = 'public'
    AND event_object_table IN ('profiles', 'publications', 'threads', 'thread_messages', 'notification_events')
),
expected_policies(tablename, policyname, permissive, cmd, roles, has_using, has_with_check) AS (
  VALUES
    ('profiles', 'profiles_select_own', 'PERMISSIVE', 'SELECT', ARRAY['authenticated'], true, false),
    ('profiles', 'profiles_insert_own', 'PERMISSIVE', 'INSERT', ARRAY['authenticated'], false, true),
    ('profiles', 'profiles_update_own', 'PERMISSIVE', 'UPDATE', ARRAY['authenticated'], true, true),
    ('publications', 'publications_select_visible', 'PERMISSIVE', 'SELECT', ARRAY['anon', 'authenticated'], true, false),
    ('publications', 'publications_insert_owner', 'PERMISSIVE', 'INSERT', ARRAY['authenticated'], false, true),
    ('publications', 'publications_update_owner', 'PERMISSIVE', 'UPDATE', ARRAY['authenticated'], true, true),
    ('publications', 'publications_delete_owner', 'PERMISSIVE', 'DELETE', ARRAY['authenticated'], true, false),
    ('threads', 'threads_select_participants', 'PERMISSIVE', 'SELECT', ARRAY['authenticated'], true, false),
    ('threads', 'threads_insert_requester', 'PERMISSIVE', 'INSERT', ARRAY['authenticated'], false, true),
    ('threads', 'threads_update_participants', 'PERMISSIVE', 'UPDATE', ARRAY['authenticated'], true, true),
    ('thread_messages', 'thread_messages_select_participants', 'PERMISSIVE', 'SELECT', ARRAY['authenticated'], true, false),
    ('thread_messages', 'thread_messages_insert_participant', 'PERMISSIVE', 'INSERT', ARRAY['authenticated'], false, true),
    ('notification_events', 'notification_events_select_own', 'PERMISSIVE', 'SELECT', ARRAY['authenticated'], true, false),
    ('notification_events', 'notification_events_update_read_own', 'PERMISSIVE', 'UPDATE', ARRAY['authenticated'], true, true)
),
actual_policies AS (
  SELECT tablename, policyname, permissive, cmd, roles::text[] AS roles, qual, with_check
  FROM pg_policies
  WHERE schemaname = 'public'
    AND tablename IN ('profiles', 'publications', 'threads', 'thread_messages', 'notification_events')
)
SELECT 'tablas_publicas_fase_4a' AS item, 5 AS esperado,
  (SELECT count(*) FROM pg_tables
   WHERE schemaname = 'public'
     AND tablename IN ('profiles', 'publications', 'threads', 'thread_messages', 'notification_events')) AS actual
UNION ALL
SELECT 'tablas_con_rls_habilitado', 5,
  (SELECT count(*) FROM pg_tables
   WHERE schemaname = 'public'
     AND rowsecurity = true
     AND tablename IN ('profiles', 'publications', 'threads', 'thread_messages', 'notification_events'))
UNION ALL
SELECT 'columna_owner_email_en_publications', 0,
  (SELECT count(*) FROM information_schema.columns
   WHERE table_schema = 'public' AND table_name = 'publications' AND column_name = 'owner_email')
UNION ALL
SELECT 'funciones_plpgsql_invoker_search_path', 3,
  (SELECT count(*) FROM pg_proc p
   JOIN pg_language l ON l.oid = p.prolang
   WHERE p.pronamespace = 'public'::regnamespace
     AND l.lanname = 'plpgsql'
     AND p.prosecdef = false
     AND p.proconfig @> ARRAY['search_path=public']
     AND pg_get_function_identity_arguments(p.oid) = ''
     AND p.proname IN ('set_updated_at', 'protect_thread_immutable_columns', 'protect_notification_immutable_columns'))
UNION ALL
SELECT 'sobrecargas_inesperadas_funciones', 0,
  (SELECT count(*) FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname IN ('set_updated_at', 'protect_thread_immutable_columns', 'protect_notification_immutable_columns')
     AND pg_get_function_identity_arguments(p.oid) <> '')
UNION ALL
-- H-10 + H-13: Asociación exacta tabla, nombre, timing, evento, nivel ROW y función objetivo
SELECT 'triggers_asociacion_y_funcion_exacta', 5,
  (SELECT count(*) FROM expected_triggers e
   JOIN actual_triggers a
     ON a.tabla = e.tabla AND a.trigger_name = e.trigger_name
    AND a.action_timing = e.action_timing AND a.event_manipulation = e.event_manipulation
    AND a.action_orientation = e.action_orientation AND a.fn_norm = e.fn_suffix)
UNION ALL
SELECT 'triggers_faltantes_o_funcion_incorrecta', 0,
  (SELECT count(*) FROM expected_triggers e
   LEFT JOIN actual_triggers a
     ON a.tabla = e.tabla AND a.trigger_name = e.trigger_name
    AND a.action_timing = e.action_timing AND a.event_manipulation = e.event_manipulation
    AND a.action_orientation = e.action_orientation AND a.fn_norm = e.fn_suffix
   WHERE a.trigger_name IS NULL)
UNION ALL
SELECT 'triggers_adicionales_o_duplicados', 0,
  (SELECT count(*) FROM actual_triggers a
   LEFT JOIN expected_triggers e
     ON e.tabla = a.tabla AND e.trigger_name = a.trigger_name
    AND e.action_timing = a.action_timing AND e.event_manipulation = a.event_manipulation
    AND e.action_orientation = a.action_orientation AND e.fn_norm = a.fn_suffix
   WHERE e.trigger_name IS NULL)
UNION ALL
-- H-12 + H-15: Comparación estructural completa con normalización ordenada de roles
SELECT 'politicas_rls_estructura_exacta', 14,
  (SELECT count(*) FROM expected_policies e
   JOIN actual_policies a
     ON a.tablename = e.tablename AND a.policyname = e.policyname
    AND a.permissive = e.permissive AND a.cmd = e.cmd
    AND (SELECT array_agg(r ORDER BY r) FROM unnest(a.roles) AS r)
      = (SELECT array_agg(r ORDER BY r) FROM unnest(e.roles) AS r)
    AND (a.qual IS NOT NULL) = e.has_using AND (a.with_check IS NOT NULL) = e.has_with_check)
UNION ALL
SELECT 'politicas_rls_faltantes_o_propiedad_incorrecta', 0,
  (SELECT count(*) FROM expected_policies e
   LEFT JOIN actual_policies a
     ON a.tablename = e.tablename AND a.policyname = e.policyname
    AND a.permissive = e.permissive AND a.cmd = e.cmd
    AND (SELECT array_agg(r ORDER BY r) FROM unnest(a.roles) AS r)
      = (SELECT array_agg(r ORDER BY r) FROM unnest(e.roles) AS r)
    AND (a.qual IS NOT NULL) = e.has_using AND (a.with_check IS NOT NULL) = e.has_with_check
   WHERE a.policyname IS NULL)
UNION ALL
SELECT 'politicas_rls_adicionales_o_inesperadas', 0,
  (SELECT count(*) FROM actual_policies a
   LEFT JOIN expected_policies e
     ON e.tablename = a.tablename AND e.policyname = a.policyname
    AND e.permissive = a.permissive AND e.cmd = a.cmd
    AND (SELECT array_agg(r ORDER BY r) FROM unnest(e.roles) AS r)
      = (SELECT array_agg(r ORDER BY r) FROM unnest(a.roles) AS r)
    AND (a.qual IS NOT NULL) = e.has_using AND (a.with_check IS NOT NULL) = e.has_with_check
   WHERE e.policyname IS NULL)
UNION ALL
SELECT 'bucket_privado_publication_photos', 1,
  (SELECT count(*) FROM storage.buckets WHERE id = 'publication-photos' AND public = false)
UNION ALL
-- H-11: Detección preliminar de Storage (no sustituye la revisión manual obligatoria de C.7)
SELECT 'politicas_storage_autorizadas_publication_photos', 4,
  (SELECT count(*) FROM pg_policies
   WHERE schemaname = 'storage' AND tablename = 'objects'
     AND policyname IN (
       'publication_photos_select', 'publication_photos_insert_owner',
       'publication_photos_update_owner', 'publication_photos_delete_owner'
     ))
UNION ALL
SELECT 'politicas_storage_riesgo_preliminar', 0,
  (SELECT count(*) FROM pg_policies
   WHERE schemaname = 'storage' AND tablename = 'objects'
     AND policyname NOT IN (
       'publication_photos_select', 'publication_photos_insert_owner',
       'publication_photos_update_owner', 'publication_photos_delete_owner'
     )
     AND (
       coalesce(qual, '') LIKE '%publication-photos%'
       OR coalesce(with_check, '') LIKE '%publication-photos%'
       OR (coalesce(qual, '') NOT LIKE '%bucket_id%' AND coalesce(with_check, '') NOT LIKE '%bucket_id%')
     ));
```

### C.1 Tablas públicas y estado RLS (5 esperadas)
```sql
SELECT tablename, rowsecurity
FROM pg_tables
WHERE schemaname = 'public'
  AND tablename IN ('profiles', 'publications', 'threads', 'thread_messages', 'notification_events')
ORDER BY tablename;
```

### C.2 Columnas, tipos y verificación de ausencia de `owner_email`
```sql
SELECT table_name, ordinal_position, column_name, data_type, is_nullable
FROM information_schema.columns
WHERE table_schema = 'public'
  AND table_name IN ('profiles', 'publications', 'threads', 'thread_messages', 'notification_events')
ORDER BY table_name, ordinal_position;
```

### C.3 Restricciones (`PRIMARY KEY`, `FOREIGN KEY`, `CHECK`, `UNIQUE`)
```sql
SELECT
  c.relname AS tabla,
  con.conname,
  con.contype,
  pg_get_constraintdef(con.oid) AS definicion
FROM pg_constraint con
JOIN pg_class c ON c.oid = con.conrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relname IN ('profiles', 'publications', 'threads', 'thread_messages', 'notification_events')
ORDER BY con.conrelid::regclass::text, con.contype, con.conname;
```

### C.4 Índices
```sql
SELECT tablename, indexname, indexdef
FROM pg_indexes
WHERE schemaname = 'public'
  AND tablename IN ('profiles', 'publications', 'threads', 'thread_messages', 'notification_events')
ORDER BY tablename, indexname;
```

### C.5 Funciones PL/pgSQL y validación completa de los 5 triggers + función objetivo (H-10 + H-13)
```sql
SELECT
  p.proname,
  pg_get_function_identity_arguments(p.oid) AS firma_args,
  l.lanname AS lenguaje,
  p.prosecdef AS is_security_definer,
  p.proconfig
FROM pg_proc p
JOIN pg_language l ON l.oid = p.prolang
WHERE p.pronamespace = 'public'::regnamespace
  AND p.proname IN ('set_updated_at', 'protect_thread_immutable_columns', 'protect_notification_immutable_columns')
ORDER BY p.proname, firma_args;

WITH expected_triggers(tabla, trigger_name, action_timing, event_manipulation, action_orientation, fn_suffix) AS (
  VALUES
    ('profiles', 'trg_profiles_updated_at', 'BEFORE', 'UPDATE', 'ROW', 'EXECUTE FUNCTION set_updated_at()'),
    ('publications', 'trg_publications_updated_at', 'BEFORE', 'UPDATE', 'ROW', 'EXECUTE FUNCTION set_updated_at()'),
    ('threads', 'trg_threads_updated_at', 'BEFORE', 'UPDATE', 'ROW', 'EXECUTE FUNCTION set_updated_at()'),
    ('threads', 'trg_threads_immutable_columns', 'BEFORE', 'UPDATE', 'ROW', 'EXECUTE FUNCTION protect_thread_immutable_columns()'),
    ('notification_events', 'trg_notification_events_immutable_columns', 'BEFORE', 'UPDATE', 'ROW', 'EXECUTE FUNCTION protect_notification_immutable_columns()')
),
actual_triggers AS (
  SELECT
    event_object_table AS tabla,
    trigger_name,
    action_timing,
    event_manipulation,
    action_orientation,
    action_statement,
    replace(action_statement, 'public.', '') AS fn_norm
  FROM information_schema.triggers
  WHERE trigger_schema = 'public'
    AND event_object_table IN ('profiles', 'publications', 'threads', 'thread_messages', 'notification_events')
)
SELECT
  coalesce(e.tabla, a.tabla) AS tabla,
  coalesce(e.trigger_name, a.trigger_name) AS trigger_name,
  a.action_timing AS timing_real,
  a.event_manipulation AS evento_real,
  a.action_orientation AS nivel_real,
  a.action_statement AS funcion_real,
  CASE
    WHEN e.trigger_name IS NOT NULL AND a.trigger_name IS NOT NULL THEN 'OK'
    WHEN e.trigger_name IS NOT NULL THEN 'FALTANTE_O_FUNCION_INCORRECTA'
    ELSE 'ADICIONAL_O_DESVIADO'
  END AS estado
FROM expected_triggers e
FULL OUTER JOIN actual_triggers a
  ON a.tabla = e.tabla AND a.trigger_name = e.trigger_name
 AND a.action_timing = e.action_timing AND a.event_manipulation = e.event_manipulation
 AND a.action_orientation = e.action_orientation AND a.fn_norm = e.fn_suffix
ORDER BY tabla, trigger_name;
```

### C.6 Comparación semántica de las 14 políticas RLS públicas (H-12)
```sql
WITH expected_policies(tablename, policyname, permissive, cmd, roles, ref_semantica) AS (
  VALUES
    ('profiles', 'profiles_select_own', 'PERMISSIVE', 'SELECT', ARRAY['authenticated'], 'USING: id = auth.uid()'),
    ('profiles', 'profiles_insert_own', 'PERMISSIVE', 'INSERT', ARRAY['authenticated'], 'WITH CHECK: id = auth.uid()'),
    ('profiles', 'profiles_update_own', 'PERMISSIVE', 'UPDATE', ARRAY['authenticated'], 'USING/WITH CHECK: id = auth.uid()'),
    ('publications', 'publications_select_visible', 'PERMISSIVE', 'SELECT', ARRAY['anon', 'authenticated'], 'USING: deleted_at IS NULL OR owner_id = auth.uid()'),
    ('publications', 'publications_insert_owner', 'PERMISSIVE', 'INSERT', ARRAY['authenticated'], 'WITH CHECK: owner_id = auth.uid()'),
    ('publications', 'publications_update_owner', 'PERMISSIVE', 'UPDATE', ARRAY['authenticated'], 'USING/WITH CHECK: owner_id = auth.uid()'),
    ('publications', 'publications_delete_owner', 'PERMISSIVE', 'DELETE', ARRAY['authenticated'], 'USING: owner_id = auth.uid()'),
    ('threads', 'threads_select_participants', 'PERMISSIVE', 'SELECT', ARRAY['authenticated'], 'USING: owner_id = auth.uid() OR requester_id = auth.uid()'),
    ('threads', 'threads_insert_requester', 'PERMISSIVE', 'INSERT', ARRAY['authenticated'], 'WITH CHECK: requester_id = auth.uid() AND owner_id <> auth.uid() AND EXISTS publication(owner_id, deleted_at IS NULL)'),
    ('threads', 'threads_update_participants', 'PERMISSIVE', 'UPDATE', ARRAY['authenticated'], 'USING/WITH CHECK: owner_id = auth.uid() OR requester_id = auth.uid()'),
    ('thread_messages', 'thread_messages_select_participants', 'PERMISSIVE', 'SELECT', ARRAY['authenticated'], 'USING: EXISTS thread participante'),
    ('thread_messages', 'thread_messages_insert_participant', 'PERMISSIVE', 'INSERT', ARRAY['authenticated'], 'WITH CHECK: sender_id = auth.uid() AND EXISTS thread participante'),
    ('notification_events', 'notification_events_select_own', 'PERMISSIVE', 'SELECT', ARRAY['authenticated'], 'USING: recipient_id = auth.uid()'),
    ('notification_events', 'notification_events_update_read_own', 'PERMISSIVE', 'UPDATE', ARRAY['authenticated'], 'USING/WITH CHECK: recipient_id = auth.uid()')
),
actual_policies AS (
  SELECT tablename, policyname, permissive, cmd, roles::text[] AS roles, qual, with_check
  FROM pg_policies
  WHERE schemaname = 'public'
    AND tablename IN ('profiles', 'publications', 'threads', 'thread_messages', 'notification_events')
)
SELECT
  coalesce(e.tablename, a.tablename) AS tabla,
  coalesce(e.policyname, a.policyname) AS politica,
  a.permissive AS permissive_real,
  a.cmd AS cmd_real,
  a.roles AS roles_reales,
  a.qual AS using_real,
  a.with_check AS with_check_real,
  e.ref_semantica AS referencia_002,
  CASE
    WHEN e.policyname IS NULL THEN 'ADICIONAL_O_PROPIEDAD_INCORRECTA'
    WHEN a.policyname IS NULL THEN 'FALTANTE_O_PROPIEDAD_INCORRECTA'
    ELSE 'REVISAR_USING_Y_WITH_CHECK_VS_REFERENCIA'
  END AS estado_estructural
FROM expected_policies e
FULL OUTER JOIN actual_policies a
  ON a.tablename = e.tablename AND a.policyname = e.policyname
 AND a.permissive = e.permissive AND a.cmd = e.cmd
 AND (SELECT array_agg(r ORDER BY r) FROM unnest(a.roles) AS r)
   = (SELECT array_agg(r ORDER BY r) FROM unnest(e.roles) AS r)
ORDER BY tabla, politica;
```
> **Cómo realizar la comparación semántica manual (H-12):** PostgreSQL reescribe internamente las expresiones de `USING` (`qual`) y `WITH CHECK` (`with_check`) al guardarlas en catálogo (agrega paréntesis extra, elimina alias redundantes o añade casts implícitos como `::text`). Por ello, una comparación textual literal puede variar aunque la lógica sea idéntica. Nunca declarar correcta una política solo por coincidir `tabla`, `nombre` y `cmd`: comparar manualmente `using_real` y `with_check_real` contra `referencia_002` y el texto de `supabase/migrations/002_rls_policies.sql` para confirmar que expresan exactamente la misma condición de seguridad.

### C.7 Bucket `publication-photos` y revisión manual obligatoria de `storage.objects` (H-11)
```sql
SELECT id, name, public, file_size_limit, allowed_mime_types
FROM storage.buckets
WHERE id = 'publication-photos';

SELECT
  policyname,
  permissive,
  cmd,
  roles,
  qual,
  with_check,
  CASE
    WHEN policyname IN (
      'publication_photos_select', 'publication_photos_insert_owner',
      'publication_photos_update_owner', 'publication_photos_delete_owner'
    ) THEN '1_AUTORIZADA_REVISAR_EXPRESION'
    WHEN coalesce(qual, '') LIKE '%publication-photos%'
      OR coalesce(with_check, '') LIKE '%publication-photos%'
      OR (coalesce(qual, '') NOT LIKE '%bucket_id%' AND coalesce(with_check, '') NOT LIKE '%bucket_id%')
    THEN '2_RIESGO_AFECTA_O_SIN_FILTRO_BUCKET'
    ELSE '3_OTRO_BUCKET_REVISAR_AISLAMIENTO'
  END AS clasificacion_preliminar
FROM pg_policies
WHERE schemaname = 'storage'
  AND tablename = 'objects'
ORDER BY clasificacion_preliminar, policyname;
```
> **Limitación de la clasificación automática (H-11) y verificación H-14:** Buscar las cadenas `bucket_id` o `publication-photos` dentro de `qual` y `with_check` es únicamente una **detección preliminar** y **no demuestra aislamiento por sí sola**. En consecuencia:
> 1. **No aprobar Storage** únicamente por obtener `politicas_storage_riesgo_preliminar = 0` en **C.0**.
> 2. Es **obligatorio** revisar manualmente `permissive`, `roles`, `cmd`, `qual` y `with_check` de las **4 políticas autorizadas** contra `003_storage_policies.sql`:
>    - `publication_photos_select`: vinculada a `public.publications` (`deleted_at IS NULL OR owner_id = auth.uid()`).
>    - `publication_photos_insert_owner` y `publication_photos_update_owner` (**H-14**): verifican ruta `{owner_id}/{publication_id}/{archivo}` **y** `EXISTS` en `public.publications` con `p.id::text = (storage.foldername(name))[2]` y `p.owner_id = auth.uid()` (la publicación remota debe existir antes de subir la fotografía).
>    - `publication_photos_delete_owner`: restringida a `(storage.foldername(name))[1] = auth.uid()::text` para permitir al propietario eliminar archivos huérfanos en su propia carpeta.
> 3. Si cualquier política adicional puede afectar o ampliar acceso a `publication-photos`, **detener el despliegue**.

---

## D. Criterios de detención

Detener inmediatamente el despliegue (sin improvisar cambios en producción) si ocurre cualquiera de los siguientes casos:

- Proyecto seleccionado distinto de `lost-found-app` (`oowlnllociimusravqfy`).
- Error de sintaxis SQL o permisos insuficientes (por ejemplo sobre `storage.buckets` o `storage.objects`).
- Objetos preexistentes incompatibles o sobrecargas inesperadas de funciones.
- En **C.0**, cualquier fila con `actual <> esperado` (triggers faltantes/duplicados/función incorrecta, políticas RLS faltantes/adicionales/con `roles` o `permissive` distintos, o `politicas_storage_riesgo_preliminar > 0`).
- En **C.6**, cualquier diferencia semántica en `qual` (`USING`) o `with_check` (`WITH CHECK`) respecto a `002_rls_policies.sql`.
- En **C.7**, cualquier diferencia en las 4 políticas `publication_photos_*` respecto a `003_storage_policies.sql`, o cualquier política adicional en `storage.objects` cuya revisión manual revele que puede ampliar el acceso a `publication-photos`.
- Presencia de `owner_email` en `public.publications` o `rowsecurity = false` en alguna de las 5 tablas.

---

## E. Recuperación transaccional ante fallos

1. **Error dentro de una transacción explícita:** los scripts usan `BEGIN; ... COMMIT;`. Si una sentencia falla dentro del bloque, PostgreSQL marca la transacción en **estado abortado** (`current transaction is aborted, commands ignored until end of transaction block`).
2. **Rollback efectivo:** el rollback efectivo solo se completa al ejecutar `ROLLBACK;` (o al finalizar/revertir el cliente la transacción abortada). Si una herramienta ejecuta sentencias sueltas fuera del bloque o ignora errores parciales, podrían quedar objetos creados parcialmente.
3. **Comprobación obligatoria después del fallo:** antes de asumir que toda la migración se revirtió, ejecutar `ROLLBACK;` si la sesión quedó abortada y luego correr las consultas de solo lectura de la **Sección C** (`C.0`–`C.7`) para verificar el estado real de tablas, funciones, triggers, políticas y Storage.
4. **Condiciones necesarias antes de reintentar:**
   - Confirmar que no existe ninguna transacción abortada abierta en la sesión.
   - Confirmar qué objetos existen realmente tras el fallo.
   - Resolver la causa raíz del error (permisos, conflicto preexistente, etc.) antes de reintentar.
5. **Prohibiciones:** no eliminar tablas ni datos existentes sin autorización expresa, y **nunca** ejecutar `DROP SCHEMA`, `DROP DATABASE` ni operaciones destructivas.
