# Revisión Técnica Posterior a Fase 1 — App 04 (`lost_found_oauth_fcm_app`)

**Fecha:** 2026-11-29  
**Alcance:** Revisión técnica de los cambios de la Fase 1 y sus correcciones finales en `lib/main.dart` y `test/lost_found_domain_test.dart`.  
**Dictamen:** **`APROBADA`**

---

## 1. Archivos y métodos involucrados

- [`lib/main.dart`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/lib/main.dart):
  - `AuthLifecycleType`, `AuthLifecycleEvent`, `AuthSessionGateway`, `SupabaseAuthSessionGateway`
  - `NotificationRouteQueued`, `NotificationRouteConsumed`, `_ExternalAuthStateChanged`
  - `LostFoundState.pendingNotificationRoute`, `LostFoundState.canNavigatePendingRoute`
  - `LostFoundBloc` (`_authSub`, `close()`, `_isExplicitAuthInProgress`, `_onInitialize`, `_onSignInGoogle`, `_onSignOut`, `_onExternalAuthStateChanged`, `_onNotificationRouteQueued`, `_reloadAll`)
  - `_setupFcmAfterStartup`, `main`, `_LostFoundHomeState._consumePendingNotificationRouteIfReady`
- [`test/lost_found_domain_test.dart`](file:///C:/Users/Rafa/Documents/Desarrollo%20Movil/oauth%20+%20push%20notification/lost_found_oauth_fcm_app/test/lost_found_domain_test.dart):
  - `_FakeAuthSessionGateway`
  - Prueba de ciclo de vida OAuth y prueba de navegación diferida de notificaciones.

---

## 2. Comportamientos correctos verificados

1. **Ciclo de vida de `AuthSessionGateway` y `_authSub`:**
   - `SupabaseAuthSessionGateway` encapsula `GoogleSignIn.instance` y `Supabase.instance.client.auth` sin alterar el comportamiento en producción cuando `supabaseReady == true`, y devuelve `Stream.empty()` cuando Supabase no está inicializado.
   - `LostFoundBloc` cancela `_authSub` en `close()` y verifica `!isClosed` antes de agregar eventos desde el stream, evitando emisiones sobre un Bloc cerrado.
2. **Protección con `_isExplicitAuthInProgress`:**
   - Solo se activa en `try/finally` dentro de `_onSignInGoogle` y `_onSignOut`, evitando que el evento reflejado en `onAuthStateChange` dispare recargas duplicadas o sobrescriba el mensaje `'Sesión cerrada.'` con `'Tu sesión de Google expiró o se cerró...'`. No bloquea eventos legítimos posteriores.
3. **Aislamiento de perfiles locales de desarrollo (`local_dev`):**
   - `_onExternalAuthStateChanged` verifica explícitamente `state.currentUser?.authSource == 'google_oauth'` antes de limpiar la sesión ante `AuthLifecycleType.signedOut`, por lo que un perfil `local_dev` nunca es cerrado por eventos de Supabase.
4. **Cancelaciones y errores reales de Google Sign-In:**
   - `_onSignInGoogle` captura `GoogleSignInException` y distingue `GoogleSignInExceptionCode.canceled` (restableciendo `loading: false` y `clearFeedback: true` sin mostrar error técnico) de otros `GoogleSignInException`, `AuthException` y errores inesperados.
5. **Conservación de rutas diferidas en `_reloadAll` y `SignOutRequested`:**
   - Tanto `_reloadAll` como `_onSignOut` y `_onExternalAuthStateChanged` preservan `state.pendingNotificationRoute`.
   - `canNavigatePendingRoute` retiene `/chat/:threadId` mientras `loading == true` o `currentUser == null`, y permite `/publication/:id` en cuanto `!loading`.
6. **Deduplicación de fuentes de rutas:**
   - `getInitialMessage`, `onMessage`, `onMessageOpenedApp` y `AppLinks` (`getInitialLink` / `uriLinkStream`) convergen en `NotificationRouteQueued`, que descarta rutas inválidas y evita re-emitir si `state.pendingNotificationRoute == route`.

---

## 3. Resolución de observaciones previas

1. **Observación 1 — Resuelta (`_LostFoundHomeState`):**
   - `listenWhen` ahora detecta la transición `!p.canNavigatePendingRoute && c.canNavigatePendingRoute` (o cambio de ruta), limpia `_dispatchedPendingRoute` cuando `pendingNotificationRoute` pasa a `null`, y `_consumePendingNotificationRouteIfReady()` verifica `_dispatchedPendingRoute == route` antes de emitir `NotificationRouteConsumed()` y ejecutar `context.push(route)`. Con esto se evita programar navegaciones duplicadas en el mismo frame.
2. **Observación 2 — Resuelta (`test/lost_found_domain_test.dart`):**
   - Se agregó la prueba de integración de widgets `LostFoundHome with GoRouter waits for initialization and auth for /chat/:threadId and navigates once`, verificando que la ruta pendiente espera mientras `loading == true`, espera autenticación para `/chat/:threadId`, navega una sola vez tras iniciar sesión y limpia `pendingNotificationRoute`.

*(No quedan hallazgos abiertos de Fase 1.)*

---

## 4. Cobertura real de las pruebas

- **`dart format lib test`:** Exitoso (`0` errores).
- **`flutter analyze`:** Sin incidencias (`No issues found!`).
- **`flutter test`:** **8 / 8 pruebas aprobadas** (las 5 pruebas originales, las 2 pruebas de ciclo OAuth y navegación diferida en `LostFoundBloc`, y la nueva prueba de widget `LostFoundHome` + `GoRouter`).

---

## 5. Dictamen final

**`APROBADA`**  
Todas las verificaciones de Fase 1 y las dos observaciones detectadas han quedado resueltas y comprobadas con análisis estático limpio y `8/8` pruebas aprobadas. Listo para autorización de Fase 2.
