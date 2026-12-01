# App 04 — Auditoría Inicial de Fase 4C (Sincronización Remota Offline-First)

**Proyecto:** `lost_found_oauth_fcm_app`  
**Backend Supabase:** `lost-found-app` (`oowlnllociimusravqfy`)  
**Fecha:** 2026-11-30  
**Tipo:** Auditoría de solo lectura (sin cambios de código, SQL ni despliegue)  
**Diseño técnico definitivo asociado:** [APP_04_DISENO_TECNICO_SINCRONIZACION_4C.md](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/APP_04_DISENO_TECNICO_SINCRONIZACION_4C.md)

---

## 1. Inspección de la arquitectura actual

### 1.1 Modelos y entidades locales (`lib/lost_found_domain.dart`)
- `UserProfile`: `id`, `name`, `email`, `photoUrl`, `authSource` (`google_oauth` | `local_dev`), `createdAt`.
- `LostFoundItem`: `id`, `ownerId`, `ownerName`, `ownerEmail`, `kind` (`lost` | `found`), `name`, `description`, `category`, `location`, `eventDate`, `createdAt`, `resolvedAt`, `status` (`pending` | `recovered` | `delivered`), `photoPath`.
- `DirectThread`, `ThreadMessage`, `AppNotificationEvent` *(alcance de chat y push en Fases 4D/4E)*.

### 1.2 Tablas SQLite y repositorio (`lib/lost_found_store.dart`, BD `lost_found.sqlite` v2)
- `LostFoundStore` gestiona localmente `profiles`, `session_meta`, `publications`, `threads`, `thread_messages`, `notification_events` y `fcm_tokens`.
- **CRUD de perfiles:** `getActiveProfile()`, `saveActiveProfile(profile)` (preserva `created_at` original), `clearActiveSession()`.
- **CRUD de publicaciones:** `list()`, `save(item)`, `updateOwnedPublication(updated, actorUserId)`, `updateStatus(id, status, actorUserId)`, `deleteOwned(id, actorUserId)` (transacción que borra también `threads`, `thread_messages`, `notification_events` asociados y el archivo local en `lost_found_photos/`), `persistPhotoFile(sourcePath)`.
- **Observación en `lib/main.dart`:** no existe actualmente `WidgetsBindingObserver` / `didChangeAppLifecycleState` para detectar el regreso a primer plano.

### 1.3 Identificadores `dev-*` vs. UUID remotos y relaciones con Storage y cascadas
- Los perfiles de desarrollo local usan IDs `dev-...` (`auth_source = 'local_dev'`), incompatibles con `uuid` en PostgreSQL y bloqueados en remoto (`CHECK (auth_source = 'google_oauth')`).
- **Relación `auth.users` → `profiles` → `publications` → Storage:**
  - En `001_initial_schema.sql`, `public.profiles(id)` referencia `auth.users(id) ON DELETE CASCADE` y `public.publications(owner_id)` referencia `public.profiles(id) ON DELETE CASCADE` (al igual que `threads`, `thread_messages` y `notification_events`; en `004`, `user_fcm_devices(user_id)` referencia `auth.users(id) ON DELETE CASCADE`).
  - En `002_rls_policies.sql`, `public.profiles` tiene políticas `SELECT`/`INSERT`/`UPDATE` propias (`0` políticas `DELETE`), pero en `001` no se revocaron los privilegios ACL `DELETE`/`TRUNCATE` heredados del esquema `public`; mientras que `public.publications` tiene políticas directas `INSERT`/`UPDATE`/`DELETE` para `authenticated` que deben cerrarse en Fase 4C.
  - En `003_storage_policies.sql` (`H-14`), `publication-photos` exige subconsulta `EXISTS (SELECT 1 FROM public.publications ...)` con `owner_id = auth.uid()`, oculta de terceros archivos con `deleted_at IS NOT NULL` (`publication_photos_select`) y permite al propietario borrar en `{auth.uid()}/...`.
  - Actualmente `LostFoundItem.photoPath` apunta únicamente a archivos locales en `lost_found_photos/`.

### 1.4 Estado real de Supabase e integración Flutter
- **Infraestructura desplegada y verificada en `lost-found-app`:** migraciones `001_initial_schema.sql`, `002_rls_policies.sql`, `003_storage_policies.sql` (Fase 4A) y `004_user_fcm_devices.sql` (Fase 4B).
- **Código Flutter:** `main.dart` solo invoca `Supabase.instance.client.auth`, `rpc('register_fcm_device')` y `from('user_fcm_devices')`. Existen **0** operaciones remotas sobre `profiles`, `publications` o `storage.from('publication-photos')`.

---

## 2. Brechas e integridad transaccional resueltas en el diseño (detalle en `APP_04_DISENO_TECNICO_SINCRONIZACION_4C.md`)

1. **Cierre de escrituras directas en `publications` y protección frente a cascadas desde `profiles`:** en `005_publications_sync_guard.sql` se revocan `INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER` sobre `public.publications` (+ `DROP POLICY IF EXISTS` de las tres políticas de escritura de `002`, conservando `"publications_select_visible"`), se revocan `DELETE, TRUNCATE, REFERENCES, TRIGGER` sobre `public.profiles` para `PUBLIC, anon, authenticated`, y se incorporan los triggers `BEFORE DELETE` `SECURITY DEFINER` (`OWNER TO postgres`, `SET search_path = ''`) `trg_profiles_prevent_orphan_delete` (bloquea borrar `profiles` mientras exista `auth.users`) y `trg_publications_prevent_physical_delete` (bloquea borrar `publications` mientras exista `auth.users` o `public.profiles`), preservando intactas todas las FK `ON DELETE CASCADE` únicamente para la eliminación real de la cuenta raíz en `auth.users`.
2. **Separación de garantías, `clock_timestamp()` y límite de confianza de `p_mutation_issued_at`:** integridad garantizada en servidor vía canal único RPC + `expected_server_revision` / `server_revision` / `deleted_at` terminal; idempotencia garantizada por `publication_mutation_log` durante `30 días` reales (`pg_catalog.clock_timestamp()`) sin poda por conteo; vigencia cooperativa de reintentos (`14 días`) mediante `first_dispatched_at` (sin reclamar prueba criptográfica del primer despacho), pasando operaciones vencidas a `reconcile_required`. `clock_timestamp()` se usa tras adquirir locks y al devolver `server_now`.
3. **Modelo `SECURITY DEFINER` (`OWNER TO postgres`) y carrera de inserción:** `public.publication_mutation_log` y `public.sync_publication_mutation` fijan `OWNER TO postgres` (descartando `service_role` y rol `NOLOGIN`), con `ENABLE ROW LEVEL SECURITY` (**sin `FORCE`**), `REVOKE ALL` a `authenticated` en el log, `SET search_path = ''`, validación `v_uid := auth.uid()` y serialización `pg_advisory_xact_lock` + `ON CONFLICT (id) DO NOTHING` + relectura `FOR UPDATE`.
4. **Orden seguro de fotografías (`H-14` y `storage_cleanup_queue`):** nunca se borra un archivo en `publication-photos` antes de confirmar la RPC; tras `applied_tombstone` o reemplazo `applied` se encola en `storage_cleanup_queue` (SQLite v3) y se elimina de forma diferida e idempotente (`200`/`404` = éxito).
5. **Pull incremental, resumen y aislamiento:** cursores por `<user_uuid>` con solapamiento de `60s`, resumen paginado `(id, updated_at, server_revision)` protegiendo `sync_outbox`, exclusión total de `dev-*` y `WidgetsBindingObserver` sin nuevas dependencias.

---

## 3. Plan resumido por subetapas (4C.1 a 4C.5)

- **4C.1:** Verificación de solo lectura de `001`–`004` y preparación/despliegue autorizado de `005_publications_sync_guard.sql` (endurecimiento ACL/RLS en `publications` y `profiles`, `publication_mutation_log`, triggers `BEFORE DELETE` anclados a `auth.users` y RPC `sync_publication_mutation`), validando `T-SEC-01` a `T-SEC-04`.
- **4C.2:** Migración SQLite v3 (`sync_outbox` con `first_dispatched_at` y bloqueo `reconcile_required`, `storage_cleanup_queue`, `base_server_revision`, `initial_create_mutation_id` y CAS local).
- **4C.3:** `PublicationSyncGateway`, calibración `server_now`, `reconcileExpiredPublication`, limpieza diferida de Storage y pull + resumen `(id, updated_at, server_revision)` con matriz completa de pruebas (`T-IDEM-*`, `T-TIME-01`, `T-SEC-*`, `T-STG-*`, `T-RACE-*`, `T-SYNC-01`).
- **4C.4:** Integración en `LostFoundBloc`, manejo UI de `conflict_paused`/`reconcile_required`/`failed_permanent`, `WidgetsBindingObserver` y fotos remotas/caché.
- **4C.5:** Validación física en POCO M7 Pro 5G (`DYT46HZPGAYHY96L`).
