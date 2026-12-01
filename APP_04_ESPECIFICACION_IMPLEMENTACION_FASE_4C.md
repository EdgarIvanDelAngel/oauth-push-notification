# App 04 — Especificación Técnica de Implementación: Fase 4C (Definitiva)

**Proyecto:** `lost_found_oauth_fcm_app`  
**Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app`  
**Paquete Android:** `com.edgar.lostfound` (`1.0.0`, `versionCode=1`)  
**Backend Supabase:** `lost-found-app` (`oowlnllociimusravqfy`)  
**Diseño técnico normativo:** [APP_04_DISENO_TECNICO_SINCRONIZACION_4C.md](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/APP_04_DISENO_TECNICO_SINCRONIZACION_4C.md)  
**Fecha:** 2026-11-30  

---

## 1. Estado real consolidado (4A y 4B)

- **Infraestructura desplegada y verificada en `lost-found-app`:**
  - Fase 4A: `001_initial_schema.sql`, `002_rls_policies.sql` y `003_storage_policies.sql` **desplegadas y verificadas**.
  - Fase 4B: `004_user_fcm_devices.sql` **desplegada y verificada**.
- **Implementación Flutter existente:**
  - Google OAuth real (`SupabaseAuthSessionGateway`), FCM cliente (`setupFcmTokenRegistration`), registro multidispositivo FCM (`FcmDeviceRegistryGateway` + `LostFoundStore.getFcmToken`) y persistencia local SQLite v2 (`LostFoundStore`).
- **Pruebas validadas hasta la fecha:**
  - `flutter analyze`: `No issues found!`.
  - `flutter test`: `13/13` aprobadas (pruebas unitarias/simuladas con gateways fake y `sqflite_common_ffi`).
  - Pruebas físicas en POCO M7 Pro 5G (`DYT46HZPGAYHY96L`): Google OAuth en modo Testing, recepción FCM (primer/segundo plano/cerrada desde recientes) y Fase 4B (registro inicial, desactivación en `signOut`, reactivación en `signIn`).

---

## 2. Resumen de decisiones normativas (fuente: `APP_04_DISENO_TECNICO_SINCRONIZACION_4C.md`)

1. **Cierre de escrituras directas en `public.publications` y protección de cascadas desde `public.profiles`:**
   - En `public.publications` se revocan `INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER` para `PUBLIC, anon, authenticated` (conservando `GRANT SELECT`) y se eliminan `"publications_insert_owner"`, `"publications_update_owner"` y `"publications_delete_owner"`, manteniendo `"publications_select_visible"` para pull y subconsultas `EXISTS` de `003_storage_policies.sql` (`H-14`).
   - En `public.profiles` (que en `002` carece de política RLS `DELETE`, pero conservaba privilegios ACL `DELETE`/`TRUNCATE` por defecto en el esquema `public` y dispara `ON DELETE CASCADE` hacia `publications` y `publication_mutation_log`), se revocan `DELETE, TRUNCATE, REFERENCES, TRIGGER` para `PUBLIC, anon, authenticated` y se añade `trg_profiles_prevent_orphan_delete` (`BEFORE DELETE ON public.profiles`, `SECURITY DEFINER`, `OWNER TO postgres`, `SET search_path = ''`) que prohíbe eliminar un perfil mientras exista su fila en `auth.users` (`PROFILE_DELETE_FORBIDDEN_WHILE_AUTH_USER_EXISTS`).
   - En paralelo, `trg_publications_prevent_physical_delete` (`BEFORE DELETE ON public.publications`, `SECURITY DEFINER`, `OWNER TO postgres`, `SET search_path = ''`) bloquea cualquier `DELETE` físico si el propietario existe en `auth.users` **o** en `public.profiles` (`PHYSICAL_DELETE_FORBIDDEN_USE_TOMBSTONE`), preservando intactas todas las FK `ON DELETE CASCADE` para el caso exclusivo de eliminación legítima de la cuenta raíz en `auth.users`.
2. **Separación de garantías, `clock_timestamp()` y límite de confianza de `p_mutation_issued_at`:**
   - **Integridad de datos** garantizada en servidor para clientes `anon`/`authenticated` mediante canal único RPC + `expected_server_revision`, `server_revision`, `deleted_at` terminal y `auth.uid()`.
   - **Idempotencia histórica** garantizada en servidor durante `30 días` reales (`pg_catalog.clock_timestamp()`) en `public.publication_mutation_log` sin poda por conteo.
   - **Vigencia de reintentos (`14 días`)** garantizada cooperativamente con `first_dispatched_at` (nulo en borradores offline e inmutable con `COALESCE` en reintentos, sin prueba criptográfica del primer despacho), llevando operaciones vencidas a `reconcile_required` antes de permitir nuevas mutaciones. `clock_timestamp()` se usa tras adquirir `pg_advisory_xact_lock` y al emitir `server_now`.
3. **Propietario `postgres`, carrera de inserción y orden seguro de Storage:**
   - `public.publication_mutation_log` y `public.sync_publication_mutation` fijan `OWNER TO postgres`, con `ENABLE ROW LEVEL SECURITY` (**sin `FORCE`**), `REVOKE ALL FROM PUBLIC, anon, authenticated` y `SET search_path = ''`.
   - Carrera de inserción resuelta con `pg_advisory_xact_lock` + `ON CONFLICT (id) DO NOTHING` + relectura `FOR UPDATE` + `p_superseded_mutation_id`.
   - Limpieza de `publication-photos` ejecutada únicamente **después** de confirmar `applied_tombstone` o reemplazo `applied`, mediante `storage_cleanup_queue` (`200`/`404` = éxito).

---

## 3. Plan de implementación por subetapas (4C.1 a 4C.5)

### Subetapa 4C.1 — Verificación de solo lectura y migración `005_publications_sync_guard.sql`
- **Objetivo:** verificar en solo lectura `001`–`004` y redactar/revisar `supabase/migrations/005_publications_sync_guard.sql` incluyendo:
  - Columnas `server_revision bigint NOT NULL DEFAULT 1` y `last_mutation_id uuid` en `public.publications`.
  - Endurecimiento ACL y RLS: `REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER` en `public.publications` (+ `DROP POLICY IF EXISTS` de las tres políticas de escritura de `002`, conservando `"publications_select_visible"`), y `REVOKE DELETE, TRUNCATE, REFERENCES, TRIGGER` en `public.profiles` para `PUBLIC, anon, authenticated`.
  - Tabla `public.publication_mutation_log` (`OWNER TO postgres`, `PK (owner_id, mutation_id)`, `client_issued_at`, `created_at DEFAULT pg_catalog.clock_timestamp()`, `ENABLE ROW LEVEL SECURITY` sin `FORCE`, `REVOKE ALL FROM PUBLIC, anon, authenticated`, `0` políticas cliente y retención pura de `30 días`).
  - Triggers `trg_publications_sync_guard` (`BEFORE INSERT OR UPDATE ON public.publications`, `SECURITY INVOKER`, `SET search_path = ''`), `trg_profiles_prevent_orphan_delete` (`BEFORE DELETE ON public.profiles`, `SECURITY DEFINER`, `OWNER TO postgres`, `SET search_path = ''`) y `trg_publications_prevent_physical_delete` (`BEFORE DELETE ON public.publications`, `SECURITY DEFINER`, `OWNER TO postgres`, `SET search_path = ''` comprobando `auth.users` y `public.profiles`).
  - RPC `public.sync_publication_mutation(...)` (`SECURITY DEFINER`, `OWNER TO postgres`, `SET search_path = ''`, `REVOKE ALL FROM PUBLIC, anon`, `GRANT EXECUTE TO authenticated`) con `pg_advisory_xact_lock`, `pg_catalog.clock_timestamp()`, validación `[-14d, +15m]` y retorno con `server_now`.
- **Archivos afectados:** `supabase/migrations/005_publications_sync_guard.sql` *(solo cuando se autorice iniciar 4C.1)*.
- **Criterios de aceptación:** `005` revisada, aprobada, desplegada y verificada con `T-SEC-01` a `T-SEC-04` en `lost-found-app`.
- **Detenerse y solicitar revisión:** antes y después de desplegar `005` en Supabase.

### Subetapa 4C.2 — Migración SQLite v3, `sync_outbox` (`first_dispatched_at`, `reconcile_required`), `storage_cleanup_queue` y CAS
- **Objetivo:** evolucionar `LostFoundItem` y `LostFoundStore` a versión `3` con `local_revision`, `base_server_revision`, `sync_outbox` (`first_dispatched_at` nulo hasta primer despacho e inmutable en reintentos, `initial_create_mutation_id`, barrera `reconcile_required`), `storage_cleanup_queue` y cursores por `<user_uuid>`.
- **Archivos afectados:** `lib/lost_found_domain.dart`, `lib/lost_found_store.dart`, `test/lost_found_domain_test.dart`.
- **Criterios de aceptación:** `dart format lib test`, `flutter analyze` (`0` issues) y `flutter test` aprobados.
- **Detenerse y solicitar revisión:** al finalizar `4C.2`.

### Subetapa 4C.3 — `PublicationSyncGateway`, calibración `server_now`, `reconcileExpiredPublication`, Storage diferido y pull
- **Objetivo:** implementar `PublicationSyncGateway` (`SupabasePublicationSyncGateway`), calibración monotónica `(server_now_anchor, Stopwatch)`, `reconcileExpiredPublication(id)`, drenaje de `storage_cleanup_queue` post-tombstone y pull incremental + resumen paginado `(id, updated_at, server_revision)`.
- **Archivos afectados:** `lib/main.dart`, `test/lost_found_domain_test.dart`.
- **Criterios de aceptación:** `dart format lib test`, `flutter analyze` y `flutter test` (incluyendo matriz sección 4) aprobados.
- **Detenerse y solicitar revisión:** al finalizar `4C.3`.

### Subetapa 4C.4 — Integración en `LostFoundBloc`, UI de `conflict_paused` / `reconcile_required` / `failed_permanent`, `WidgetsBindingObserver` y fotos
- **Objetivo:** conectar `LostFoundBloc`, UI de reconciliación y reintento, `WidgetsBindingObserver` (`AppLifecycleState.resumed`) y visualización de fotos locales/URLs firmadas.
- **Archivos afectados:** `lib/main.dart`, `test/lost_found_domain_test.dart`.
- **Criterios de aceptación:** `dart format lib test`, `flutter analyze`, `flutter test` y `flutter build apk --debug --dart-define-from-file=config/oauth.local.json` exitosos.
- **Detenerse y solicitar revisión:** antes de instalar en el dispositivo físico.

### Subetapa 4C.5 — Validación física en POCO M7 Pro 5G (`DYT46HZPGAYHY96L`)
- **Objetivo:** validar en dispositivo real contra `lost-found-app` el flujo Offline-First, fotografías con limpieza post-tombstone y reconciliación multidispositivo.

---

## 4. Matriz obligatoria de pruebas automatizadas y de seguridad (4C.1 a 4C.3)

| ID | Caso de prueba | Verificación exigida |
| --- | --- | --- |
| `T-IDEM-01..03` | `M1 -> >500 mutaciones -> reintento M1` (`<=14d`), desconexión `>30d` (cliente oficial vs. fecha falsificada) y borrador offline `>20d` sin primer despacho | Idempotencia exacta en `<=14d`; `expired_mutation` → `reconcile_required` en cliente oficial y `conflict_version` ante fecha falsificada; borrador offline no expira antes del primer envío |
| `T-TIME-01` | Verificación de `clock_timestamp()` bajo espera de lock y relojes locales desfasados (`+2h` / `-20d`) | `server_now` usa `clock_timestamp()` posterior al lock; desvíos fuera de `[-14d, +15m]` calibran `(server_now_anchor, Stopwatch)` y exigen `reconcileExpiredPublication` |
| `T-SEC-01` | Verificación SQL (`4C.1`) sobre `publication_mutation_log` y propietario RPC | `42501 permission denied` para `authenticated` en `publication_mutation_log`, en `ALTER`/`DROP` de la RPC y en `SET ROLE postgres`; `42501 FORBIDDEN_PUBLICATION_OWNER` sobre `p_id` ajeno |
| `T-SEC-02` | **Negativas sobre `public.publications`:** `authenticated` y `anon` ejecutan `POST`, `PATCH`, `DELETE` y `TRUNCATE` directos sobre `publications`, más `DELETE` físico directo con perfil existente | Fallo `42501 permission denied` para `authenticated`/`anon`, y `PHYSICAL_DELETE_FORBIDDEN_USE_TOMBSTONE` en intento de `DELETE` físico |
| `T-SEC-03` | **Positivas de operaciones legítimas:** alta, carga Storage `H-14`, edición, consulta `SELECT` (pull/resumen) y tombstone lógico vía `sync_publication_mutation` | Éxito completo (`rev=1 -> 2 -> 3` tombstone), registro en `publication_mutation_log` y encolado de foto en `storage_cleanup_queue` |
| `T-SEC-04` | **Negativas y positivas sobre `public.profiles` y cascadas `ON DELETE CASCADE`:** (a) `authenticated` intenta eliminar su propio perfil y el perfil de otro usuario (`DELETE`/`TRUNCATE`); (b) intento de `DELETE FROM public.profiles` mientras el usuario aún existe en `auth.users`; (c) eliminación legítima de cuenta en `auth.users` (en transacción de prueba con `ROLLBACK`); (d) verificación de tombstones y `storage_cleanup_queue` | (a) `42501 permission denied` en perfil propio y ajeno; (b) `PROFILE_DELETE_FORBIDDEN_WHILE_AUTH_USER_EXISTS` con **0** publicaciones ni historiales perdidos; (c) al borrar `auth.users`, cascada limpia `profiles`, `publications` y `publication_mutation_log` e invalida acceso a fotos en `003`; (d) tombstones ordinarios y `storage_cleanup_queue` conservan su comportamiento previsto |
| `T-STG-01..03` | `delete` con `conflict_version`, fallo de red + `404` en `storage_cleanup_queue`, y reemplazo `foto_A -> foto_B` | `0` borrados en Storage ante conflicto; limpieza diferida e idempotente solo tras `applied_tombstone` o `applied` |
| `T-RACE-01..02` | Inserción concurrente sobre UUID inexistente (`M1 == M1`, `M1 <> M2`, y `upsert M1` vs `delete M2` en ambos órdenes) | Sin errores `23505`; resolución determinista en `already_applied`, `conflict_version` o tombstone terminal |
| `T-SYNC-01` | Dispositivos con `local_revision` dispares/iguales y pull de resumen fuera de los `60s` | Sincronización íntegra regida por `server_revision` sin tocar filas en `sync_outbox` |
