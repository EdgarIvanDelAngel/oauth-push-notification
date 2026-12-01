# App 04 — Diseño Técnico Definitivo de Sincronización Offline-First (Fase 4C)

**Proyecto:** `lost_found_oauth_fcm_app`  
**Backend Supabase:** `lost-found-app` (`oowlnllociimusravqfy`)  
**Fecha:** 2026-11-30  
**Estado de infraestructura base:** Migraciones `001_initial_schema.sql`, `002_rls_policies.sql`, `003_storage_policies.sql` (Fase 4A) y `004_user_fcm_devices.sql` (Fase 4B) **desplegadas y verificadas**.

> **Nota de alcance:** Las secciones **B–G** y la migración `005` describen **decisiones de diseño documentadas para implementar en Fase 4C**; aún **no** están implementadas en Dart/SQLite ni desplegadas en Supabase.

---

## 1. Decisiones arquitectónicas definitivas

### A. Separación explícita de garantías: integridad (`server_revision`), idempotencia (`publication_mutation_log`) y vigencia de reintentos (`14 días`)
- **`local_revision` (exclusivamente local en SQLite):** entero monotónico por instalación usado solo para el Compare-and-Set (CAS) local entre la UI y el worker del mismo dispositivo. **Nunca** se usa como orden global en PostgreSQL.
- **Separación de las tres garantías del protocolo y límites de confianza:**
  1. **Integridad de datos y concurrencia (`expected_server_revision` vs. `server_revision`, tombstone terminal, `auth.uid()` y cierre de escrituras directas e indirectas):** **garantizada por PostgreSQL para todos los clientes (`anon` y `authenticated`) sin confiar en el cliente**. Al revocar `INSERT`, `UPDATE`, `DELETE` y `TRUNCATE` directos sobre `public.publications`, revocar `DELETE` y `TRUNCATE` sobre `public.profiles` y anclar el borrado físico en cascada exclusivamente a la eliminación real de la cuenta raíz en `auth.users` (véanse secciones C.2 y C.3), ningún cliente ni operación aislada sobre perfiles puede eludir `public.sync_publication_mutation`, destruir tombstones ni vaciar el historial de mutaciones.
  2. **Idempotencia histórica exacta (`public.publication_mutation_log` + `publications.last_mutation_id`):** **garantizada por PostgreSQL durante `30 días` reales (`clock_timestamp()`)** sin poda por conteo para toda mutación confirmada vía RPC (evaluada **antes** de inspeccionar `p_mutation_issued_at`), y de forma permanente vía `publications.last_mutation_id` mientras no exista una mutación `M2` posterior sobre la misma fila.
  3. **Vigencia de reintentos (`contrato temporal cooperativo de 14 días`):** `p_mutation_issued_at` proviene de `sync_outbox.first_dispatched_at` enviado por el cliente; **el servidor no demuestra criptográficamente el instante del primer despacho**. Protege al cliente oficial evitando que una mutación incierta >30 días ya podada del log sea auto-rebaseada sobre `M2`, forzándola a `reconcile_required`. Un cliente modificado que falsifique una fecha reciente sigue bloqueado por `expected_server_revision <> server_revision` (`conflict_version`) y `deleted_at` terminal.

---

### B. Control local (`sync_outbox`), contrato temporal, referencia `clock_timestamp()` y CAS

#### Columnas nuevas en `publications` (SQLite v3)
- `updated_at TEXT` (ISO-8601 UTC), `deleted_at TEXT` (ISO-8601 UTC, nullable), `remote_photo_path TEXT`, `pending_remote_photo_path TEXT`, `sync_status TEXT NOT NULL DEFAULT 'pending'` (`pending` | `synced` | `conflict` | `reconcile_required` | `error`), `local_revision INTEGER NOT NULL DEFAULT 1`, `base_server_revision INTEGER NOT NULL DEFAULT 0`, `remote_synced_at TEXT`.

#### Esquema de `sync_outbox` (SQLite v3 — 1 fila consolidada por entidad)
- `id TEXT PRIMARY KEY`, `entity_type TEXT NOT NULL` (`publication`), `entity_id TEXT NOT NULL`
- **Intención deseada:** `desired_operation TEXT NOT NULL` (`upsert` | `delete`), `desired_revision INTEGER NOT NULL`, `mutation_id TEXT NOT NULL`, `first_dispatched_at TEXT` (ISO-8601 UTC del **primer despacho real de red**; `NULL` mientras sea borrador offline; inmutable mediante `COALESCE` en reintentos), `initial_create_mutation_id TEXT`, `status TEXT NOT NULL DEFAULT 'pending'` (`pending` | `retry_wait` | `conflict_paused` | `reconcile_required` | `failed_permanent`), `conflict_rebase_count INTEGER NOT NULL DEFAULT 0`, `attempts INTEGER NOT NULL DEFAULT 0`, `next_retry_at TEXT`, `last_error TEXT`.
- **Intento en vuelo:** `in_flight_op_id TEXT`, `in_flight_revision INTEGER`, `in_flight_operation TEXT`, `in_flight_mutation_id TEXT`, `remote_effect_possible INTEGER NOT NULL DEFAULT 0`.
- `created_at TEXT NOT NULL`, `updated_at TEXT NOT NULL`, `CONSTRAINT uq_sync_outbox_entity UNIQUE (entity_type, entity_id)`.

#### Distinción entre `now()` y `clock_timestamp()`, y contrato de `first_dispatched_at`
1. **Referencia temporal del servidor:** `pg_catalog.now()` congela el inicio de la transacción y solo permanece en `trg_publications_updated_at` (`001`). En `sync_publication_mutation` se usa **`pg_catalog.clock_timestamp()`** tras adquirir `pg_advisory_xact_lock` (`v_wall_now`) para validar `[-14d, +15m]`, sellar `publication_mutation_log.created_at`, podar `> 30 días` y emitir `server_now := pg_catalog.clock_timestamp()` al retornar, sin arrastrar esperas de locks.
2. **Borradores offline y desfase de reloj:** mientras `first_dispatched_at IS NULL` (`remote_effect_possible == 0`), borradores offline >14 días no expiran. Con `(server_now_anchor, Stopwatch)`, el cliente calibra la sesión; en frío, desvíos `>+15m` (`clock_skew_rejected`) o `<-14d` (`expired_mutation`) calibran la sesión y pasan a `reconcile_required`.

#### Esquema de `storage_cleanup_queue` (SQLite v3)
- `id TEXT PRIMARY KEY`, `owner_id TEXT NOT NULL`, `publication_id TEXT NOT NULL`, `bucket_id TEXT NOT NULL DEFAULT 'publication-photos'`, `object_path TEXT NOT NULL`, `reason TEXT NOT NULL` (`tombstone` | `photo_replaced` | `photo_removed`), `status TEXT NOT NULL DEFAULT 'pending'` (`pending` | `retry_wait` | `failed_permanent`), `attempts INTEGER NOT NULL DEFAULT 0`, `next_retry_at TEXT`, `last_error TEXT`, `created_at TEXT NOT NULL`, `updated_at TEXT NOT NULL`, `CONSTRAINT uq_storage_cleanup_object UNIQUE (bucket_id, object_path)`.

#### Reglas CAS locales y reconciliación obligatoria (`reconcile_required`)
- Si `remote_effect_possible == 1` y `calibrated_utc - first_dispatched_at > 14 días` (o llega `expired_mutation` / `clock_skew_rejected`), la fila pasa a `reconcile_required` y `LostFoundStore` / `LostFoundBloc` **bloquean nuevas ediciones, cambios de estado y eliminaciones** sobre esa publicación hasta ejecutar `reconcileExpiredPublication(entity_id)` con nuevo `mutation_id`.
- Ante `applied` / `already_applied` / `applied_tombstone` / `already_deleted`: si `desired_revision == N`, cierra `sync_outbox` (descargando `current_server_revision` si `current > applied`) y encola `storage_cleanup_queue`; si `desired_revision > N`, fija `base_server_revision = resp.applied_server_revision` evitando sobrescribir una `M2` intermedia.

---

### C. Modelo `SECURITY DEFINER`, cierre de escrituras directas e indirectas (`ON DELETE CASCADE`) y alcance de `005_publications_sync_guard.sql`

#### 1. Contexto de ejecución de `sync_publication_mutation` y propietario `postgres`
- **Propietario explícito (`postgres`):** se descarta `service_role` (rol runtime de API) y se descarta un rol dedicado `NOLOGIN NOBYPASSRLS` porque en Supabase gestionado `postgres` carece de `GRANT OPTION` sobre `SCHEMA auth` (`auth.uid()`) y las políticas de `002_rls_policies.sql` en `profiles` son `TO authenticated`. Tanto `public.publication_mutation_log` como `public.sync_publication_mutation` fijan `OWNER TO postgres`, con `SET search_path = ''`, identificadores 100% calificados (`public.*`, `auth.uid()`, `pg_catalog.*`), SQL estático y validación interna estricta `v_uid := auth.uid()` (`owner_id = v_uid`).
- **Aislamiento de `publication_mutation_log`:** `ENABLE ROW LEVEL SECURITY` (**sin `FORCE ROW LEVEL SECURITY`**), `REVOKE ALL FROM PUBLIC, anon, authenticated` y `0` políticas cliente. `authenticated` recibe `42501` en cualquier acceso directo, mientras `sync_publication_mutation` y `ON DELETE CASCADE` operan como propietario `postgres`.

#### 2. Cierre obligatorio de escrituras directas sobre `public.publications`
- En `002_rls_policies.sql` se definieron `publications_insert_owner`, `publications_update_owner` y `publications_delete_owner` (`TO authenticated`). Sin cerrar ese canal directo, un usuario `authenticated` podría usar PostgREST (`POST`/`PATCH`/`DELETE /rest/v1/publications`) para saltarse `expected_server_revision`, omitir `publication_mutation_log`, manipular `last_mutation_id` o destruir físicamente tombstones.
- En `005_publications_sync_guard.sql` (sin editar `002_rls_policies.sql`) se revocan `INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER` sobre `public.publications` para `PUBLIC, anon, authenticated` (conservando `GRANT SELECT TO anon, authenticated`) y se ejecutan `DROP POLICY IF EXISTS` sobre `"publications_insert_owner"`, `"publications_update_owner"` y `"publications_delete_owner"`, conservando intacta `"publications_select_visible"` para pull/resumen y para las subconsultas `EXISTS (SELECT 1 ...)` de `003_storage_policies.sql` (`H-14`) y `threads`.

#### 3. Protección frente a borrado físico indirecto vía `public.profiles` y `ON DELETE CASCADE`
- **Inspección del grafo real de claves foráneas (`001`–`005`):**
  - `auth.users(id)` → `public.profiles(id)` y `public.user_fcm_devices(user_id)` (`ON DELETE CASCADE`).
  - `public.profiles(id)` → `public.publications(owner_id)`, `public.publication_mutation_log(owner_id)`, `public.threads(owner_id, requester_id)`, `public.thread_messages(sender_id)` y `public.notification_events(recipient_id)` (`ON DELETE CASCADE`).
  - `public.publications(id)` → `public.publication_mutation_log(publication_id)` y `public.threads(publication_id)` (`ON DELETE CASCADE`).
  - `storage.objects` (`publication-photos`) no posee FK SQL; se gobierna por `003_storage_policies.sql`.
- **Diagnóstico de permisos actuales en `public.profiles` y brecha del trigger previo:**
  1. En `002_rls_policies.sql` **no** existe política RLS `FOR DELETE` sobre `public.profiles` (solo `SELECT`, `INSERT` y `UPDATE` con `id = auth.uid()`), lo que impide hoy un `DELETE` por PostgREST de `authenticated`; sin embargo, en `001` no se revocaron los privilegios ACL por defecto del esquema `public` (`DELETE` y `TRUNCATE`, donde `TRUNCATE` en PostgreSQL **no evalúa RLS**).
  2. Además, si por error administrativo, `service_role` o una política futura se eliminara una fila de `public.profiles` **mientras el usuario sigue existiendo en `auth.users`**, un trigger en `publications` que solo comprobara `EXISTS (SELECT 1 FROM public.profiles WHERE id = OLD.owner_id)` vería el perfil ya borrado y **permitiría el borrado físico en cascada** de todas las publicaciones (incluidos tombstones) y de `publication_mutation_log`; acto seguido, la cuenta `auth.users` viva podría recrear su fila en `public.profiles` (`profiles_insert_own`) y reinsertar UUIDs eliminados con `server_revision = 1`.
  3. Otras rutas indirectas revisadas: `profiles_update_own` impide cambiar `profiles.id` (`USING`/`WITH CHECK (id = auth.uid())`) y no tiene `ON UPDATE CASCADE`; Supabase Auth (`gotrue`) tampoco permite que un JWT `authenticated` elimine su propia fila en `auth.users` (requiere Admin API con `service_role`).
- **Solución en `005_publications_sync_guard.sql` (conservando todas las FK `ON DELETE CASCADE`):**
  1. **Endurecimiento ACL de `public.profiles`:** `REVOKE DELETE, TRUNCATE, REFERENCES, TRIGGER ON TABLE public.profiles FROM PUBLIC, anon, authenticated;` (manteniendo intactos `SELECT, INSERT, UPDATE` y las tres políticas de `002_rls_policies.sql`). Cierra tanto `DELETE` como `TRUNCATE` a nivel ACL.
  2. **Trigger `trg_profiles_prevent_orphan_delete` (`BEFORE DELETE ON public.profiles`, función `SECURITY DEFINER`, `OWNER TO postgres`, `SET search_path = ''`, `REVOKE ALL FROM PUBLIC, anon, authenticated`):**
     - Verifica `IF EXISTS (SELECT 1 FROM auth.users WHERE id = OLD.id) THEN RAISE EXCEPTION 'PROFILE_DELETE_FORBIDDEN_WHILE_AUTH_USER_EXISTS'; END IF;`.
     - Impide borrar un perfil mientras la cuenta raíz en `auth.users` exista (incluso desde sesiones administrativas), pero permite automáticamente el `ON DELETE CASCADE` cuando se elimina la cuenta en `auth.users` (momento en que la fila en `auth.users` ya fue eliminada).
  3. **Refuerzo de `trg_publications_prevent_physical_delete` (`BEFORE DELETE ON public.publications`, función `SECURITY DEFINER`, `OWNER TO postgres`, `SET search_path = ''`, `REVOKE ALL FROM PUBLIC, anon, authenticated`):**
     - Verifica `IF EXISTS (SELECT 1 FROM auth.users WHERE id = OLD.owner_id) OR EXISTS (SELECT 1 FROM public.profiles WHERE id = OLD.owner_id) THEN RAISE EXCEPTION 'PHYSICAL_DELETE_FORBIDDEN_USE_TOMBSTONE'; END IF;`.
     - Al ejecutarse como `postgres` (`SECURITY DEFINER`), consulta `auth.users` sin problemas de permisos y garantiza que ninguna publicación (activa o tombstone) ni su historial en `publication_mutation_log` puedan borrarse físicamente salvo en la eliminación real y definitiva de la cuenta en `auth.users`.
  4. **Comportamiento de baja legítima de cuenta y limpieza de Storage:**
     - Al eliminar una cuenta en `auth.users` (baja administrativa), la cascada limpia `profiles`, `publications`, `publication_mutation_log`, `threads`, `thread_messages`, `notification_events` y `user_fcm_devices`. Como `auth.users(id)` desaparece definitivamente, ese UUID nunca vuelve a autenticarse, y otros dispositivos purgan las publicaciones desaparecidas en su siguiente reconciliación de resumen `(id, updated_at, server_revision)`.
     - Dado que Supabase Storage prohíbe `DELETE` SQL directo sobre `storage.objects`, cualquier flujo administrativo de baja de cuenta debe invocar previamente la API de Storage para vaciar `publication-photos/{user_id}/`; aun si quedaran objetos sin purgar, `publication_photos_select` (`003_storage_policies.sql`) bloquea de inmediato su lectura pública y autenticada en cuanto desaparecen las filas de `public.publications`.

#### 4. Resumen de objetos SQL de `supabase/migrations/005_publications_sync_guard.sql` (NO creado ni ejecutado)
1. **Columnas en `public.publications`:** `server_revision bigint NOT NULL DEFAULT 1` y `last_mutation_id uuid`.
2. **Endurecimiento ACL y RLS en `public.publications` y `public.profiles`:**
   - En `public.publications`: `REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER FROM PUBLIC, anon, authenticated`, `GRANT SELECT TO anon, authenticated`, y `DROP POLICY IF EXISTS` de `"publications_insert_owner"`, `"publications_update_owner"` y `"publications_delete_owner"` (conservando `"publications_select_visible"`).
   - En `public.profiles`: `REVOKE DELETE, TRUNCATE, REFERENCES, TRIGGER FROM PUBLIC, anon, authenticated` (conservando `GRANT SELECT, INSERT, UPDATE TO authenticated` y las políticas de `002`).
3. **Tabla `public.publication_mutation_log` (`OWNER TO postgres`):** `PK (owner_id, mutation_id)`, `client_issued_at`, `created_at DEFAULT pg_catalog.clock_timestamp()`, `ENABLE ROW LEVEL SECURITY` (sin `FORCE`), `REVOKE ALL FROM PUBLIC, anon, authenticated`, `GRANT ALL TO service_role` y `0` políticas cliente.
4. **Triggers de integridad:**
   - `trg_publications_sync_guard` (`BEFORE INSERT OR UPDATE ON public.publications`, `SECURITY INVOKER`, `SET search_path = ''`): `server_revision` monotónica, `OLD.owner_id` inmutable y `TOMBSTONE_TERMINAL`.
   - `trg_profiles_prevent_orphan_delete` (`BEFORE DELETE ON public.profiles`, `SECURITY DEFINER`, `OWNER TO postgres`, `SET search_path = ''`) y `trg_publications_prevent_physical_delete` (`BEFORE DELETE ON public.publications`, `SECURITY DEFINER`, `OWNER TO postgres`, `SET search_path = ''`): bloquean todo borrado físico salvo baja real en `auth.users`.
5. **RPC `public.sync_publication_mutation(...)` (`SECURITY DEFINER`, `OWNER TO postgres`, `SET search_path = ''`, `REVOKE ALL FROM PUBLIC, anon`, `GRANT EXECUTE TO authenticated`):** flujo completo con `pg_advisory_xact_lock`, `pg_catalog.clock_timestamp()`, `publication_mutation_log`, `expected_server_revision`, `p_superseded_mutation_id` y retorno de `server_now`.

---

### D. Fotografías, orden transaccional seguro del borrado de Storage, Pull y Aislamiento

- **Fotografías (`H-14` y `storage_cleanup_queue`):** nunca se borra un objeto de `publication-photos` antes de confirmar `sync_publication_mutation`. Solo tras `applied_tombstone`, `already_deleted` o reemplazo `applied` (`previous_photo_path != null`) se encola en `storage_cleanup_queue` en SQLite y se ejecuta `remove([objectPath])` verificando que ninguna publicación activa local la referencie (`200`/`404` = éxito).
- **Pull incremental, resumen y aislamiento:** cursores por `<user_uuid>`, solapamiento de `60s` (`PAGE_SIZE = 50`) + resumen paginado `(id, updated_at, server_revision)` (`PAGE_SIZE = 200`) respetando `sync_outbox`; exclusión total de `dev-*` y `WidgetsBindingObserver` sin nuevas dependencias.

---

## 2. Matriz consolidada de escenarios y pruebas de integridad transaccional

| # | Problema / Categoría | Escenario | Mecanismo de protección | Resultado esperado y verificación |
| --- | --- | --- | --- | --- |
| 1 | **1. Idempotencia histórica (`<= 14d`)** | `M1` confirmada (`rev=3`), respuesta perdida, `> 500` mutaciones posteriores en otro dispositivo en 10 días y reintento de `M1` | Retención pura de `30 días` (`clock_timestamp()`) sin poda por conteo en `publication_mutation_log` | Devuelve `already_applied (applied=3, current=N_actual)` sin duplicar efectos; con `desired > in_flight` fija `base=3` forzando reconciliación segura |
| 2 | **1. Desconexión `> 14d` / `> 30d` (cliente honesto vs. modificado)** | `M1` despachada, respuesta perdida, `> 30d` de desconexión tras `M2` (`rev=4`). Caso A: app oficial. Caso B: cliente modificado con fecha falsificada | Caso A: guarda `14d` (`expired_mutation`). Caso B: `expected_server_revision <> server_revision` y cierre de escrituras directas | Caso A: `reconcile_required` bloqueando mutaciones hasta reconciliar. Caso B: RPC rechaza con `conflict_version (4)` y PostgREST directo rechaza con `42501` |
| 3 | **1. Borrador offline `> 14d` y `clock_timestamp()`** | Borrador offline 25 días (`first_dispatched_at IS NULL`), espera en `pg_advisory_xact_lock` y relojes `+2h` / `-20d` | `first_dispatched_at` fijado en primer envío real (`COALESCE`); `clock_timestamp()` posterior al lock | Borrador offline no expira; `server_now` refleja hora real sin espera de lock; desvíos calibran sesión y exigen `reconcileExpiredPublication` |
| 4 | **2. Seguridad de `publication_mutation_log` y propietario `postgres`** | Rol `authenticated` intenta acceso directo a `publication_mutation_log`, `ALTER`/`DROP` de la RPC, `SET ROLE postgres` u operar `p_id` ajeno | `OWNER TO postgres`, `ENABLE ROW LEVEL SECURITY` (sin `FORCE`), `REVOKE ALL`, `SET search_path = ''` y `v_row.owner_id = auth.uid()` | `42501 permission denied` en acceso directo al log y alteración de función/rol; `42501 FORBIDDEN_PUBLICATION_OWNER` sobre `p_id` ajeno |
| 5 | **2. Escrituras directas en `public.publications` (negativas y positivas)** | `authenticated`/`anon` intentan `POST`/`PATCH`/`DELETE`/`TRUNCATE` directos sobre `publications`, frente a flujo legítimo por `sync_publication_mutation` + pull `SELECT` + Storage `H-14` | `REVOKE INSERT, UPDATE, DELETE, TRUNCATE` + `DROP POLICY` de escritura + RPC `SECURITY DEFINER` | Escrituras directas fallan con `42501`; alta, subida `H-14`, edición, pull `SELECT` y tombstone vía RPC funcionan registrando `publication_mutation_log` |
| 6 | **2. Protección de `public.profiles` y cascadas `ON DELETE CASCADE` (negativas y positivas)** | (a) `authenticated` intenta borrar su propio perfil o el de otro usuario (`DELETE`/`TRUNCATE`); (b) intento de borrar fila en `public.profiles` mientras existe en `auth.users`; (c) eliminación legítima de cuenta en `auth.users` | `REVOKE DELETE, TRUNCATE` en `profiles` + `0` políticas `DELETE` + triggers `BEFORE DELETE` (`SECURITY DEFINER`) anclados a `auth.users` | (a) `42501 permission denied`; (b) aborta con `PROFILE_DELETE_FORBIDDEN_WHILE_AUTH_USER_EXISTS` conservando intactas publicaciones y `publication_mutation_log`; (c) al borrar `auth.users` la cascada limpia `profiles`, `publications` y `publication_mutation_log`, bloqueando lectura en Storage (`003`) |
| 7 | **3. Orden seguro de Storage (`storage_cleanup_queue`)** | `delete (expected=3)` frente a `rev=4`, fallo de red post-tombstone (`404` al reintentar) y reemplazo `foto_A -> foto_B` | RPC confirma antes de tocar Storage; cola diferida idempotente | `0` borrados en Storage ante conflicto; tombstones y `storage_cleanup_queue` conservan íntegramente su comportamiento previsto |
| 8 | **4. Carrera de inserción concurrente (`expected=0`)** | Dos RPC simultáneas sobre UUID inexistente (`M1 == M1`, `M1 <> M2`, `upsert M1` vs `delete M2`) | `pg_advisory_xact_lock` + `ON CONFLICT (id) DO NOTHING` + relectura `FOR UPDATE` | Cero errores `23505`; convergencia determinista en `already_applied`, `conflict_version` o tombstone terminal |
