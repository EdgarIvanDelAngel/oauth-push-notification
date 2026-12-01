# App 04 — Tercera Revisión Independiente de Seguridad SQL (Fase 4A)

**Proyecto:** `lost_found_oauth_fcm_app`  
**Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app`  
**Fecha:** 2026-11-30  
**Tipo:** Revisión técnica independiente de solo lectura (sin modificaciones ni ejecución remota)

**Archivos inspeccionados:**
- `supabase/migrations/001_initial_schema.sql`
- `supabase/migrations/002_rls_policies.sql`
- `supabase/migrations/003_storage_policies.sql`
- `APP_04_DISENO_BD_FASE_4A.md`
- `APP_04_REVISION_SEGURIDAD_SQL_FASE_4A.md`
- `APP_04_CORRECCIONES_FASE_4A.md`

---

## 1. Resumen ejecutivo

Los tres scripts SQL corregidos de la Fase 4A resuelven los siete hallazgos (`H-01` a `H-07`) de la revisión previa. El diseño relacional, las políticas RLS, la protección de columnas inmutables y las restricciones del bucket `publication-photos` son consistentes con el principio de mínimo privilegio y con el modelo Offline-First de SQLite.

Persisten únicamente observaciones menores no bloqueantes (principalmente el alcance de `UPDATE` en `threads` para Fase 4D, el orden de inserción previo a `SELECT` en Storage y la ausencia de ejecución en un motor PostgreSQL real).

**Veredicto final:** **APROBADA CON OBSERVACIONES**.

---

## 2. Revisión individual de los siete hallazgos (`H-01` a `H-07`)

| Hallazgo | Estado | Evaluación técnica |
| --- | --- | --- |
| **H-01** (Idempotencia y recuperación) | **Resuelto** | Cada script usa `BEGIN; ... COMMIT;` (rollback completo si falla), `IF NOT EXISTS` en tablas/índices/extensión, `CREATE OR REPLACE FUNCTION`, `DROP TRIGGER IF EXISTS` antes de `CREATE TRIGGER`, `DROP POLICY IF EXISTS` antes de `CREATE POLICY` y `ON CONFLICT (id) DO UPDATE` en `storage.buckets`. |
| **H-02** (Seguridad Storage `publication-photos`) | **Resuelto** | `publication_photos_select` vincula `storage.objects` con `public.publications` (`p.deleted_at IS NULL OR p.owner_id = auth.uid()`), impidiendo lectura de huérfanos o eliminados. `INSERT`/`UPDATE`/`DELETE` exigen `authenticated`, >= 2 carpetas y `(storage.foldername(name))[1] = auth.uid()::text`. |
| **H-03** (Inmutabilidad en `notification_events`) | **Resuelto** | `protect_notification_immutable_columns()` usa `IS DISTINCT FROM` sobre `id`, `recipient_id`, `kind`, `title`, `body`, `target_route`, `dedup_key` y `created_at`. Solo `read` y `read_at` son modificables por el destinatario (`recipient_id = auth.uid()`). |
| **H-04** (Privacidad de `owner_email` y FK a `profiles`) | **Resuelto con observación menor** | Se eliminó `owner_email` de `public.publications` (sin referencias residuales en SQL). La creación previa del perfil en `public.profiles(id = auth.uid())` queda documentada como precondición obligatoria del cliente antes de sincronizar. |
| **H-05** (`SET search_path` y privilegios) | **Resuelto** | Las 3 funciones PL/pgSQL declaran `SET search_path = public` y referencias calificadas `public.*`. Permanecen como `SECURITY INVOKER` (correcto: solo inspeccionan `NEW`/`OLD` sin elevar privilegios). |
| **H-06** (Identificadores locales `dev-...`) | **Resuelto** | `public.profiles.auth_source` exige `CHECK (auth_source = 'google_oauth')` y `id` es `uuid`, impidiendo en BD la entrada de IDs `dev-...`. Regla documentada en `001_initial_schema.sql`. |
| **H-07** (Índice `thread_messages(sender_id)`) | **Resuelto** | `idx_thread_messages_sender_id` añadido en `001_initial_schema.sql`; no duplica `idx_thread_messages_thread_created_at` y respalda `ON DELETE CASCADE` desde `profiles(id)`. |

---

## 3. Verificación de seguridad RLS, `auth.uid()` y `service_role`

- **Sin sesión (`anon`, `auth.uid() IS NULL`):**
  - `profiles`, `threads`, `thread_messages`, `notification_events`: todas sus políticas son `TO authenticated` y comparan contra `auth.uid()`, por lo que `anon` no tiene acceso alguno.
  - `publications`: `SELECT` permitido a `anon, authenticated` solo cuando `deleted_at IS NULL` (ya que `owner_id = NULL` evalúa a falso). Escritura bloqueada a `anon`.
- **Entre usuarios autenticados distintos:**
  - Ningún usuario puede insertar o editar publicaciones con `owner_id <> auth.uid()`.
  - Ningún usuario puede abrir una conversación suplantando a `requester_id` o `owner_id` (validado contra `public.publications` y `owner_id <> auth.uid()`).
  - Ningún usuario puede leer o enviar mensajes en conversaciones donde no participa (`EXISTS` sobre `threads` + `sender_id = auth.uid()`).
  - Ningún usuario puede insertar `notification_events` ni leer/marcar notificaciones ajenas.
- **`service_role`:** en Supabase, `service_role` omite RLS por diseño, lo que permitirá al futuro backend insertar `notification_events` y consultar tokens/perfiles sin abrir permisos a clientes.

---

## 4. Hallazgos adicionales y observaciones (no bloqueantes)

### [MEDIA — Evolutiva para Fase 4D] O-01: Alcance amplio de `UPDATE` en `threads`
- **Archivo y sección:** `supabase/migrations/002_rls_policies.sql`, política `threads_update_participants` (líneas `127–132`) y trigger `trg_threads_immutable_columns` (líneas `80–97`).
- **Escenario:** aunque `publication_id`, `owner_id` y `requester_id` son inmutables, cualquiera de los dos participantes podría ejecutar un `UPDATE` directo cambiando `owner_name`, `requester_name`, `publication_name` o `last_message_preview` sin haber enviado un mensaje real.
- **Recomendación:** aceptable para Fase 4A, pero en Fase 4D conviene actualizar `last_message_preview` y `updated_at` mediante trigger `AFTER INSERT ON public.thread_messages` (`SECURITY DEFINER`) y retirar/restringir el `UPDATE` directo de clientes sobre `threads`.

### [BAJA] O-02: Orden de subida a Storage con `upsert: true`
- **Archivo y sección:** `supabase/migrations/003_storage_policies.sql`, política `publication_photos_select` (líneas `23–36`).
- **Escenario:** si en Fase 4C el cliente intenta subir una fotografía con `upsert: true` antes de insertar la fila correspondiente en `public.publications`, `publication_photos_select` devolverá `false` porque la publicación aún no existe en PostgreSQL.
- **Recomendación:** en Fase 4C, insertar/sincronizar la fila en `public.publications` antes de subir o leer la fotografía en Storage (o subir con `upsert: false` para archivos nuevos con UUID único).

### [BAJA] O-03: Casteo `p.id::text` en `publication_photos_select`
- **Archivo y sección:** `supabase/migrations/003_storage_policies.sql`, línea `32`.
- **Escenario:** `p.id::text = (storage.foldername(name))[2]` evita errores de tipo `invalid input syntax for type uuid` si se consulta una ruta malformada, a costa de no usar el índice `uuid` de `publications(id)` en esa comparación.
- **Recomendación:** mantenerlo así por seguridad en Fase 4A o evaluar una función auxiliar segura de parseo UUID si el volumen de publicaciones crece.

### [BAJA] O-04: Referencia histórica en documentación previa
- **Archivo:** `APP_04_DISENO_BD_FASE_4A.md` (no modificado durante las correcciones de SQL).
- **Detalle:** menciona `owner_email` como heredado del esquema SQLite en el diseño previo; la fuente de verdad SQL (`001_initial_schema.sql`) ya lo omitió correctamente.

---

## 5. Resultado de idempotencia por migración

| Migración | Fallo parcial (recuperación) | Segunda ejecución tras éxito |
| --- | --- | --- |
| `001_initial_schema.sql` | Rollback completo vía `BEGIN; ... COMMIT;` | Idempotente (`IF NOT EXISTS`, `CREATE OR REPLACE`, `DROP TRIGGER IF EXISTS`) |
| `002_rls_policies.sql` | Rollback completo vía `BEGIN; ... COMMIT;` | Idempotente (`ENABLE ROW LEVEL SECURITY`, `CREATE OR REPLACE`, `DROP ... IF EXISTS`) |
| `003_storage_policies.sql` | Rollback completo vía `BEGIN; ... COMMIT;` | Idempotente (`ON CONFLICT DO UPDATE`, `DROP POLICY IF EXISTS`) |

---

## 6. Orden de ejecución recomendado y compatibilidad Supabase

1. `supabase/migrations/001_initial_schema.sql` (esquema `public`, extensión `pgcrypto`, `auth.users` FK).
2. `supabase/migrations/002_rls_policies.sql` (RLS sobre `public.*` y triggers).
3. `supabase/migrations/003_storage_policies.sql` (esquema `storage.buckets` / `storage.objects`; requiere ejecutar con rol administrativo de Supabase, p. ej. SQL Editor `postgres`, y depende de `public.publications` creada en `001`).

---

## 7. Limitaciones de validación y veredicto final

- **Limitación:** no se dispone de `psql`, `supabase` CLI ni `docker` en el entorno local; la verificación es estática y no sustituye la ejecución real en PostgreSQL/Supabase ni las pruebas RLS con dos usuarios autenticados.
- **Veredicto final:** **APROBADA CON OBSERVACIONES** — los scripts están listos para ejecutarse en orden (`001` → `002` → `003`) en Supabase cuando el usuario lo autorice.
