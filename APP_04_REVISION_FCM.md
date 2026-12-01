# App 04 — Revisión final de Firebase Cloud Messaging (FCM)

**Proyecto:** `lost_found_oauth_fcm_app`  
**Paquete Android:** `com.edgar.lostfound` (`versionCode=1`, `versionName=1.0.0`)  
**Dispositivo físico validado:** POCO M7 Pro 5G (`DYT46HZPGAYHY96L`)  
**Fecha:** 2026-11-30  

---

## 1. Resumen ejecutivo

La integración cliente de **Firebase Cloud Messaging (FCM)** en Android quedó validada en dispositivo físico para obtención de token FCM real, recepción en primer plano, recepción en segundo plano y apertura tras cierre desde recientes mediante envío individual desde Firebase Console.

Quedan pendientes la **sincronización remota del token**, el **backend de envío automático** (por coincidencias o mensajes de chat) y pruebas adicionales fuera del alcance actual (como detención forzada de Android o iOS/APNs).

---

## 2. Estado de la implementación FCM

### 2.1 Inicialización y registro de token (`lib/main.dart`)

- **Inicialización de Firebase Core y handler en segundo plano:**
  - `main()` ejecuta `Firebase.initializeApp(...)` (por `FirebaseOptions` si se definen vía `--dart-define` o usando `android/app/google-services.json`), establece `firebaseReady = true` y registra `FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler)`.
  - Los errores de inicialización se registran con `debugPrint` sin silenciarse.
- **Obtención y actualización del token FCM (`firebase_messaging: ^17.1.0`):**
  - Se distingue correctamente entre **Firebase Installation ID (FID)** (`register()` / `onRegistered`) y el **token de registro FCM** (`getToken()` / `onTokenRefresh`).
  - `setupFcmTokenRegistration` (vía `FcmTokenGateway` / `FirebaseFcmTokenGateway`) solicita permisos con `requestPermission()`, escucha `onTokenRefresh` (evento `onNewToken` en Android) y consulta el token actual con `getToken()`.
  - Los errores en permisos, `getToken()` y `onTokenRefresh` se registran con `debugPrint` sin bloquear la app y sin imprimir tokens completos, FID, claves ni credenciales.

### 2.2 Persistencia local del token (`lib/lost_found_store.dart`)

- Al recibir un token no vacío, `_handleFcmToken` actualiza `fcmDeviceToken` en memoria y, si hay usuario autenticado (`bloc.state.currentUser?.id`), lo guarda en SQLite mediante `LostFoundStore.saveFcmToken(userId, token)`.
- En `LostFoundBloc`, al restaurar sesión o iniciar sesión, si `fcmDeviceToken != null`, también se persiste en `fcm_tokens`.
- La tabla local `fcm_tokens` (`user_id TEXT PRIMARY KEY, token TEXT NOT NULL, updated_at TEXT NOT NULL`) conserva un registro por `user_id` usando `ConflictAlgorithm.replace`.
- En compilaciones Debug (`kDebugMode == true`), la pestaña **Notificaciones** incluye el botón `Copiar token FCM (Debug)` para copiar `fcmDeviceToken` al portapapeles sin exponerlo en logs ni en compilaciones Release.

### 2.3 Manejo de notificaciones y navegación (`onMessage`, `onMessageOpenedApp`, `getInitialMessage`)

- **`FirebaseMessaging.onMessage` (primer plano):** muestra un `SnackBar` mediante `rootMessengerKey` con el título y cuerpo del mensaje; si `routeFromRemoteMessage(message)` resuelve `/chat/:threadId` o `/publication/:id`, incluye la acción `Abrir` para encolar `NotificationRouteQueued(target)`.
- **`FirebaseMessaging.onMessageOpenedApp` (segundo plano):** al tocar una notificación mientras la app permanece en segundo plano, extrae la ruta con `routeFromRemoteMessage(message)` y encola `NotificationRouteQueued(target)`.
- **`FirebaseMessaging.instance.getInitialMessage()` (arranque en frío / cerrada desde recientes):** al abrir la app desde una notificación, extrae `routeFromRemoteMessage(initialMsg)` y encola `NotificationRouteQueued(initialRoute)`, respetando la espera de inicialización y autenticación en `_LostFoundHomeState` + `GoRouter`.

---

## 3. Resultados de pruebas físicas (POCO M7 Pro 5G)

| Escenario | Resultado | Observación |
| --- | --- | --- |
| Obtención y copia de token FCM real | **Exitoso** | Token FCM obtenido vía `getToken()` y copiado con `Copiar token FCM (Debug)` |
| Envío individual desde Firebase Console | **Exitoso** | Entrega confirmada hacia el dispositivo físico |
| Primer plano (`onMessage`) | **Exitoso** | Mensaje recibido y mostrado mediante `SnackBar` |
| Segundo plano | **Exitoso** | Notificación recibida en Android |
| Aplicación cerrada desde recientes (`getInitialMessage`) | **Exitoso** | Notificación recibida y apertura correcta de la app al tocarla |
| Detención forzada (`Force Stop` en Ajustes de Android) | **No probado** | No ejecutado ni afirmado en esta validación |

---

## 4. Limitaciones pendientes

1. **Sin sincronización remota del token:** `fcm_tokens` solo existe en SQLite local; el token aún no se envía ni actualiza en Supabase ni en un servidor remoto, ni se revoca/desasocia remotamente al cerrar sesión.
2. **Sin backend de envío automático:** No existe todavía un servicio remoto (por ejemplo Edge Function o servidor) que envíe notificaciones push al crear publicaciones coincidentes o mensajes en `/chat/:threadId`.
3. **Modelo local 1:1 usuario-token:** La tabla local `fcm_tokens` usa `user_id` como clave primaria; en el backend remoto será necesario soportar múltiples dispositivos por usuario y depurar tokens expirados/inválidos.
4. **Cobertura pendiente en dispositivo:** No se probó el estado de **detención forzada (`Force Stop`)** de Android, ni el enrutamiento real desde Firebase Console con payload `data` (`targetRoute`, `thread_id`, `publication_id`) con sesión autenticada y sin sesión, ni plataforma iOS/APNs.
5. **Mecanismo temporal de depuración:** El botón `Copiar token FCM (Debug)` está protegido por `kDebugMode`, pero debe evaluarse su permanencia o retiro antes de la entrega final.
