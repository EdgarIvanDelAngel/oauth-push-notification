# App 04 — Correcciones de Scripts SQL (Fase 4A)

**Proyecto:** `lost_found_oauth_fcm_app`  
**Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app`  
**Fecha:** 2026-11-30  
**Archivos SQL modificados:**
- [001_initial_schema.sql](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/supabase/migrations/001_initial_schema.sql)
- [002_rls_policies.sql](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/supabase/migrations/002_rls_policies.sql)
- [003_storage_policies.sql](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/supabase/migrations/003_storage_policies.sql)

---

## 1. Correcciones aplicadas por hallazgo

| Hallazgo | Gravedad | Archivo(s) | Corrección aplicada | Justificación técnica |
| --- | --- | --- | --- | --- |
| **H-01** | ALTA | `001`, `002`, `003` | Se envolvió cada script en `BEGIN; ... COMMIT;`, se añadió `DROP TRIGGER IF EXISTS` antes de cada `CREATE TRIGGER` (`3` en `001`, `2` en `002`) y `DROP POLICY IF EXISTS` antes de cada `CREATE POLICY` (`14` en `002`, `4` en `003`). | Garantiza atomicidad por migración y permite reintentar una migración interrumpida sin errores de duplicado ni ocultar errores de DDL. |
| **H-02** | MEDIA | `003` | Se actualizó `publication_photos_select` para exigir `array_length(storage.foldername(name), 1) >= 2` y `EXISTS` sobre `public.publications` verificando `p.id::text = (storage.foldername(name))[2]`, `p.owner_id::text = (storage.foldername(name))[1]` y `(p.deleted_at IS NULL OR p.owner_id = auth.uid())`. | Evita lectura indiscriminada de archivos huérfanos o de publicaciones eliminadas lógicamente (`deleted_at IS NOT NULL`), manteniendo intacta la escritura restringida al propietario. |
| **H-03** | MEDIA | `002` | Se amplió `protect_notification_immutable_columns()` para bloquear también cambios en `id`, `title`, `body` y `created_at` usando `IS DISTINCT FROM`, permitiendo modificar únicamente `read` y `read_at`. | Impide que el destinatario altere el contenido o metadatos de una notificación, sin afectar inserciones del backend/`service_role`. |
| **H-04** | MEDIA | `001` | Se eliminó `owner_email` de `public.publications` y se documentó en cabecera la regla de `upsert` previo obligatorio de `public.profiles(id = auth.uid())` antes de sincronizar registros dependientes. | Evita exposición pública de correos electrónicos en `publications` (el contacto se realiza vía `threads`) y previene fallos de FK sin introducir aún triggers sobre `auth.users`. |
| **H-05** | BAJA | `001`, `002` | Se añadió `SET search_path = public` en `set_updated_at()`, `protect_thread_immutable_columns()` y `protect_notification_immutable_columns()`, con referencias calificadas `public.*`. | Elimina el riesgo de resolución ambigua de esquemas (*search_path mutable*). |
| **H-06** | BAJA | `001` | Se restringió `public.profiles.auth_source` a `CHECK (auth_source = 'google_oauth')` y se documentó en cabecera que los IDs locales `dev-...` permanecen exclusivamente en SQLite. | Bloquea en base de datos la inserción accidental de perfiles locales de desarrollo sin afectar el soporte Offline-First en SQLite. |
| **H-07** | BAJA | `001` | Se agregó `CREATE INDEX IF NOT EXISTS idx_thread_messages_sender_id ON public.thread_messages (sender_id);`. | Optimiza eliminaciones en cascada desde `profiles(id)` y consultas por remitente. |

---

## 2. Validaciones realizadas y resultados

| Validación | Resultado | Detalle |
| --- | --- | --- |
| Balanceo sintáctico (`001`, `002`, `003`) | **Aprobada** | `001`: paréntesis `74/74`, `$$` `2`; `002`: `55/55`, `$$` `4`; `003`: `36/36`, `$$` `0`. |
| Idempotencia y transacciones (`BEGIN/COMMIT`, `DROP ... IF EXISTS`) | **Aprobada** | `tx=1/1` en los 3 archivos; `trg=3/3` (`001`), `trg=2/2` (`002`); `pol=14/14` (`002`), `pol=4/4` (`003`). |
| `SET search_path = public` en funciones PL/pgSQL | **Aprobada** | `1/1` en `001`, `2/2` en `002`. |
| Eliminación de columna `owner_email` en `publications` | **Aprobada** | Columna eliminada de `CREATE TABLE public.publications`. |
| Aislamiento de cambios (`git status -s`) | **Aprobada** | Sin modificaciones en `lib/`, `android/`, `pubspec.yaml` ni configuración externa. |
| Ejecución en motor PostgreSQL / Supabase | **No ejecutada** | No existe `psql`, `supabase` CLI ni `docker` instalados en el equipo; validación estrictamente estática. |

---

## 3. Limitaciones y hallazgos abiertos

1. **Validación sintáctica estática únicamente:** al no contar con motor PostgreSQL local (`psql` / `docker`), la ejecución real de los tres scripts y de `storage.foldername(name)` queda pendiente hasta su ejecución autorizada en Supabase.
2. **Orden de carga en Storage (Fase 4C):** con `H-02` aplicado, el cliente deberá crear la fila en `public.publications` antes de solicitar la descarga pública/anónima de su fotografía (el propietario siempre podrá leerla si la fila existe, incluso antes de publicar o si está marcada con `deleted_at`).
3. **Pruebas RLS en vivo:** la verificación con dos usuarios autenticados reales queda abierta hasta la ejecución autorizada en el proyecto `lost-found-app`.

---

## 4. Veredicto final

**VEREDICTO: APROBADA CON OBSERVACIONES** (validación estática completa sin errores; aprobación definitiva en ejecución sujeta a correr las migraciones y pruebas RLS reales en Supabase cuando el usuario lo autorice).
