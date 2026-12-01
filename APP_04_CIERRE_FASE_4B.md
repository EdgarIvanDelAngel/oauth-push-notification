# App 04 — Cierre Documental de Fase 4B (Registro FCM Multidispositivo)

**Proyecto:** `lost_found_oauth_fcm_app`  
**Backend Supabase:** `lost-found-app` (`oowlnllociimusravqfy`)  
**Dispositivo físico validado:** POCO M7 Pro 5G (`DYT46HZPGAYHY96L`)  
**Fecha:** 2026-11-30  

---

## 1. Componentes implementados y desplegados

### 1.1 Migración SQL desplegada (`supabase/migrations/004_user_fcm_devices.sql`)
- **Tabla `public.user_fcm_devices`:** `id uuid PK`, `user_id -> auth.users(id) ON DELETE CASCADE`, `fcm_token text UNIQUE`, `platform` (`android | ios | web | unknown`), `is_active boolean`, `created_at`, `updated_at`, `last_seen_at`, índice `idx_user_fcm_devices_user_active` y trigger `trg_user_fcm_devices_updated_at` (`public.set_updated_at()`).
- **Privilegios y políticas RLS:**
  - `PUBLIC` y `anon` revocados por completo en tabla y RPC.
  - `authenticated` con `SELECT, INSERT, UPDATE, DELETE` en `public.user_fcm_devices` sujeto a `user_id = auth.uid()`.
  - `service_role` con `ALL` en tabla para el futuro backend FCM.
- **RPC controlada `public.register_fcm_device(p_fcm_token, p_platform, p_previous_fcm_token)`:**
  - `SECURITY DEFINER` con `SET search_path = ''` y referencias calificadas (`auth.uid()`, `public.user_fcm_devices`, `pg_catalog.*`).
  - Rechaza llamadas sin sesión (`auth.uid() IS NULL`) o con token vacío; desactiva `p_previous_fcm_token` si pertenece al mismo usuario y reasigna/activa el nuevo token vía `ON CONFLICT (fcm_token) DO UPDATE`.
  - `EXECUTE` concedido únicamente a `authenticated`.

### 1.2 Gateway remoto Flutter e integración OAuth
- **`LostFoundStore.getFcmToken(userId)`** ([lost_found_store.dart](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/lost_found_store.dart#L210-L222)): conserva la tabla SQLite `fcm_tokens` como respaldo local y permite recuperar el token previo para rotación y reintentos offline.
- **`FcmDeviceRegistryGateway` / `SupabaseFcmDeviceRegistryGateway`** ([main.dart](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart#L179-L237)):
  - Invoca exclusivamente la RPC `register_fcm_device` cuando `supabaseReady` y `currentSession != null`.
  - Desactiva el token actual (`is_active = false`) en `user_fcm_devices` antes de `signOut()`.
- **Integración con `LostFoundBloc` y ciclo OAuth:**
  - `isRemoteSyncEligibleUser` excluye estrictamente perfiles `local_dev` e IDs `dev-*`.
  - Sincroniza en `_onInitialize`, `_onSignInGoogle`, `_onExternalAuthStateChanged(signedIn)`, `SyncFcmDeviceRequested` (vía `getToken()` y `onTokenRefresh`) y reintentos en `RefreshUserActivity` (`_pendingRemoteDeviceSync`).
  - Ante expiración remota (`AuthLifecycleType.signedOut`), limpia el estado local sin ejecutar peticiones autenticadas con sesión inválida.
  - Los fallos de red no bloquean el login ni borran el token local; los logs de `debugPrint` no imprimen tokens, credenciales ni sesiones.

---

## 2. Resultados de pruebas automatizadas vs. pruebas físicas

### 2.1 Pruebas automatizadas (`flutter analyze` y `flutter test` con mocks / SQLite FFI)
- `flutter analyze`: **`No issues found!`** (`57.8s`).
- `flutter test`: **`13/13` pruebas aprobadas** (`00:50 +13: All tests passed!`).
- Escenarios cubiertos mediante `_FakeFcmDeviceRegistryGateway`, `_FakeFcmTokenGateway`, `_FakeAuthSessionGateway` y `sqflite_common_ffi` *(pruebas simuladas/unitarias, no físicas)*:
  - Registro inicial de token Google OAuth y exclusión total de usuarios `local_dev` (`dev-*`).
  - Renovación de token (`onTokenRefresh`) con envío de `p_previous_fcm_token`.
  - Cambio de cuenta en un mismo dispositivo.
  - Desactivación en `signOut()` y limpieza ante expiración remota sin peticiones autenticadas.
  - Fallo de red sin pérdida de token en SQLite y reintento exitoso en `RefreshUserActivity`.

### 2.2 Pruebas físicas reales en POCO M7 Pro 5G (`DYT46HZPGAYHY96L` + `lost-found-app`)
- **Registro inicial:** **Aprobado** (`[FCM] Token FCM actualizado (getToken, longitud=142).` → `[FCM] Dispositivo sincronizado remotamente (longitud=142).`, confirmado en Supabase `user_fcm_devices` con `platform = 'android'` e `is_active = true`).
- **Desactivación al cerrar sesión:** **Aprobado** (`[FCM] Dispositivo desactivado remotamente al cerrar sesión.` → `Signing out user with scope: local`, confirmado en Supabase).
- **Reactivación al iniciar sesión:** **Aprobado** (`[FCM] Dispositivo sincronizado remotamente (longitud=142).`).

### 2.3 Limitaciones de pruebas físicas pendientes
- **Renovación espontánea (`onTokenRefresh`):** no se produjo rotación natural durante la sesión ni se forzó `deleteToken()` destructivo en dispositivo.
- **Cambio de cuenta Google en el mismo teléfono:** pendiente de prueba física con una segunda cuenta agregada en *Test users* de Google Auth Platform.
- **Modo Offline-First físico (modo avión + reconexión):** pendiente de ejecución manual en el teléfono; además, el reintento automático de `_pendingRemoteDeviceSync` depende de eventos de la app o reinicio (sin observador de red en segundo plano).
- **Expiración remota real de sesión Supabase:** pendiente de validación física (cubierta en pruebas simuladas).
