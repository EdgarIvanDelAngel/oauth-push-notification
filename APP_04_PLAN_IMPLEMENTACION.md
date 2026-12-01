# Plan de Implementación y Cierre — App 04 (`lost_found_oauth_fcm_app`)

**Base:** Auditoría técnica de `lost_found_oauth_fcm_app` (análisis estático limpio y 5/5 pruebas automatizadas aprobadas).

---

## 1. Funcionalidades pendientes y correcciones necesarias

1. **Sincronización remota y backend (OAuth + Push reales entre dispositivos):**
   - Actualmente las publicaciones, chats y tokens FCM (`fcm_tokens`) se almacenan solo en SQLite local; falta un backend (p. ej. Supabase PostgreSQL + RLS + Edge Function) para sincronizar tokens FCM por usuario y disparar notificaciones push reales al crear mensajes de chat o coincidencias.
2. **Suscripción al ciclo de sesión OAuth (`onAuthStateChange`):**
   - Escuchar `Supabase.instance.client.auth.onAuthStateChange` en `LostFoundBloc` para manejar expiración de sesión o cierre remoto en tiempo de ejecución.
   - Diferenciar cancelación voluntaria del usuario en `GoogleSignIn.instance.authenticate()` frente a errores reales de red o configuración.
3. **Almacenamiento seguro de credenciales y manejo FCM en segundo plano:**
   - Evaluar `flutter_secure_storage` para almacenamiento cifrado de sesión/credenciales sensibles.
   - Completar `firebaseMessagingBackgroundHandler` (y considerar notificaciones locales del sistema si se envían mensajes `data-only` en primer/segundo plano).
4. **Configuración de credenciales externas (para pruebas físicas reales):**
   - Proveer `--dart-define=SUPABASE_URL`, `SUPABASE_ANON_KEY`, `GOOGLE_WEB_CLIENT_ID` (y `GOOGLE_IOS_CLIENT_ID` en iOS) junto con huellas SHA-1/SHA-256 en Google Cloud Console.
   - Agregar `google-services.json` (Android) / `GoogleService-Info.plist` (iOS) o parámetros `FIREBASE_*` por `--dart-define`.

---

## 2. Fases de trabajo propuestas

### Fase 1 — Endurecimiento de sesión OAuth y FCM en cliente (`COMPLETADA — APROBADA`)
- **Actividades realizadas:**
  - Suscripción de `LostFoundBloc` a `Supabase.instance.client.auth.onAuthStateChange` mediante `AuthSessionGateway` (cancelación en `close()`, guarda anti-ciclos `_isExplicitAuthInProgress` y `isClosed`).
  - Diferenciación de `GoogleSignInExceptionCode.canceled` frente a errores reales (`GoogleSignInException`, `AuthException`).
  - Cola de navegación diferida (`NotificationRouteQueued` / `NotificationRouteConsumed` y `pendingNotificationRoute`) junto con guarda `_dispatchedPendingRoute` y transición en `listenWhen` dentro de `_LostFoundHomeState` para conservar `/publication/:id` y `/chat/:threadId` sin duplicados.
- **Resultados comprobados:** `dart format lib test` (`0` errores), `flutter analyze` (`No issues found!`) y `flutter test` (**8 / 8** pruebas aprobadas: 5 originales + 2 de ciclo OAuth/BLoC + 1 de integración `LostFoundHome` con `GoRouter`). Dictamen en [`APP_04_REVISION_FASE_1.md`](APP_04_REVISION_FASE_1.md): **`APROBADA`**.

### Fase 2 — Configuración externa de Google OAuth y Firebase
- **Actividades:** Configurar proyecto Supabase (Google Provider), Google Cloud Console (Client IDs y SHA-1/SHA-256) y proyecto Firebase (`google-services.json` / `--dart-define=FIREBASE_*`) sin versionar secretos en Git.
- **Criterios de aceptación:** Inicio de sesión real con Google OAuth en dispositivo físico y obtención verificada de token FCM (`onRegistered`).

### Fase 3 — Emisión y validación física de Push Notifications
- **Actividades:** Implementar o conectar emisor backend/Edge Function para envío de push usando tokens registrados y probar recepción en primer plano, segundo plano y app cerrada en dispositivo Android físico (Android 13+ con permiso `POST_NOTIFICATIONS`).
- **Criterios de aceptación:** Recepción real de notificaciones en los 3 estados de la app y navegación directa a `/publication/:id` o `/chat/:threadId` al pulsarlas.

### Fase 4 — Validación final y cierre
- **Actividades:** Ejecutar `flutter analyze`, `flutter test`, compilar APK debug y documentar evidencias físicas reales.
- **Criterios de aceptación:** Suite de pruebas 100% aprobada, evidencias capturadas en dispositivo real y repositorio limpio sin secretos expuestos.
