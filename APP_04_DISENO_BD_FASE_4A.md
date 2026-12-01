# App 04 — Diseño de Base de Datos PostgreSQL, RLS y Storage (Fase 4A)

**Proyecto:** `lost_found_oauth_fcm_app`  
**Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app`  
**Fecha:** 2026-11-30  
**Veredicto (tercera revisión):** **APROBADA CON OBSERVACIONES** *(corresponde únicamente a revisión estática; todavía no existe validación mediante ejecución real en PostgreSQL/Supabase; pendiente de autorización para ejecución remota en `lost-found-app`)*.

---

## 1. Archivos generados

1. [001_initial_schema.sql](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/supabase/migrations/001_initial_schema.sql): esquema relacional (`profiles`, `publications`, `threads`, `thread_messages`, `notification_events`), restricciones, índices (incluido `idx_thread_messages_sender_id`) y trigger `set_updated_at()`.
2. [002_rls_policies.sql](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/supabase/migrations/002_rls_policies.sql): habilitación de RLS en las 5 tablas, políticas de acceso y triggers de inmutabilidad de propietarios/participantes y notificaciones.
3. [003_storage_policies.sql](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/supabase/migrations/003_storage_policies.sql): definición del bucket `publication-photos` y políticas de acceso en `storage.objects`.

Todas las migraciones incluyen bloques `BEGIN; ... COMMIT;`, cláusulas idempotentes (`IF NOT EXISTS`, `CREATE OR REPLACE`, `DROP TRIGGER IF EXISTS`, `DROP POLICY IF EXISTS`, `ON CONFLICT DO UPDATE`) y funciones PL/pgSQL `SECURITY INVOKER` con `SET search_path = public`.

---

## 2. Tablas, relaciones y compatibilidad con SQLite

El diseño parte del modelo actual en [lost_found_store.dart](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/lost_found_store.dart) y [lost_found_domain.dart](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/lost_found_domain.dart):

| Tabla PostgreSQL | PK | Relaciones (`FOREIGN KEY`) | Campos clave y reglas aplicadas |
| --- | --- | --- | --- |
| `public.profiles` | `id uuid` | `auth.users(id) ON DELETE CASCADE` | `auth_source = 'google_oauth'`, `updated_at` |
| `public.publications` | `id uuid` | `owner_id -> profiles(id) ON DELETE CASCADE` | **Sin correo del propietario** (`owner_name` únicamente); `updated_at` y `deleted_at` para pull incremental y borrado lógico Offline-First |
| `public.threads` | `id uuid` | `publication_id -> publications(id)`, `owner_id -> profiles(id)`, `requester_id -> profiles(id)` (`ON DELETE CASCADE`) | `created_at`, `threads_distinct_participants` y `UNIQUE(publication_id, requester_id)` |
| `public.thread_messages` | `id uuid` | `thread_id -> threads(id)`, `sender_id -> profiles(id)` (`ON DELETE CASCADE`) | `content` no vacío (`CHECK`) e índice `idx_thread_messages_sender_id` |
| `public.notification_events` | `id uuid` | `recipient_id -> profiles(id) ON DELETE CASCADE` | `dedup_key UNIQUE` y `read_at` para evitar alertas repetidas en backend FCM |

### Reglas de privacidad, integridad y compatibilidad

- **Privacidad en publicaciones:** el correo real del propietario **no se almacena ni se expone** en `public.publications`; el contacto entre usuarios se realiza exclusivamente mediante conversaciones privadas (`public.threads`).
- **Precondición de perfil (`public.profiles`):** antes de insertar o sincronizar publicaciones, conversaciones o mensajes, el cliente debe crear o actualizar (`upsert`) la fila del usuario autenticado en `public.profiles(id = auth.uid())` para satisfacer las claves foráneas.
- **Identificadores locales (`dev-...`):** los perfiles `local_dev` permanecen exclusivamente en SQLite y nunca deben enviarse a PostgreSQL (`auth_source = 'google_oauth'` y PK `uuid` lo impiden en remoto).
- **Offline-First y `sync_outbox`:** todas las tablas usan PK `uuid` (`DEFAULT gen_random_uuid()`), permitiendo generación de `UUID v4` sin conexión.
- **Deduplicación FCM:** `notification_events.dedup_key` es `UNIQUE` en PostgreSQL. *(La tabla multi-dispositivo `user_fcm_devices` corresponde a la Fase 4B).*

---

## 3. Políticas RLS (`002_rls_policies.sql`)

| Tabla | `SELECT` | `INSERT` | `UPDATE` | `DELETE` |
| --- | --- | --- | --- | --- |
| `profiles` | Propio usuario (`id = auth.uid()`) | Propio usuario (`id = auth.uid()`) | Propio usuario (`id = auth.uid()`) | No habilitado (cascada desde `auth.users`) |
| `publications` | Público (`anon`, `authenticated`) si `deleted_at IS NULL`, o propio (`owner_id = auth.uid()`) | `owner_id = auth.uid()` | `owner_id = auth.uid()` (`USING` + `WITH CHECK`) | `owner_id = auth.uid()` |
| `threads` | Solo participantes (`owner_id = auth.uid() OR requester_id = auth.uid()`) | Solo `requester_id = auth.uid()`, `owner_id <> auth.uid()` y verificando `owner_id` real de `publications` | Solo participantes; trigger impide alterar `publication_id`, `owner_id` o `requester_id` | Cascada desde `publications` / `profiles` |
| `thread_messages` | Solo participantes del `thread` | Solo `sender_id = auth.uid()` y participante del `thread` | No permitido (inmutable) | Cascada desde `threads` |
| `notification_events` | Solo destinatario (`recipient_id = auth.uid()`) | Solo backend / `service_role` (bloqueado para clientes) | Solo destinatario (`read` / `read_at`); trigger bloquea cambios en `id`, `recipient_id`, `kind`, `title`, `body`, `target_route`, `dedup_key` y `created_at` | Cascada desde `profiles` |

---

## 4. Bucket de Storage `publication-photos` (`003_storage_policies.sql`)

- **Bucket:** `publication-photos` (`public = false`).
- **Límites:** máximo **5 MB** (`5242880` bytes) por archivo y formatos permitidos `image/jpeg`, `image/png`, `image/webp`.
- **Convención de ruta:** `{owner_id}/{publication_id}/{archivo}.{ext}`.
- **Permisos en `storage.objects`:**
  - `SELECT`: restringido mediante `EXISTS` sobre `public.publications` verificando `p.id::text = (storage.foldername(name))[2]`, `p.owner_id::text = (storage.foldername(name))[1]` y `(p.deleted_at IS NULL OR p.owner_id = auth.uid())`, evitando acceso a archivos huérfanos o de publicaciones eliminadas.
  - `INSERT` / `UPDATE` / `DELETE`: exclusivamente `authenticated` cuando `(storage.foldername(name))[1] = auth.uid()::text` y la ruta incluye al menos 2 carpetas (`{user_id}/{publication_id}/...`).

---

## 5. Observaciones evolutivas para fases posteriores

1. **Fase 4C (orden de carga en Storage):** crear/sincronizar primero la fila remota en `public.publications` antes de subir fotografías con `upsert: true`, ya que `publication_photos_select` exige la existencia previa de la publicación.
2. **Storage (rendimiento de `p.id::text`):** la comparación `p.id::text = (storage.foldername(name))[2]` protege contra errores de casteo UUID ante rutas malformadas, pero impide usar directamente el índice PK de `publications(id)`; si el volumen crece, evaluar una función auxiliar segura de parseo UUID.
3. **Fase 4D (`threads` y `last_message_preview`):** evaluar un trigger `AFTER INSERT ON public.thread_messages` (`SECURITY DEFINER`) para actualizar `last_message_preview` y los metadatos derivados del hilo, retirando o acotando el `UPDATE` directo de clientes sobre `threads`.

---

## 6. Orden definitivo de migraciones y validación pendiente

**Orden definitivo de ejecución (cuando se autorice):**
1. `supabase/migrations/001_initial_schema.sql`
2. `supabase/migrations/002_rls_policies.sql`
3. `supabase/migrations/003_storage_policies.sql`

**Limitación vigente:** la aprobación actual (`APROBADA CON OBSERVACIONES`) corresponde exclusivamente a revisión estática; todavía **no** existe validación mediante ejecución real en PostgreSQL/Supabase ni pruebas RLS en vivo con dos usuarios autenticados.
