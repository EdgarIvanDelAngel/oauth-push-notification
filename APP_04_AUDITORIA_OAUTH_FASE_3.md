# App 04 — Auditoría y Validación Física de Google OAuth Real (Fase 3)

**Proyecto:** `lost_found_oauth_fcm_app`  
**Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app`  
**Fecha:** 2026-11-30  
**Tipo:** Auditoría técnica inicial y resultados definitivos de validación física (modo Testing)

---

## 1. Estado actual

- La aplicación cuenta con la integración completa en código para **Google Sign-In nativo (`google_sign_in: ^7.2.0`) + Supabase Auth (`supabase_flutter: ^2.18.3`)** mediante `signInWithIdToken`.
- El identificador Android definitivo `com.edgar.lostfound` ya está aplicado en `android/app/build.gradle.kts` (`namespace` y `applicationId`) y `android/app/google-services.json` corresponde a ese paquete.
- **Diagnóstico inicial (previo a Fase D):** el primer APK debug instalado había sido compilado **sin** las variables `--dart-define` requeridas, por lo que arrancaba con `supabaseReady = false`, `googleWebClientId = ""` y mostraba el mensaje:
  `Google OAuth real requiere SUPABASE_URL, SUPABASE_ANON_KEY y GOOGLE_WEB_CLIENT_ID.`
- **Resolución aplicada:** se configuró `config/oauth.local.json` (excluido de Git en `.gitignore`), se añadió diagnóstico sin secretos en `main.dart` y se compiló e instaló el APK Debug con `--dart-define-from-file=config/oauth.local.json` en el POCO M7 Pro 5G, completando con éxito las pruebas físicas de Google OAuth en modo **Testing**.

---

## 2. Causa concreta del mensaje de credenciales pendientes

En [main.dart](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart#L20-L23), las credenciales se leen en **tiempo de compilación** con `String.fromEnvironment`:

- `SUPABASE_URL` -> `const supabaseUrl`
- `SUPABASE_ANON_KEY` -> `const supabaseAnonKey`
- `GOOGLE_WEB_CLIENT_ID` -> `const googleWebClientId`
- `GOOGLE_IOS_CLIENT_ID` -> `const googleIosClientId` (opcional en Android)

Durante el arranque en `main()` ([main.dart](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart#L318-L337)):
1. `Supabase.initialize(...)` solo se ejecuta si `supabaseUrl.isNotEmpty && supabaseAnonKey.isNotEmpty`; de lo contrario `supabaseReady` permanece en `false`.
2. `GoogleSignIn.instance.initialize(serverClientId: ...)` solo se ejecuta si `googleWebClientId.isNotEmpty || googleIosClientId.isNotEmpty`.
3. `SupabaseAuthSessionGateway.isConfigured` exige `supabaseReady && googleWebClientId.isNotEmpty`.
4. Al pulsar **Iniciar sesión con Google OAuth 2.0**, `_onSignInGoogle` verifica `_authGateway.isConfigured`; al ser `false`, emite el mensaje de credenciales pendientes sin invocar `GoogleSignIn`.

**Conclusión:** las constantes se inyectan al compilar o ejecutar (`flutter run` / `flutter build apk`) mediante `--dart-define`. Como el APK actual se compiló sin esos `--dart-define`, las cadenas quedaron vacías dentro del binario.

---

## 3. Archivos y componentes involucrados

- [main.dart](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart):
  - Lectura de `--dart-define` (líneas `20-27`).
  - `SupabaseAuthSessionGateway` (`isConfigured`, `currentUser`, `onAuthStateChange`, `signInWithGoogle`, `signOut`) (líneas `52-132`).
  - `allowLocalDevProfiles` (líneas `136-137`): se desactiva automáticamente en cuanto `supabaseReady && googleWebClientId.isNotEmpty` es `true`.
  - Inicialización de Supabase y `GoogleSignIn.instance` en `main()` (líneas `318-337`).
  - Manejo en `LostFoundBloc`: `_onInitialize`, `_onSignInGoogle`, `_onSignOut`, `_onExternalAuthStateChanged` (líneas `592-760`).
  - UI de acceso `LostFoundAuthSheet` (líneas `1970-2025`).
- [pubspec.yaml](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/pubspec.yaml): `supabase_flutter: ^2.18.3`, `google_sign_in: ^7.2.0`.
- [build.gradle.kts](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/android/app/build.gradle.kts): `namespace = "com.edgar.lostfound"`, `applicationId = "com.edgar.lostfound"`.
- [AndroidManifest.xml](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/android/app/src/main/AndroidManifest.xml): deep links propios `lostfound://app/publication/` y `lostfound://app/chat/`.
- [README.md](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/README.md) y [APP_04_CONFIGURACION_EXTERNA.md](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/APP_04_CONFIGURACION_EXTERNA.md): documentación de parámetros `--dart-define` y huella `SHA-1` debug.

---

## 4. Análisis de integración, clientes OAuth y coherencia

### 4.1 Uso de OAuth Web Client y Android Client

- El flujo implementado usa **`GoogleSignIn.instance.authenticate()`** seguido de **`Supabase.instance.client.auth.signInWithIdToken(provider: OAuthProvider.google, idToken: idToken)`**.
- **OAuth Web Client (`GOOGLE_WEB_CLIENT_ID`):** se pasa como `serverClientId` en `GoogleSignIn.instance.initialize(...)`. Es obligatorio para que Google emita un `idToken` con audiencia (`aud`) válida para Supabase Auth. **No** requiere `Client Secret` en el código cliente.
- **OAuth Android Client (`com.edgar.lostfound`):** valida la identidad del APK ante Google Play Services / Credential Manager mediante el paquete `com.edgar.lostfound` y la huella `SHA-1` del keystore de firma. No se pasa por `--dart-define`.
- **Estado en `google-services.json`:** contiene 1 entrada `oauth_client` (`client_type: 3`, Web Client). Para `GoogleSignIn.instance.initialize(serverClientId: ...)` es suficiente mientras el Android OAuth Client en Google Cloud tenga exactamente `com.edgar.lostfound` y el `SHA-1` del keystore debug usado para firmar el APK.

### 4.2 Coherencia de callback, esquema y paquete

- `applicationId` = `com.edgar.lostfound` (coincide con el Android Client).
- `https://oowlnllociimusravqfy.supabase.co/auth/v1/callback` en Google Cloud corresponde al callback estándar del proyecto Supabase `lost-found-app` (necesario en la consola de Google/Supabase).
- Como la app usa `signInWithIdToken` (flujo nativo sin navegador externo), **no** depende de un redirect URI `lostfound://...` para completar el login OAuth; `lostfound://app/...` queda reservado para deep links de publicaciones y chat.

### 4.3 Sesiones, cancelaciones, errores y cierre de sesión

- **Restauración de sesión (`_onInitialize`):** consulta primero `_authGateway.currentUser` en Supabase y, si existe, lo sincroniza con SQLite (`saveActiveProfile`); si no, recurre al perfil local.
- **Cancelación y errores (`_onSignInGoogle`):**
  - `GoogleSignInExceptionCode.canceled`: detiene la carga sin mostrar mensaje de error.
  - Otros `GoogleSignInException`: muestra el código (`e.code.name`).
  - `AuthException` de Supabase: muestra `e.message`.
  - `_isExplicitAuthInProgress` evita disparos duplicados y conflictos con `onAuthStateChange`.
- **Cierre de sesión (`_onSignOut`) y expiración (`_onExternalAuthStateChanged`):** cierra sesión en Google Sign-In y Supabase, limpia la sesión local en SQLite (`clearActiveSession`) y notifica si la sesión de Google expiró remotamente.

---

## 5. Configuración faltante para ejecutar OAuth real en el APK

1. **Compilar o ejecutar con los 3 `--dart-define` obligatorios** (locales en consola/entorno, nunca guardados en el repositorio):
   - `SUPABASE_URL`
   - `SUPABASE_ANON_KEY` (o publishable key del proyecto `lost-found-app`)
   - `GOOGLE_WEB_CLIENT_ID` (Client ID del **OAuth Web Client** de `oauth-push-notification`, **sin** Client Secret)
2. **Confirmar en Google Cloud / Google Auth Platform (sin revelar valores):**
   - Que el **OAuth Android Client** tenga paquete `com.edgar.lostfound` y la huella `SHA-1` del keystore debug actual (`EE:67:F5:14:41:79:E0:A8:28:E4:87:D8:EC:AD:9C:DD:77:28:95:98`, documentada en `APP_04_CONFIGURACION_EXTERNA.md`).
   - Que la cuenta Google de prueba en el POCO M7 Pro 5G esté agregada en **Test users** mientras la app esté en modo **Testing**.
3. **Confirmar en Supabase (`lost-found-app` -> Authentication -> Providers -> Google):**
   - Que el Client ID configurado en el proveedor Google de Supabase corresponda al mismo **OAuth Web Client** pasado en `GOOGLE_WEB_CLIENT_ID`.

---

## 6. Procedimiento recomendado para compilar y validar (cuando se autorice)

Desde `C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app`, pasando los valores localmente en tiempo de compilación (sin escribir secretos en archivos):

```powershell
flutter build apk --debug `
  --dart-define=SUPABASE_URL=https://<TU_PROYECTO>.supabase.co `
  --dart-define=SUPABASE_ANON_KEY=<TU_SUPABASE_ANON_KEY> `
  --dart-define=GOOGLE_WEB_CLIENT_ID=<TU_WEB_CLIENT_ID>.apps.googleusercontent.com
```

Posteriormente, instalar el APK generado (`adb -s DYT46HZPGAYHY96L install -r build\app\outputs\flutter-apk\app-debug.apk`) y validar en el dispositivo:
- Estado externo en pantalla cambia a `Google OAuth/Supabase ACTIVO`.
- Desaparición del acceso local de desarrollo (`allowLocalDevProfiles` pasa a `false`).
- Inicio de sesión con Google, cancelación, cierre de sesión y persistencia al reiniciar la app.

---

## 7. Riesgos o incompatibilidades detectados (auditoría original y estado)

1. **Errores silenciosos en inicialización (`main.dart`):** en la auditoría inicial `Supabase.initialize(...)` y `GoogleSignIn.instance.initialize(...)` usaban `catch (_) {}`; durante la preparación local se añadió validación HTTPS de `SUPABASE_URL` y registro `debugPrint` sin revelar secretos.
2. **App en modo `Testing` en Google Auth Platform:** la aplicación Google continúa en modo **Testing**, por lo que cualquier cuenta Google que no esté explícitamente en *Test users* fallará al autenticarse. Las pruebas en producción aún **no** están completadas.
3. **Desajuste de `GOOGLE_WEB_CLIENT_ID` vs. Supabase:** si el Web Client ID pasado en `--dart-define` difiere del configurado en Supabase Auth -> Google, `signInWithIdToken` fallará con `AuthException` (invalid audience / client ID mismatch).
4. **Keystore de firma:** el APK debug usa el keystore debug local; si cambia de máquina o se compila en `release` con otro keystore, habrá que registrar su `SHA-1` correspondiente en el Android OAuth Client de Google Cloud.

---

## 8. Validación física definitiva en dispositivo (Fase 3)

### 8.1 Entorno de validación

- **Dispositivo:** POCO M7 Pro 5G (`DYT46HZPGAYHY96L`)
- **Package ID:** `com.edgar.lostfound`
- **Versión:** `1.0.0` (`versionCode=1`, compilación Debug con `--dart-define-from-file=config/oauth.local.json`)
- **Backend:** proyecto Supabase `lost-found-app`
- **Proveedor de autenticación:** Google (Google Auth Platform en modo **Testing**)

### 8.2 Tabla de pruebas físicas

| # | Prueba realizada | Resultado |
| --- | --- | --- |
| 1 | Inicio de sesión real mediante Google OAuth | **Exitoso** |
| 2 | Selección de cuenta Google desde Android | **Exitoso** |
| 3 | Confirmación del registro del usuario en Supabase (`Authentication → Users`) | **Exitoso** |
| 4 | Persistencia de sesión después de cerrar completamente y reabrir la aplicación | **Exitoso** |
| 5 | Cierre de sesión desde la aplicación | **Exitoso** |
| 6 | Persistencia del cierre de sesión después de reiniciar la aplicación | **Exitoso** |

**Veredicto final:** **Validación física de Google OAuth en Debug (modo Testing) APROBADA** en el POCO M7 Pro 5G. Queda pendiente la validación en entorno de **producción** (publicación/verificación de la app Google fuera de modo Testing y firma `release`).

---

## 9. Funcionalidades verificadas vs. pendientes

### Verificadas físicamente en dispositivo
- Inicialización de Supabase y `GoogleSignIn` mediante `--dart-define-from-file=config/oauth.local.json`.
- Flujo completo de autenticación Google (`GoogleSignIn.instance.authenticate()` + `signInWithIdToken` en Supabase), creación/registro del usuario en `Supabase Authentication → Users`, persistencia de sesión tras cierre completo y cierre de sesión persistente al reiniciar.

### Pendientes o no validadas todavía
- **OAuth en producción:** transición de Google Auth Platform de modo **Testing** a **Production** (y acceso de cuentas fuera de *Test users*).
- **Compilación Release firmada:** generación y prueba de APK/AAB `release` con keystore de producción y su `SHA-1` registrado en Google Cloud.
- **Sincronización remota de datos:** sincronización de tokens FCM, publicaciones y chat en tiempo real contra Supabase (actualmente locales en SQLite).
- **Otras plataformas:** validación en iOS (`GOOGLE_IOS_CLIENT_ID`).
