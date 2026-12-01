# Auditoría Funcional y de Seguridad — App 04 (`lost_found_oauth_fcm_app`)

**Ruta auditada:** `C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app`  
**Tipo:** Auditoría técnica de solo lectura (sin modificar código, dependencias, configuración ni ejecutar autenticaciones o envíos reales).  
**Estado general:** **Implementada parcialmente para entorno productivo** — la lógica local (SQLite, publicaciones, coincidencias, chat 1:1 y enrutamiento de notificaciones) está implementada y probada; la autenticación Google OAuth 2.0 y Firebase Cloud Messaging (FCM) están integrados en cliente pero **pendientes de credenciales externas**, y **no existe backend remoto ni sincronización de tokens FCM entre dispositivos**.

---

## 1. Matriz de funcionalidades

| Área | Funcionalidad | Estado | Respaldo en código / pruebas | Observaciones |
|---|---|---|---|---|
| **OAuth** | Inicio de sesión con Google OAuth 2.0 + Supabase | **Implementada (requiere credenciales)** | [`_onSignInGoogle`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart#L377-L435) | Usa `GoogleSignIn.instance.authenticate()` + `Supabase.auth.signInWithIdToken`. Requiere `SUPABASE_URL`, `SUPABASE_ANON_KEY` y `GOOGLE_WEB_CLIENT_ID`. |
| **OAuth** | Registro e inicio local de desarrollo | **Implementada (solo dev)** | [`_onSignInLocal`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart#L437-L470) | Bloqueada en `kReleaseMode` y cuando Supabase + Google Web Client ID están configurados (`allowLocalDevProfiles`). |
| **OAuth** | Redirección URI / Deep Link | **Implementada para contenido** | [`routeFromUri`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart#L69-L79), [`AndroidManifest.xml`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/android/app/src/main/AndroidManifest.xml#L33-L39) | Esquema `lostfound://app/publication/...` y `/chat/...`. Google OAuth usa `idToken` nativo (no requiere redirect web). |
| **OAuth** | Restauración y renovación de sesión / tokens | **Implementada y probada con mock (pendiente en vivo)** | [`_onInitialize`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart), [`LostFoundBloc`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart) (`onAuthStateChange`) | `LostFoundBloc` se suscribe a `AuthSessionGateway.onAuthStateChange` (con cancelación en `close()` y guarda anti-ciclos) para sincronizar expiración/cierre remoto. |
| **OAuth** | Persistencia segura de credenciales | **Implementada parcialmente** | `supabase_flutter` + `LostFoundStore` (`profiles`) | Supabase persiste sesión en almacenamiento estándar (`SharedPreferences`), no en almacenamiento cifrado (`flutter_secure_storage`). |
| **OAuth** | Cierre de sesión | **Implementada y comprobable** | `_onSignOut` (`AuthSessionGateway.signOut`) | Ejecuta `GoogleSignIn.instance.signOut()`, `Supabase.auth.signOut()` y limpia sesión local. |
| **OAuth** | Manejo de errores y cancelaciones | **Implementada y probada con mock** | `_onSignInGoogle` (`GoogleSignInExceptionCode.canceled`) | Diferencia `GoogleSignInExceptionCode.canceled` (sin error técnico) de errores reales (`GoogleSignInException`, `AuthException`). |
| **FCM** | Inicialización Firebase y permisos | **Implementada (requiere credenciales)** | [`main`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart#L149-L169), [`_setupFcmAfterStartup`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart#L81-L92) | Solicita `requestPermission()` y ejecuta `register()` de forma asíncrona tras `runApp()`. |
| **FCM** | Administración y envío de token al backend | **Implementada parcialmente (solo local)** | [`_setupFcmAfterStartup`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart#L83-L90), [`LostFoundStore`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/lost_found_store.dart#L90-L96) | Guarda el token únicamente en SQLite local (`fcm_tokens`). **No existe backend remoto** que reciba el token para enviar push entre usuarios. |
| **FCM** | Recepción en primer plano | **Implementada (banner in-app)** | [`_setupFcmAfterStartup`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart#L100-L115) | Muestra `SnackBar` mediante `rootMessengerKey` con botón `'Abrir'` si hay ruta válida. |
| **FCM** | Recepción en segundo plano / app cerrada | **Implementada parcialmente** | [`firebaseMessagingBackgroundHandler`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart#L44-L47), `onMessageOpenedApp`, `getInitialMessage` | El handler en segundo plano está vacío (solo recibe payloads con bloque `notification` del sistema; mensajes `data-only` no generan alerta local). |
| **FCM** | Navegación al pulsar notificación | **Implementada y probada (BLoC + widget)** | [`routeFromRemoteMessage`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart), `NotificationRouteQueued` / `NotificationRouteConsumed`, `_LostFoundHomeState` | Resuelve `/chat/:id` y `/publication/:id`; conserva rutas pendientes durante inicialización o sin sesión (para `/chat/`), evitando navegaciones duplicadas (`8/8` pruebas aprobadas). |
| **Core** | CRUD publicaciones, fotos, filtros, coincidencias y chat 1:1 | **Implementada y probada** | `lost_found_domain.dart`, `lost_found_store.dart`, `lost_found_domain_test.dart` | Funciona localmente sobre SQLite v2; no hay sincronización remota entre dispositivos. |

---

## 2. Dependencias externas necesarias

1. **Google Cloud Console:** OAuth 2.0 Client ID (tipo Web para `GOOGLE_WEB_CLIENT_ID`, Android con huella SHA-1/SHA-256 de `com.edgar.lostfound`, e iOS para `GOOGLE_IOS_CLIENT_ID`).
2. **Supabase Auth:** Proyecto Supabase (`SUPABASE_URL`, `SUPABASE_ANON_KEY`) con el proveedor **Google** habilitado.
3. **Firebase Cloud Messaging:** Proyecto Firebase (`google-services.json` en `android/app/`, `GoogleService-Info.plist` en `ios/Runner/`, o parámetros `--dart-define=FIREBASE_*`) y un servicio backend / Edge Function con credenciales privadas (`service_account` en servidor, nunca en la app) para despachar notificaciones push reales.

---

## 3. Hallazgos de seguridad y arquitectura

- **Ausencia de secretos en el repositorio:** Confirmado que no hay claves `service_role`, tokens ni archivos `.env` versionados; `.gitignore` excluye `.env*`, `google-services.json`, `GoogleService-Info.plist`, `*.jks` y `*.keystore`.
- **Sin backend remoto ni RLS:** Publicaciones, chats y tokens FCM residen únicamente en SQLite local del dispositivo; no existe esquema SQL remoto ni políticas RLS en el proyecto.
- **Almacenamiento de sesión:** La sesión OAuth de Supabase se guarda en almacenamiento local estándar (`SharedPreferences`), no cifrado con Keystore/Keychain.
- **Ciclo de sesión OAuth y navegación diferida (Fase 1 completada):** `LostFoundBloc` ya escucha `onAuthStateChange`, distingue cancelación voluntaria (`GoogleSignInExceptionCode.canceled`) y conserva rutas de notificación durante inicialización o estado no autenticado. Queda pendiente la validación en vivo con credenciales reales.

---

## 4. Aspectos que requieren validación física

- Flujo completo de **Google Sign-In** en Android/iOS con cuenta real y huellas SHA-1/SHA-256 configuradas.
- Diálogo nativo de permiso **`POST_NOTIFICATIONS`** en Android 13+.
- Recepción real de notificaciones **FCM** en primer plano, segundo plano y aplicación terminada desde un emisor remoto, validando apertura directa hacia `/publication/:id` y `/chat/:threadId`.
- Captura de fotografías con cámara física (`image_picker`).
