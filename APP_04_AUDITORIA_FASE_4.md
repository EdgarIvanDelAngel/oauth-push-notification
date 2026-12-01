# App 04 — Auditoría de Arquitectura y Plan de Sincronización + FCM Backend (Fase 4)

**Proyecto:** `lost_found_oauth_fcm_app`  
**Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app`  
**Fecha:** 2026-11-30  
**Tipo:** Auditoría de solo lectura y propuesta arquitectónica (sin cambios de código, SQL ni despliegue)

---

## 1. Estado actual comprobado

- **Autenticación:** `SupabaseAuthSessionGateway` en [main.dart](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart#L52-L132) integra Google Sign-In nativo + Supabase Auth (`signInWithIdToken`, `currentUser`, `onAuthStateChange`, `signOut`). Validado físicamente en modo Testing.
- **FCM cliente:** `setupFcmTokenRegistration` en [main.dart](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart#L236-L265) obtiene el token FCM real vía `getToken()` y `onTokenRefresh`, maneja `onMessage`, `onMessageOpenedApp` y `getInitialMessage()`. Validado físicamente con envíos individuales desde Firebase Console.
- **Datos de negocio:** toda la persistencia (perfiles, publicaciones, fotos, conversaciones, mensajes, notificaciones y token FCM) reside **exclusivamente en SQLite local** (`lost_found.sqlite`, versión `2`) mediante [LostFoundStore](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/lost_found_store.dart#L10-L564).

---

## 2. Arquitectura y flujo de datos existentes

### 2.1 Esquema actual de SQLite (`lost_found.sqlite`, v2)

| Tabla | Clave primaria | Columnas y restricciones | Uso actual |
| --- | --- | --- | --- |
| `profiles` | `id TEXT` | `name`, `email`, `photo_url`, `auth_source`, `created_at` | Perfil activo o de desarrollo local |
| `session_meta` | `key TEXT` | `value TEXT` (`active_user_id`) | Puntero al usuario activo local |
| `publications` | `id TEXT` | `owner_id`, `owner_name`, `owner_email`, `kind`, `name`, `description`, `category`, `location`, `event_date`, `created_at`, `resolved_at`, `status`, `photo_path` | Catálogo local de objetos perdidos/encontrados |
| `threads` | `id TEXT` | `publication_id`, `publication_name`, `owner_id`, `owner_name`, `requester_id`, `requester_name`, `updated_at`, `last_message_preview`, `UNIQUE(publication_id, requester_id)` | Conversaciones 1:1 |
| `thread_messages` | `id TEXT` | `thread_id`, `sender_id`, `sender_name`, `content`, `created_at` | Mensajes privados por hilo |
| `notification_events` | `id TEXT` | `recipient_id`, `kind`, `title`, `body`, `target_route`, `dedup_key UNIQUE`, `created_at`, `read` | Historial local de alertas (coincidencias, estado, mensajes) |
| `fcm_tokens` | `user_id TEXT` | `token`, `updated_at` | Último token FCM local del usuario |

- **Relaciones:** no existen `FOREIGN KEY` declaradas en SQLite; la integridad y limpieza en cascada se realizan en código (`deleteOwned` borra `thread_messages`, `threads`, `notification_events` asociados y el archivo local en `lost_found_photos/`).
- **Repositorio y operaciones CRUD:** `LostFoundStore` centraliza todo el CRUD (`getActiveProfile`, `saveActiveProfile`, `clearActiveSession`, `saveFcmToken`, `list`, `save`, `updateOwnedPublication`, `updateStatus`, `deleteOwned`, `syncMatchNotifications`, `recordNotificationEvent`, `listNotificationsForUser`, `markNotificationRead`, `openOrCreateThread`, `listThreadsForUser`, `getAuthorizedThread`, `listMessages`, `sendThreadMessage`).
- **Datos que deben permanecer Offline-First:** `profiles`/`session_meta`, caché local de `publications` (e imágenes descargadas), `threads` y `thread_messages` del usuario, `notification_events` y una nueva cola local (`sync_outbox`) para encolar escrituras sin conexión.

### 2.2 Estado comprobado de Supabase en el proyecto

- **Comprobado en código:** `lib/main.dart` solo invoca `Supabase.initialize(...)` y `Supabase.instance.client.auth.*`. Existen **0** llamadas a `.from(...)`, `.rpc(...)` o `.storage`, **0** archivos `.sql`, **0** carpetas `supabase/` y **0** Edge Functions en el proyecto.
- **No verificable desde el repositorio:** no existe evidencia en los archivos locales de que en el proyecto remoto `lost-found-app` existan tablas PostgreSQL de negocio, políticas RLS, triggers, funciones ni buckets de Storage. Por tanto, **no se asume** su existencia remota.

### 2.3 Estado actual de FCM respecto a sincronización y envío

- `fcmDeviceToken` se asocia al `user_id` local en `fcm_tokens` (`user_id PRIMARY KEY`), lo que impide guardar múltiples dispositivos por usuario y no registra plataforma, `device_id`, estado activo ni expiración.
- `syncMatchNotifications()` y `sendThreadMessage()` solo insertan filas locales en `notification_events`; no envían notificaciones push remotas al otro usuario.

---

## 3. Diferencias entre SQLite actual y Supabase requerido

| Aspecto | SQLite actual (local) | Requerido en Supabase (remoto) |
| --- | --- | --- |
| Identidad | `owner_id` / `user_id` texto libre (`dev-...` o UUID Supabase) | `UUID` vinculado a `auth.users(id)` y validado con `auth.uid()` |
| Fotos | `photo_path` en almacenamiento privado del teléfono | Objeto en Supabase Storage (`storage_path` / URL firmada o pública controlada) |
| Integridad | Sin `FOREIGN KEY` ni RLS | `FOREIGN KEY` con `ON DELETE CASCADE`, índices y políticas RLS estrictas |
| Tokens FCM | 1 fila por `user_id` (`fcm_tokens`) | N dispositivos por usuario (`user_fcm_devices` con `device_id`, `platform`, `is_active`) |
| Notificaciones | Generadas solo en el dispositivo que escribe | Generadas/despachadas en servidor vía FCM HTTP v1 / Admin SDK |
| Conflictos | Sobrescritura local inmediata | `updated_at`, `version` o política *last-write-wins* / rechazo por permisos |

---

## 4. Componentes faltantes

1. **Esquema PostgreSQL + RLS + Storage** en Supabase (`profiles`, `publications`, `threads`, `thread_messages`, `notification_events`, `user_fcm_devices` y bucket `publication-photos`).
2. **Capa de sincronización y cola Offline-First** (`sync_outbox` en SQLite, estado `sync_status`, pull incremental por `updated_at`, subida/descarga de fotos).
3. **Gestión multi-dispositivo de tokens FCM** (identificador estable de instalación/dispositivo, upsert al iniciar sesión/rotar token y desactivación al hacer `signOut`).
4. **Backend seguro de envío FCM** (Edge Function o servicio backend con cuenta de servicio Firebase / HTTP v1, sin credenciales de servidor en Flutter).
5. **Motor remoto de eventos y deduplicación** (disparo ante nuevos mensajes y coincidencias usando `dedup_key` único en PostgreSQL para evitar envíos repetidos).

---

## 5. Riesgos técnicos y de seguridad

1. **Exposición de credenciales de servidor:** nunca debe incluirse `service_role` de Supabase ni la clave privada de Firebase Admin SDK en la app Flutter.
2. **Privacidad en chat y tokens:** sin RLS estricto en `threads`, `thread_messages`, `notification_events` y `user_fcm_devices`, cualquier usuario autenticado podría leer conversaciones ajenas o suplantar tokens.
3. **Rutas locales de imagen (`photo_path`):** guardar rutas del sistema de archivos local en PostgreSQL rompería la visualización en otros dispositivos.
4. **Tokens obsoletos o duplicados:** sin limpieza ante respuestas `UNREGISTERED` / `INVALID_ARGUMENT` de FCM ni desactivación en `signOut`, se enviarían notificaciones a dispositivos erróneos o inactivos.
5. **Tormenta de notificaciones duplicadas:** si cada cliente calcula coincidencias y solicita envíos push por su cuenta, se duplicarán alertas; la generación y deduplicación (`dedup_key`) debe centralizarse en el backend/BD.

---

## 6. Arquitectura objetivo propuesta

- **Identidad:** `Supabase Auth` (`auth.uid()`) como fuente única de identidad; los perfiles `local_dev` quedan excluidos de la sincronización remota.
- **Base de datos remota y Storage:** PostgreSQL en Supabase con RLS habilitado en todas las tablas (`owner_id = auth.uid()` para mutaciones de publicaciones; participación `owner_id = auth.uid() OR requester_id = auth.uid()` para `threads` y `thread_messages`; `user_id = auth.uid()` para `user_fcm_devices` y `notification_events`). Fotos en bucket privado/controlado `publication-photos`.
- **Almacenamiento local Offline-First:** SQLite conserva la copia local para lectura inmediata sin red y añade metadatos de sincronización (`updated_at`, `sync_status`, `deleted_at`) + tabla `sync_outbox` para reintentar altas, ediciones, cambios de estado y mensajes al recuperar conectividad.
- **Control de conflictos:** para `publications`, control optimista por `updated_at` / `version` y validación de propiedad por RLS; para `thread_messages` y `notification_events`, modelo *append-only* con `id` UUID generado en origen y `dedup_key` único.
- **Registro multi-dispositivo FCM:** tabla `user_fcm_devices(id, user_id, device_id, fcm_token, platform, is_active, updated_at)` con `UNIQUE(user_id, device_id)`. Al iniciar sesión o recibir `onTokenRefresh`, el cliente hace `upsert`; al ejecutar `signOut`, marca `is_active = false` (o elimina el registro del dispositivo actual).
- **Backend seguro FCM (HTTP v1):** Edge Function en Supabase (o microservicio) autenticada con secreto de Service Account de Firebase en variables de entorno del servidor. Al insertarse un mensaje en `thread_messages` o detectarse una coincidencia/cambio de estado en servidor:
  1. Inserta el evento en `notification_events` con `ON CONFLICT (dedup_key) DO NOTHING`.
  2. Solo si se insertó la fila nueva, consulta los `fcm_token` activos (`is_active = true`) del destinatario (excluyendo al emisor).
  3. Envía el push vía **FCM HTTP v1** con `data` (`targetRoute`, `thread_id` o `publication_id`) y marca `is_active = false` / elimina los tokens que FCM reporte como inválidos (`UNREGISTERED`).

---

## 7. Plan de implementación por fases pequeñas y verificables

### Fase 4A — Esquema SQL, Storage y RLS en Supabase
- **Alcance:** redactar migraciones SQL revisables para las 6 tablas remotas, índices, triggers `updated_at`, bucket `publication-photos` y políticas RLS.
- **Pruebas:** verificación de sintaxis SQL y pruebas de aislamiento RLS (usuario A no puede editar publicaciones ni leer chats/tokens de usuario B).

### Fase 4B — Registro multi-dispositivo de tokens FCM
- **Alcance:** evolucionar `fcm_tokens` local y crear repositorio remoto hacia `user_fcm_devices` (`upsert` al autenticar y `onTokenRefresh`, desactivación en `signOut`).
- **Pruebas:** pruebas unitarias de `upsert`/desactivación con gateway mockeado + validación en POCO M7 Pro 5G verificando fila en Supabase al iniciar y desactivación al cerrar sesión.

### Fase 4C — Sincronización de publicaciones y fotos Offline-First
- **Alcance:** añadir `sync_outbox` y `sync_status` en SQLite, repositorio remoto de `publications` + subida a Storage, y pull incremental.
- **Pruebas:** pruebas unitarias de cola offline y conflictos, más prueba física creando publicación sin red y verificando sincronización al reconectar.

### Fase 4D — Chat 1:1 remoto y sincronización en tiempo real
- **Alcance:** sincronizar `threads` y `thread_messages` con Supabase PostgreSQL + suscripción Realtime filtrada por participante, manteniendo respaldo SQLite.
- **Pruebas:** pruebas de autorización de hilo y envío entre dos cuentas Google reales en dispositivo/emulador.

### Fase 4E — Backend de envío FCM HTTP v1 y deduplicación
- **Alcance:** implementar Edge Function / servicio FCM HTTP v1 disparado por eventos de `thread_messages` y coincidencias/estado, con `dedup_key` y purga de tokens inválidos.
- **Pruebas:** pruebas de idempotencia (`dedup_key` repetido no reenvía push), limpieza de token inválido simulado y validación end-to-end entre dos dispositivos/cuentas (primer plano, segundo plano, app cerrada y apertura de `/chat/:threadId` y `/publication/:id`).
