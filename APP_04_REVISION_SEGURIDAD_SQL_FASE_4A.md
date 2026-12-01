# App 04 — Segunda Revisión Técnica y de Seguridad SQL (Fase 4A)

**Proyecto:** `lost_found_oauth_fcm_app`  
**Archivos auditados:**
- `supabase/migrations/001_initial_schema.sql`
- `supabase/migrations/002_rls_policies.sql`
- `supabase/migrations/003_storage_policies.sql`
- `APP_04_DISENO_BD_FASE_4A.md`
- `lib/lost_found_store.dart` y `lib/lost_found_domain.dart`

**Fecha:** 2026-11-30  
**Tipo:** Revisión técnica y de seguridad de solo lectura (sin modificar scripts ni ejecutar SQL)

---

## 1. Alcance de la validación sintáctica

- Se verificó localmente la disponibilidad de herramientas (`Get-Command psql,supabase,docker`): **no** hay `psql`, `supabase` CLI ni `docker` instalados en el equipo.
- Por ello, la validación sintáctica es de **inspección estática manual** sobre DDL/DML PostgreSQL, tipos (`uuid`, `timestamptz`, `boolean`, `text`), triggers PL/pgSQL (`$$`), políticas RLS (`USING`, `WITH CHECK`), funciones de Supabase Storage (`storage.foldername(name)`) y compatibilidad con el modelo SQLite.
- La validación en motor PostgreSQL real deberá realizarse en un proyecto/rama de pruebas antes de aprobar en producción.

---

## 2. Resumen de cumplimiento de controles clave

| Control revisado | Estado | Observación |
| --- | --- | --- |
| Suplantación de propietario en `publications` | **Protegido** | `WITH CHECK (owner_id = auth.uid())` en `INSERT` y `UPDATE` |
| Suplantación al crear `threads` | **Protegido** | `requester_id = auth.uid()`, `owner_id <> auth.uid()` y `EXISTS` sobre `publications` verificando `owner_id` real y `deleted_at IS NULL` |
| Modificación de participantes en `threads` | **Protegido** | Trigger `trg_threads_immutable_columns` bloquea cambios a `publication_id`, `owner_id` y `requester_id` |
| Envío y lectura de `thread_messages` | **Protegido** | `SELECT` restringido a participantes del hilo; `INSERT` exige `sender_id = auth.uid()` y participación en el hilo |
| Acceso individual a `notification_events` | **Protegido** | `SELECT`/`UPDATE` solo para `recipient_id = auth.uid()`; `INSERT` bloqueado para clientes |
| Idempotencia ante migración interrumpida | **Requiere corrección** | `CREATE TRIGGER` y `CREATE POLICY` fallarán si se reejecutan tras fallo parcial |
| Exposición en Storage (`publication-photos`) | **Requiere ajuste** | `SELECT` abierto a todo el bucket incluye archivos huérfanos o de publicaciones con `deleted_at IS NOT NULL` |

---

## 3. Hallazgos clasificados por gravedad

### [ALTA] H-01 — Falta de idempotencia en `CREATE TRIGGER` y `CREATE POLICY`
- **Archivos involucrados:**
  - `001_initial_schema.sql` (líneas `30`, `66`, `93`: `CREATE TRIGGER trg_*_updated_at`)
  - `002_rls_policies.sql` (líneas `15–180`: `CREATE POLICY` y `CREATE TRIGGER`)
  - `003_storage_policies.sql` (líneas `22–63`: `CREATE POLICY`)
- **Problema:** PostgreSQL no soporta `CREATE TRIGGER IF NOT EXISTS` ni `CREATE POLICY IF NOT EXISTS`. Si una migración se interrumpe manualmente en SQL Editor y vuelve a ejecutarse, fallará por objeto duplicado.
- **Corrección recomendada:**
  - Anteponer `DROP TRIGGER IF EXISTS <nombre> ON <tabla>;` antes de cada `CREATE TRIGGER`.
  - Anteponer `DROP POLICY IF EXISTS "<nombre>" ON <tabla>;` antes de cada `CREATE POLICY`.
  - Envolver cada archivo en `BEGIN; ... COMMIT;` para atomicidad cuando se ejecute manualmente en SQL Editor.

### [MEDIA] H-02 — Lectura amplia en `publication-photos` (objetos eliminados o huérfanos)
- **Archivo involucrado:** `003_storage_policies.sql` (líneas `22–26`)
- **Fragmento:**
  ```sql
  CREATE POLICY "publication_photos_select"
    ON storage.objects
    FOR SELECT
    TO anon, authenticated
    USING (bucket_id = 'publication-photos');
  ```
- **Problema:** permite que cualquier usuario (`anon` o `authenticated`) consulte objetos del bucket incluso si la publicación fue eliminada lógicamente (`deleted_at IS NOT NULL`) o si la carga quedó huérfana.
- **Corrección recomendada:** vincular la lectura con publicaciones visibles:
  ```sql
  USING (
    bucket_id = 'publication-photos'
    AND EXISTS (
      SELECT 1
      FROM public.publications p
      WHERE p.id::text = (storage.foldername(name))[2]
        AND p.owner_id::text = (storage.foldername(name))[1]
        AND (p.deleted_at IS NULL OR p.owner_id = auth.uid())
    )
  )
  ```
  *(Nota: esto requiere que en Fase 4C el cliente cree primero la fila en `publications` o suba la foto inmediatamente junto con ella; el propietario siempre podrá acceder si `p.owner_id = auth.uid()`).*

### [MEDIA] H-03 — `notification_events`: columnas `title`, `body` y `created_at` editables por el destinatario
- **Archivo involucrado:** `002_rls_policies.sql` (líneas `150–162`, `protect_notification_immutable_columns`)
- **Problema:** el trigger bloquea cambios en `recipient_id`, `kind`, `dedup_key` y `target_route`, pero permite que el destinatario modifique `title`, `body` o `created_at` mediante `UPDATE`.
- **Corrección recomendada:** extender el trigger para exigir también que `NEW.id = OLD.id`, `NEW.title = OLD.title`, `NEW.body = OLD.body` y `NEW.created_at = OLD.created_at` (dejando editables únicamente `read` y `read_at`).

### [MEDIA] H-04 — Privacidad de `owner_email` y dependencia de `profiles`
- **Archivo involucrado:** `001_initial_schema.sql` (líneas `20`, `38–40`)
- **Problema:**
  1. `publications` incluye `owner_email` y `publications_select_visible` expone la tabla a `anon, authenticated`; si el cliente sincroniza correos reales en `owner_email`, quedarían expuestos públicamente.
  2. Todas las tablas referencian `public.profiles(id)` con `FOREIGN KEY`. Si el usuario se autentica en `auth.users` pero aún no existe su fila en `public.profiles`, fallarán los `INSERT` en `publications` o `threads`.
- **Corrección recomendada:**
  1. No enviar el correo real en `publications.owner_email` al sincronizar (o restringir su uso) y evaluar un trigger `on_auth_user_created` sobre `auth.users` o un `upsert` obligatorio de `profiles` al iniciar sesión antes de sincronizar.

### [BAJA] H-05 — Funciones PL/pgSQL sin `SET search_path = public`
- **Archivos involucrados:** `001_initial_schema.sql` (línea `8`) y `002_rls_policies.sql` (líneas `68`, `150`)
- **Problema:** `set_updated_at()`, `protect_thread_immutable_columns()` y `protect_notification_immutable_columns()` no fijan `SET search_path = public` (advertencia estándar del linter de seguridad de Supabase).
- **Corrección recomendada:** añadir `SET search_path = public` en la definición de cada función.

### [BAJA] H-06 — Compatibilidad con IDs locales `dev-...` de SQLite
- **Archivo involucrado:** `001_initial_schema.sql` (líneas `20`, `24–25`) y `lib/main.dart` (línea `685`)
- **Problema:** los perfiles locales de desarrollo usan IDs con formato `dev-...`, incompatibles con `uuid` en PostgreSQL.
- **Corrección recomendada:** documentar y asegurar en Fase 4B/4C que la sincronización remota rechace cualquier registro con `auth_source = 'local_dev'` o `id` no-UUID, y restringir en remoto `auth_source` si no se desea admitir `'local_dev'` en PostgreSQL.

### [BAJA] H-07 — Índice adicional para `thread_messages(sender_id)`
- **Archivo involucrado:** `001_initial_schema.sql` (líneas `99–109`)
- **Problema:** si se elimina un usuario en `profiles` (`ON DELETE CASCADE`), `thread_messages(sender_id)` no tiene índice propio.
- **Corrección recomendada:** añadir `CREATE INDEX IF NOT EXISTS idx_thread_messages_sender_id ON public.thread_messages (sender_id);`.

---

## 4. Veredicto

**VEREDICTO: APROBACIÓN CONDICIONADA A CORRECCIONES MENORES / MEDIAS (NO EJECUTAR TAL COMO ESTÁN).**

Los controles centrales de RLS (propiedad de publicaciones, participación en hilos/mensajes, protección contra suplantación y aislamiento de notificaciones) son sólidos, pero se recomienda aplicar **H-01** (idempotencia + transacciones), **H-02** (acotar lectura en `publication-photos`), **H-03** (inmutabilidad completa de contenido en `notification_events`) y **H-05** (`SET search_path = public`) antes de ejecutar las migraciones en Supabase.

---

## 5. Orden seguro de ejecución (tras aplicar correcciones y recibir autorización)

1. `supabase/migrations/001_initial_schema.sql` (tablas, restricciones, índices y `set_updated_at()`).
2. `supabase/migrations/002_rls_policies.sql` (habilitación de RLS, triggers de inmutabilidad y políticas por tabla).
3. `supabase/migrations/003_storage_policies.sql` (creación del bucket `publication-photos` y políticas en `storage.objects`).
4. Validación inmediata en Supabase con 2 usuarios autenticados de prueba (lectura pública, bloqueo de edición cruzada, aislamiento de chat/notificaciones y carga/lectura en Storage).
