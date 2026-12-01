# App 04 — Configuración local de Google OAuth (`--dart-define-from-file`)

**Proyecto:** `lost_found_oauth_fcm_app`  
**Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app`  

---

## 1. Ubicación y estructura del archivo local

Las credenciales requeridas en tiempo de compilación se almacenan **únicamente en local** en:

- `config/oauth.local.json` *(excluido de Git en `.gitignore`)*

También se incluye una plantilla de referencia sin credenciales reales:

- `config/oauth.example.json` *(referencia versionable sin secretos)*

### Estructura requerida (`config/oauth.local.json`)

```json
{
  "SUPABASE_URL": "https://<PROYECTO>.supabase.co",
  "SUPABASE_ANON_KEY": "<SUPABASE_ANON_KEY>",
  "GOOGLE_WEB_CLIENT_ID": "<WEB_CLIENT_ID>.apps.googleusercontent.com"
}
```

### Qué corresponde a cada campo

1. **`SUPABASE_URL`**: URL HTTPS del proyecto Supabase (`lost-found-app`).
2. **`SUPABASE_ANON_KEY`**: clave pública `anon` / `publishable` del proyecto Supabase (nunca `service_role`).
3. **`GOOGLE_WEB_CLIENT_ID`**: Client ID del **OAuth Web Client** de Google Cloud (`oauth-push-notification`).
   - **Importante:** debe ser el **Web Client ID** (el que recibe `GoogleSignIn.instance.initialize(serverClientId: ...)` y coincide con el configurado en Supabase -> Providers -> Google), **no** el Android Client ID.

---

## 2. Comandos de ejecución y compilación

Ejecutar siempre desde la carpeta raíz del proyecto (`lost_found_oauth_fcm_app`):

### Ejecutar en dispositivo físico

```powershell
flutter run -d DYT46HZPGAYHY96L --dart-define-from-file=config/oauth.local.json
```

### Compilar APK Debug

```powershell
flutter build apk --debug --dart-define-from-file=config/oauth.local.json
```

### Compilar APK Release

```powershell
flutter build apk --release --dart-define-from-file=config/oauth.local.json
```

---

## 3. Medidas de seguridad

- `config/oauth.local.json` y `config/*.local.json` están excluidos en `.gitignore`; **nunca** deben agregarse ni subirse a Git.
- **No** se debe solicitar ni almacenar el `Client Secret` de Google en Flutter ni en `oauth.local.json`.
- **No** se deben imprimir valores completos de credenciales en logs (`debugPrint` solo reporta estado booleano o tipo de excepción, sin exponer URLs privadas, claves ni tokens).
- En modo **Testing** de Google Auth Platform, la cuenta de Google usada en el teléfono físico debe estar registrada en **Test users**.
