# Configuración Externa — App 04 (`lost_found_oauth_fcm_app`)

**Proyecto:** `C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app`  
**Estado de Fase 2:** **En punto de control (Etapa 1 completada; pendiente de configuración en consolas externas por el usuario).**

---

## 1. Identificadores públicos del proyecto (no sensibles)

- **Android `applicationId` / `namespace`:** `com.edgar.lostfound`
- **Esquema de Deep Link:** `lostfound://app/publication/` y `lostfound://app/chat/`
- **Certificado Android Debug (`%USERPROFILE%\.android\debug.keystore`, alias `androiddebugkey`):**
  - **SHA-1:** `EE:67:F5:14:41:79:E0:A8:28:E4:87:D8:EC:AD:9C:DD:77:28:95:98`
  - **SHA-256:** `47:E8:EB:FB:45:E5:8C:A3:31:F0:BF:23:5B:B5:BA:B5:1F:B2:94:8D:87:8D:46:40:DB:ED:1D:63:B1:60:DD:54`

---

## 2. Estado de inspección previa (Etapa 1)

| Elemento | Estado actual | Observación |
|---|---|---|
| Fase 1 (código y pruebas) | **Intacta** | `flutter analyze` limpio y `8/8` pruebas aprobadas. |
| `.gitignore` | **Protegido** | Excluye `.env*`, `google-services.json`, `GoogleService-Info.plist`, `*.jks`, `*.keystore`. |
| `AndroidManifest.xml` | **Listo** | Incluye `INTERNET`, `POST_NOTIFICATIONS`, `CAMERA`, `READ_EXTERNAL_STORAGE` (`<=32`) y deep links. |
| `Info.plist` (iOS) | **Listo** | Incluye cámara, fototeca, `UIBackgroundModes: remote-notification` y `CFBundleURLSchemes: lostfound`. |
| `android/app/google-services.json` | **Ausente** | No existe en `android/app/`. |
| `ios/Runner/GoogleService-Info.plist` | **Ausente** | No existe en `ios/Runner/` (solo necesario si se valida iOS). |
| Plugin Gradle `com.google.gms.google-services` | **Pendiente en Gradle** | No está declarado aún en `android/settings.gradle.kts` / `android/app/build.gradle.kts`. |
| Variables `--dart-define` / entorno | **No definidas** | `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `GOOGLE_WEB_CLIENT_ID`, `GOOGLE_IOS_CLIENT_ID` y `FIREBASE_*` no están configuradas en el entorno. |

---

## 3. Requisitos pendientes por servicio

### A. Google Cloud Console (Google OAuth 2.0)
1. Crear o seleccionar un proyecto en Google Cloud Console y configurar la pantalla de consentimiento OAuth.
2. Crear un **ID de cliente de OAuth 2.0 tipo Aplicación web** (su valor se usará en `GOOGLE_WEB_CLIENT_ID` y en Supabase).
3. Crear un **ID de cliente de OAuth 2.0 tipo Android** con:
   - Nombre del paquete: `com.edgar.lostfound`
   - Huella SHA-1: `EE:67:F5:14:41:79:E0:A8:28:E4:87:D8:EC:AD:9C:DD:77:28:95:98`
   - Huella SHA-256: `47:E8:EB:FB:45:E5:8C:A3:31:F0:BF:23:5B:B5:BA:B5:1F:B2:94:8D:87:8D:46:40:DB:ED:1D:63:B1:60:DD:54`
4. *(Opcional solo si se valida iOS)* Crear un **ID de cliente de OAuth 2.0 tipo iOS** (`GOOGLE_IOS_CLIENT_ID`).

### B. Supabase Auth
1. En el panel de Supabase → **Authentication → Providers → Google**, habilitar **Google**.
2. Ingresar el **Client ID** (tipo Web) y el **Client Secret** obtenidos en Google Cloud Console.
3. Tener disponibles localmente (sin compartir en texto plano en el chat ni en Git):
   - `SUPABASE_URL`
   - `SUPABASE_ANON_KEY`
   - `GOOGLE_WEB_CLIENT_ID`

### C. Firebase y FCM
1. En Firebase Console, crear o abrir el proyecto Firebase.
2. Registrar una app Android con el paquete `com.edgar.lostfound` (y opcionalmente las huellas SHA-1/SHA-256 anteriores).
3. Descargar **`google-services.json`** y colocarlo localmente en:
   `C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app\android\app\google-services.json`
4. *(Alternativa o complemento por `--dart-define`)*: definir localmente `FIREBASE_API_KEY`, `FIREBASE_APP_ID`, `FIREBASE_MESSAGING_SENDER_ID` y `FIREBASE_PROJECT_ID`.

---

## 4. Validaciones pendientes (Etapa 5 — tras completar las consolas)

- Aplicar plugin `com.google.gms.google-services` en Gradle si se utiliza `google-services.json`.
- Ejecutar `dart format lib test`, `flutter analyze` y `flutter test`.
- Compilar APK debug con `--dart-define` locales y validar en teléfono físico Android:
  - Inicio de sesión real con Google OAuth + Supabase.
  - Permiso `POST_NOTIFICATIONS` (Android 13+) y obtención de token FCM.
  - Verificación de logs sin exposición de secretos.
