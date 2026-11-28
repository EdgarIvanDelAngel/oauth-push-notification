# Aplicación 04 — Objetos Perdidos y Encontrados (`lost_found_oauth_fcm_app`)

Aplicación móvil desarrollada con Flutter, `flutter_bloc`, `go_router`, `sqflite`, `google_sign_in`, `supabase_flutter` y `firebase_messaging`.

## Funcionalidades implementadas

- **Autenticación y perfiles:**
  - Integración completa de **Google OAuth 2.0** (`google_sign_in` + `Supabase.auth.signInWithIdToken`) con restauración de sesión.
  - Modo de perfiles locales claramente identificado cuando no se inyectan credenciales OAuth en tiempo de compilación, respetando todas las reglas de propiedad (solo el autor edita, elimina o resuelve sus publicaciones).
- **Publicaciones e historial personal:**
  - Creación y edición de objetos perdidos y encontrados con copia persistente de fotografías (cámara o galería) en almacenamiento local.
  - Estados `pending`, `recovered` y `delivered` con marca temporal `resolved_at`.
  - Las publicaciones resueltas dejan de aparecer en el listado de pendientes y en nuevas coincidencias, conservándose en la pestaña **Historial**.
- **Búsqueda y filtros combinados:**
  - Búsqueda textual combinable con tipo (`Perdido` / `Encontrado`), categoría, ubicación y rango de fechas (`desde` / `hasta`).
- **Motor de posibles coincidencias:**
  - Comparación automática entre publicaciones opuestas pendientes evaluando categoría, similitud descriptiva, ubicación y cercanía temporal, presentadas como sugerencias por verificar y deduplicadas por par `(lost_id, found_id)`.
- **Chat privado 1:1 y notificaciones FCM:**
  - Conversaciones vinculadas a cada publicación restringidas exclusivamente a sus dos participantes.
  - Integración desacoplada de **Firebase Cloud Messaging (FCM)** (`onBackgroundMessage`, `onMessage`, `onMessageOpenedApp`, `getInitialMessage` y registro de tokens) con navegación directa a `/publication/:id` o `/chat/:threadId`.

## Parámetros de configuración externa (`--dart-define` y archivos de plataforma)

No se almacenan credenciales ni secretos en el repositorio. Para conectar servicios remotos reales:

1. **Google OAuth 2.0 + Supabase:**
   - Habilitar proveedor Google en Supabase Auth.
   - Pasar en ejecución/compilación:
     ```powershell
     flutter run `
       --dart-define=SUPABASE_URL=https://<PROYECTO>.supabase.co `
       --dart-define=SUPABASE_ANON_KEY=<ANON_KEY> `
       --dart-define=GOOGLE_WEB_CLIENT_ID=<WEB_CLIENT_ID>.apps.googleusercontent.com `
       --dart-define=GOOGLE_IOS_CLIENT_ID=<IOS_CLIENT_ID>.apps.googleusercontent.com
     ```
   - Registrar la huella `SHA-1` / `SHA-256` del keystore Android en Google Cloud Console para el paquete `com.example.lost_found_oauth_fcm_app`.

2. **Firebase Cloud Messaging (FCM):**
   - Colocar `google-services.json` en `android/app/` (y `GoogleService-Info.plist` en `ios/Runner/`) o inyectar:
     ```powershell
     --dart-define=FIREBASE_API_KEY=<API_KEY> `
     --dart-define=FIREBASE_APP_ID=<APP_ID> `
     --dart-define=FIREBASE_MESSAGING_SENDER_ID=<SENDER_ID> `
     --dart-define=FIREBASE_PROJECT_ID=<PROJECT_ID>
     ```
