# App 04 — Fase 4B, Etapa 4: Preparación del Despliegue SQL (`004_user_fcm_devices.sql`)

**Proyecto Flutter:** `lost_found_oauth_fcm_app`  
**Proyecto Supabase destino:** `lost-found-app` (`oowlnllociimusravqfy`)  
**Fecha:** 2026-11-30  
**Estado:** Preparación completada; **migración 004 NO ejecutada todavía** (pendiente de autorización expresa).

---

## 1. Revisión previa local y alcance de verificación remota

### 1.1 Integridad de migraciones locales
- `001_initial_schema.sql` (`5851` bytes, `sha256:D6928B3C5272`) — **intacta**
- `002_rls_policies.sql` (`7324` bytes, `sha256:FC0B6847E759`) — **intacta**
- `003_storage_policies.sql` (`3787` bytes, `sha256:736455B97964`) — **intacta**
- `004_user_fcm_devices.sql` (`5441` bytes, `sha256:BD0C944FFE45`) — **definitiva**

### 1.2 Revisión de `004_user_fcm_devices.sql`
- **Tabla:** `public.user_fcm_devices` (`id uuid PK`, `user_id -> auth.users(id) ON DELETE CASCADE`, `fcm_token text UNIQUE`, `platform` con `CHECK ('android','ios','web','unknown')`, `is_active`, `created_at`, `updated_at`, `last_seen_at`).
- **Índice y trigger:** `idx_user_fcm_devices_user_active` y `trg_user_fcm_devices_updated_at` (`EXECUTE FUNCTION public.set_updated_at()`).
- **Privilegios de tabla:** `REVOKE ALL` para `PUBLIC` y `anon`; `GRANT SELECT, INSERT, UPDATE, DELETE` para `authenticated`; `GRANT ALL` para `service_role`.
- **RLS:** habilitado en `public.user_fcm_devices` con 4 políticas (`SELECT`, `INSERT`, `UPDATE`, `DELETE`) restringidas a `TO authenticated` con `user_id = auth.uid()`.
- **RPC `public.register_fcm_device(text, text, text)`:** `SECURITY DEFINER`, `SET search_path = ''`, referencias calificadas (`public.user_fcm_devices`, `auth.uid()`, `pg_catalog.*`), `REVOKE ALL` para `PUBLIC` y `anon`, `GRANT EXECUTE` únicamente a `authenticated`.

### 1.3 Limitación de verificación remota desde el entorno local
En este entorno local **no** existe conexión directa, CLI de Supabase (`supabase`), `psql`, `docker` ni herramientas MCP conectadas a `lost-found-app` (`oowlnllociimusravqfy`). Por lo tanto, la existencia remota de `public.set_updated_at()`, la ausencia previa de `public.user_fcm_devices` y el estado de los respaldos en Dashboard deben confirmarse mediante las comprobaciones de solo lectura de la **Sección 3** antes de ejecutar `004_user_fcm_devices.sql`.

---

## 2. Preparación de respaldo

- **Respaldo lógico disponible:** los scripts versionados localmente (`supabase/migrations/001`–`004`) constituyen únicamente la definición DDL lógica de esquema, políticas y funciones de la aplicación. Si se genera además un volcado lógico (`pg_dump --schema=public`) o se consulta **Database → Backups** en Supabase Dashboard:
  - **Qué incluye:** estructura DDL y/o filas de las tablas en `public` (dependiendo del tipo de respaldo).
  - **Qué NO incluye un respaldo lógico parcial de `public`:** usuarios de `auth.users`, configuración del proyecto/OAuth, secretos/variables de entorno ni archivos binarios almacenados en `storage.objects`.
- **Regla:** un respaldo lógico parcial de `public` **no** equivale a una copia completa del proyecto. Verificar en **Database → Backups** de `lost-found-app` (`oowlnllociimusravqfy`) la disponibilidad de un punto de recuperación antes de ejecutar DDL.

---

## 3. Procedimiento de despliegue

- **Archivo SQL definitivo:** `supabase/migrations/004_user_fcm_devices.sql`
- **Orden de ejecución:** después de `001_initial_schema.sql`, `002_rls_policies.sql` y `003_storage_policies.sql` (requiere obligatoriamente `public.set_updated_at()` de `001`).

### 3.1 Comprobaciones previas obligatorias (solo lectura en SQL Editor)
```sql
-- 1. Confirmar que public.set_updated_at() existe (debe devolver 1 fila)
SELECT p.proname, pg_get_function_identity_arguments(p.oid) AS args, p.proconfig
FROM pg_proc p
WHERE p.pronamespace = 'public'::regnamespace
  AND p.proname = 'set_updated_at';

-- 2. Confirmar que public.user_fcm_devices y register_fcm_device aún no existen (0 filas esperadas)
SELECT tablename, rowsecurity
FROM pg_tables
WHERE schemaname = 'public' AND tablename = 'user_fcm_devices';

SELECT p.proname, pg_get_function_identity_arguments(p.oid) AS args
FROM pg_proc p
WHERE p.pronamespace = 'public'::regnamespace
  AND p.proname = 'register_fcm_device';

SELECT trigger_name, event_object_table
FROM information_schema.triggers
WHERE trigger_schema = 'public'
  AND trigger_name = 'trg_user_fcm_devices_updated_at';
```
*(Si `set_updated_at` no existe, **detenerse** y completar primero la Fase 4A).*

### 3.2 Ejecución (solo cuando el usuario autorice)
Ejecutar el contenido íntegro de `supabase/migrations/004_user_fcm_devices.sql` en el SQL Editor del proyecto `lost-found-app` (`oowlnllociimusravqfy`).

### 3.3 Consultas de verificación posteriores (solo lectura)
```sql
-- 1. Tabla, RLS habilitado e índice
SELECT tablename, rowsecurity
FROM pg_tables
WHERE schemaname = 'public' AND tablename = 'user_fcm_devices';

SELECT indexname, indexdef
FROM pg_indexes
WHERE schemaname = 'public' AND tablename = 'user_fcm_devices';

-- 2. Trigger asociado
SELECT event_object_table, trigger_name, action_timing, event_manipulation, action_statement
FROM information_schema.triggers
WHERE trigger_schema = 'public' AND event_object_table = 'user_fcm_devices';

-- 3. Políticas RLS (4 esperadas, solo TO authenticated)
SELECT policyname, permissive, cmd, roles, qual, with_check
FROM pg_policies
WHERE schemaname = 'public' AND tablename = 'user_fcm_devices'
ORDER BY policyname;

-- 4. Privilegios de tabla (anon NO debe aparecer; authenticated con SELECT/INSERT/UPDATE/DELETE)
SELECT grantee, privilege_type
FROM information_schema.role_table_grants
WHERE table_schema = 'public' AND table_name = 'user_fcm_devices'
ORDER BY grantee, privilege_type;

-- 5. RPC register_fcm_device (SECURITY DEFINER, search_path='', sin EXECUTE para PUBLIC/anon)
SELECT p.proname, pg_get_function_identity_arguments(p.oid) AS args, p.prosecdef, p.proconfig
FROM pg_proc p
WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'register_fcm_device';

SELECT grantee, privilege_type
FROM information_schema.routine_privileges
WHERE routine_schema = 'public' AND routine_name = 'register_fcm_device'
ORDER BY grantee, privilege_type;
```

### 3.4 Contingencia ante errores
1. `004_user_fcm_devices.sql` se ejecuta dentro de `BEGIN; ... COMMIT;`. Si ocurre un error, la transacción entra en estado abortado.
2. Ejecutar `ROLLBACK;` si la sesión quedó abierta en estado abortado y comprobar el estado real mediante las consultas de **3.1 / 3.3**.
3. No reintentar a ciegas, no eliminar datos ni tablas existentes y **nunca** ejecutar `DROP SCHEMA` ni `DROP DATABASE`.

### 3.5 Criterios de éxito
- `004_user_fcm_devices.sql` finaliza con `Success`.
- `user_fcm_devices` existe con `rowsecurity = true`, índice `idx_user_fcm_devices_user_active` y trigger `trg_user_fcm_devices_updated_at`.
- Existen exactamente `4` políticas `user_fcm_devices_*` para `authenticated`.
- `anon` y `PUBLIC` tienen `0` privilegios sobre la tabla y sobre `register_fcm_device`.
- `register_fcm_device(text, text, text)` tiene `prosecdef = true`, `proconfig` con `search_path=` (vacío) y `EXECUTE` concedido a `authenticated`.
