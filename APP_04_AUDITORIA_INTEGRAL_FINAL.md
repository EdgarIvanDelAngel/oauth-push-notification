# APP 04 — LOST & FOUND
## Auditoría Integral Final y Evaluación de Preparación para Entrega

---

## 1. Portada e identificación del proyecto

- **Proyecto:** `lost_found_oauth_fcm_app` (Aplicación 04 — Objetos Perdidos y Encontrados)
- **Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app`
- **Package / Application ID Android:** `com.edgar.lostfound`
- **Backend remoto:** Supabase `lost-found-app` (`oowlnllociimusravqfy.supabase.co`), bucket privado `publication-photos`
- **Dispositivo físico validado en 4B/4C.5:** Xiaomi POCO M7 Pro 5G (`2409FPCC4G`, serial ADB `DYT46HZPGAYHY96L`, Android 15 / API 35)
- **Fecha de auditoría:** 2026-12-01
- **Alcance:** Inspección técnica integral de código, arquitectura, funcionalidad, seguridad, persistencia/sincronización, UI/UX, pruebas, compilación y entregable (sin modificaciones de código, migraciones ni datos remotos).

---

## 2. Objetivo y alcance

Determinar el estado real de finalización de `lost_found_oauth_fcm_app` evaluando el producto completo (no únicamente las fases 4A, 4B y 4C) y emitir un veredicto objetivo de preparación para entrega (**A / B / C**) sustentado en evidencia verificada en archivos, migraciones SQL, configuración Android, suite automatizada y pruebas físicas ejecutadas.

---

## 3. Metodología de auditoría

1. **Revisión documental y de antecedentes:** Inspección de `AGENTS.md` (reglas globales), `APP_04_PLAN_IMPLEMENTACION.md`, `APP_04_CONFIGURACION_LOCAL_OAUTH.md`, `APP_04_CIERRE_FASE_4B.md`, `APP_04_CIERRE_FASE_4C_4.md`, `APP_04_CIERRE_FASE_4C_5.md` y `README.md`.
2. **Inspección de código y arquitectura:** Análisis de los 4 archivos fuente en `lib/` (`11,554` líneas totales: `main.dart` `4,151`, `publication_sync.dart` `3,168`, `lost_found_store.dart` `2,761`, `lost_found_domain.dart` `1,474`), controladores, ciclo de vida, suscripciones, manejo de errores e integración real con Supabase/Firebase.
3. **Auditoría de base de datos, RLS y Storage:** Revisión de `supabase/migrations/001`–`006` y contraste con las consultas de solo lectura confirmadas en Supabase.
4. **Auditoría de configuración y entregable:** Revisión de `pubspec.yaml`, `analysis_options.yaml`, `.gitignore`, `config/oauth.example.json`, `android/app/build.gradle.kts`, `AndroidManifest.xml`, `MainActivity.kt`, estado de Git y artefacto APK compilado.
5. **Contraste de pruebas y evidencia física:** Verificación de conteo y alcance de las `61` pruebas automatizadas (`lost_found_domain_test.dart`: `25`, `publication_sync_test.dart`: `16`, `publication_sync_4c4_test.dart`: `20`), `flutter analyze` (`No issues found!`) y resultados E2E de `APP_04_CIERRE_FASE_4C_5.md` sin repetir ejecuciones redundantes.

---

## 4. Estado general

| Área evaluada | Estado | Observación principal |
| :--- | :---: | :--- |
| Autenticación Google OAuth 2.0 y sesión | **Completa** | Validada en pruebas unitarias y físicamente en POCO M7 Pro 5G con dos cuentas. |
| Publicaciones CRUD + Offline-First + Conflictos | **Completa** | SQLite v3, `sync_outbox`, `sync_publication_mutation`, CAS, idempotencia y tombstones validados. |
| Fotografías y Storage privado H-14 | **Completa** | Validación binaria/5 MB, secuencia H-14 en 2 pasos, limpieza diferida, cámara real y caché offline/limpieza en cierre de sesión. |
| Registro de dispositivos FCM (4B) | **Completa** | `user_fcm_devices` + RPC `register_fcm_device` + listeners cliente; falta emisor backend para envío real entre dispositivos. |
| Chat 1:1 y centro de avisos | **Parcial (Solo local)** | Funcional en SQLite local dentro de un dispositivo; **no sincroniza** con `public.threads`, `thread_messages` ni `notification_events` en Supabase. |
| Calidad estática y pruebas | **Sólida** | `flutter analyze` limpio (`0` issues) y `61/61` pruebas aprobadas en la última corrida previa a esta auditoría. |
| Preparación de repositorio / entrega | **Con observaciones** | Secretos bien excluidos en `.gitignore`; `README.md` desactualizado respecto a 4C y `release` firmado con clave `debug`. |

---

## 5. Arquitectura

- **Estructura actual:** El código productivo reside en cuatro archivos dentro de `lib/`:
  - `lib/lost_found_domain.dart` (`1,474` líneas): entidades inmutables, enumeraciones de estado/sincronización, validación binaria de fotos (`JPEG`/`PNG`/`WEBP`, `5 MB`), motor de coincidencias (`findPotentialMatches`) y filtros combinados.
  - `lib/lost_found_store.dart` (`2,761` líneas): persistencia SQLite v3 (`publications`, `profiles`, `threads`, `thread_messages`, `notification_events`, `fcm_tokens`, `session_meta`, `sync_outbox`, `storage_cleanup_queue`), operaciones CAS, aislamiento de `local_dev` y limpieza de fotos locales sincronizadas.
  - `lib/publication_sync.dart` (`3,168` líneas): `PublicationSyncGateway` / `SupabasePublicationSyncGateway`, `PublicationSyncCoordinator` (drenado FIFO por propietario, H-14 en 2 pasos, pull incremental paginado, resumen completo cada 15 min, calibración de reloj y limpieza diferida de Storage) y `PublicationPhotoService` (caché en disco + URLs firmadas con renovación automática).
  - `lib/main.dart` (`4,151` líneas): bootstrap (`Supabase`, `FirebaseMessaging`, `AppLinks`), gateways OAuth/FCM, `LostFoundBloc`, `GoRouter`, `WidgetsBindingObserver` y todas las pantallas/diálogos/widgets.
- **Separación de responsabilidades y ciclo de vida:**
  - `LostFoundBloc` separa correctamente eventos/estados y coordina colas persistentes sin hilos paralelos (`_syncInFlight` + `_queuedSyncTrigger`). Cancela `_retryTimer`, `_periodicSyncTimer` y `_authSub` en `close()`.
  - Todos los `TextEditingController` en `main.dart` (`_queryCtrl`, `_locationCtrl`, `_nameCtrl`, `_emailCtrl`, `_descCtrl`, `_locCtrl`, `_msgCtrl`) implementan su `dispose()`.
  - No se detectaron `print()` residuales ni marcadores `TODO`/`FIXME` en `lib/*.dart`.
  - **Oportunidad de refactorización (`HALL-02`):** Aunque el código es funcional y coherente, la ausencia de subcarpetas (`domain/`, `data/`, `presentation/`) y la concentración de `4,151` líneas en `main.dart` aumentan el costo de mantenimiento.

---

## 6. Evaluación funcional

| Funcionalidad | Existe | Ubicación principal | Conectada al flujo real | Pruebas | Funcionamiento demostrado | Defectos / Limitaciones |
| :--- | :---: | :--- | :---: | :---: | :---: | :--- |
| Registro e inicio de sesión Google OAuth | Sí | `lib/main.dart` (`SupabaseAuthSessionGateway`, `_onSignInGoogle`) | Sí (`Supabase.auth.signInWithIdToken`) | Sí (`lost_found_domain_test.dart`, `4C.4`) | **Sí** (POCO M7 Pro 5G, Cuentas A y B) | Ninguno en flujo OAuth real; `local_dev` queda oculto cuando hay configuración OAuth. |
| Recuperación de sesión | Sí | `lib/main.dart` (`_onInitialize`, `_workspaceInitialized`) | Sí (Supabase + `session_meta`) | Sí (`4C.4-19`) | **Sí** (`E2E-AUTH-02`) | Ninguno. |
| Cierre de sesión y cambio de cuenta | Sí | `lib/main.dart` (`_onSignOut`, `_syncPhotoCachesForSession`) | Sí (desactiva FCM + limpia caché/contexto) | Sí (`4C.4-20`, `lost_found_domain_test.dart`) | **Sí** (`E2E-AUTH-03`, `E2E-AUTH-04`, `10_cache_clean_signout`) | Ninguno. |
| Consulta, búsqueda y filtros combinados | Sí | `lib/lost_found_domain.dart`, `lib/main.dart` | Sí (sobre SQLite alimentado por sync) | Sí (`lost_found_domain_test.dart`) | **Sí** | Filtros operan sobre el conjunto sincronizado en SQLite. |
| Creación, edición y cambio de estado | Sí | `lib/main.dart`, `lib/lost_found_store.dart`, `lib/publication_sync.dart` | Sí (`sync_publication_mutation`) | Sí (`4C.2`, `4C.3`, `4C.4`) | **Sí** (`E2E-PUB-01`..`05`) | Ninguno. |
| Eliminación lógica (Tombstone) | Sí | `lib/lost_found_store.dart` (`deleteOwnedForRemoteSync`), `005` | Sí (`deleted_at` + `TOMBSTONE_TERMINAL`) | Sí (`4C.3`, `4C.4-10`, `4C.4-15`) | **Sí** (`E2E-PUB-06`, `09_iso_05_b_tombstone`) | Ninguno. |
| Historial personal y archivo comunitario | Sí | `lib/main.dart` (`_ProfileAndHistoryTab`) | Sí (filtra por `ownerId` vs resueltas públicas) | Parcial (flujo UI) | **Sí** (`09_iso_02`, `09_iso_04`) | Ninguno. |
| Detalle de publicación | Sí | `lib/main.dart` (`LostFoundDetailPage`) | Sí | Sí (`4C.4-15`, `4C.4-16`, `4C.4-18`) | **Sí** (`E2E-PUB-02`, `09_iso_03_b_detail_foreign`) | En botón contactar muestra `'$e'` crudo si falla (`HALL-04`). |
| Selección galería, cámara y validación fotos | Sí | `lib/main.dart` (`_PublicationFormDialog`), `lib/lost_found_domain.dart` | Sí (`ImagePicker` + magic bytes + `5 MB`) | Sí (`4C.4-07`) | **Sí** (`E2E-PHO-01`..`06`) | Rechaza >5 MB sin autocompresión adicional tras quitar `imageQuality: 82`. |
| Subida, reemplazo y vista Storage privado | Sí | `lib/publication_sync.dart` (`PublicationPhotoService`, `drainOutbox`) | Sí (`publication-photos` + H-14 + `storage_cleanup_queue`) | Sí (`4C.4-03`..`09`, `4C.4-17`, `4C.4-18`) | **Sí** (`E2E-PHO-07`..`09`) | Sin cuota LRU en `publication_photo_cache/` (`HALL-03`). |
| Modo offline y recuperación automática | Sí | `lib/lost_found_store.dart`, `lib/publication_sync.dart`, `lib/main.dart` | Sí (`_retryTimer`, `recoverInterruptedWork`) | Sí (`4C.4-01`..`06`, `4C.4-13`) | **Sí** (`Bloque 5`, `E2E-CONF-01`) | Reconexión pasiva en primer plano depende de `_retryTimer`, resume, mutación o timer 15m. |
| Mensajería 1:1 (`Chat`) | **Parcial** | `lib/lost_found_store.dart`, `lib/main.dart` (`DirectThreadChatPage`) | **No** (solo SQLite local, sin Supabase) | Sí (SQLite local en `lost_found_domain_test.dart`) | Solo local en un mismo dispositivo | **No sincroniza entre dispositivos** pese a existir `001`/`002` (`HALL-01`). Muestra `e.toString()` si hay error (`HALL-04`). |
| Notificaciones y FCM | **Parcial** | `lib/main.dart` (`register_fcm_device`, `_setupFcmAfterStartup`) | Registro FCM sí; eventos `notification_events` solo locales | Sí (registro/rotación/deep-link en mocks) | Registro/desactivación FCM sí en POCO; push remoto con app cerrada **no ejecutado** | Falta backend emisor FCM y sync de `public.notification_events` (`HALL-01`). |
| Navegación, deep links y estados vacíos | Sí | `lib/main.dart` (`GoRouter`, `AppLinks`, `NotificationRouteQueued`) | Sí | Sí (`lost_found_domain_test.dart`) | Parcial (navegación UI verificada; deep link externo no probado manualmente en 4C.5) | Suscripciones globales de stream en `main()` sin cancelar explícitamente (`HALL-05`). |

---

## 7. Evaluación de seguridad

- **Validado estáticamente (código y SQL):**
  - Cero claves `service_role`, tokens JWT o secretos hardcodeados en `lib/*.dart` (`4` coincidencias detectadas corresponden exclusivamente a las expresiones regulares de sanitización en `PublicationSyncException.sanitizeMessage`).
  - `config/oauth.local.json` y `android/app/google-services.json` están excluidos en `.gitignore` y no están rastreados por Git (`git ls-files` vacío).
  - RLS habilitado en todas las tablas (`002`, `004`, `005`): `profiles`, `publications`, `threads`, `thread_messages`, `notification_events`, `user_fcm_devices`.
  - `sync_publication_mutation` y `register_fcm_device` usan `auth.uid()` y `SET search_path = ''`, con `EXECUTE` restringido a `authenticated` (`PUBLIC` y `anon` revocados).
  - Bucket `publication-photos` (`003` + `006`) configurado como **privado**, límite `5 MB`, MIME `image/jpeg`, `image/png`, `image/webp`, y validación de prefijo `{auth.uid()}/{publication_id}/...`.
- **Validado mediante pruebas automatizadas (`flutter test`):**
  - Exclusión total de `local_dev` / `dev-*` de RPCs, `sync_outbox` y Storage (`4C.2-10`, `4C.4-02`).
  - Cuarentena y rechazo de borrado de objetos de Storage ajenos (`4C.4-12`).
  - Limpieza e invalidación de URLs firmadas, caché en disco y borradores no publicados al cerrar sesión o cambiar de cuenta (`4C.4-17`, `4C.4-20`).
- **Validado físicamente (POCO M7 Pro 5G + Supabase):**
  - Escaneo de `0` coincidencias sensibles en todos los `*_logcat.txt` de la Fase 4C.5.
  - Verificación en dispositivo con Cuenta A vs Cuenta B: aislamiento de edición/borrado en UI, `threads`/`notification_events` vacíos para Cuenta B, creación/borrado aislado de Cuenta B y vaciado completo de `files/publication_photo_cache/` y `app_flutter/lost_found_photos/` tras `Cerrar sesión`.
- **No validado físicamente:** Ataque directo externo contra PostgREST/Storage con JWT forjado de Cuenta B sobre un objeto/registro privado de Cuenta A (`HALL-03`).

---

## 8. Persistencia y sincronización

Se verificó correspondencia exacta entre la implementación en `lib/lost_found_store.dart`, `lib/publication_sync.dart` y `supabase/migrations/005_publications_sync_guard.sql`:
- **SQLite `schemaVersion = 3`:** tablas `publications`, `sync_outbox` y `storage_cleanup_queue` activas.
- **Protocolo `sync_outbox`:** reclamo atómico por propietario mediante CAS (`in_flight_op_id IS NULL`), `mutation_id` idempotente, `base_server_revision`, `remote_effect_possible` y recuperación de `in_flight` huérfanos en arranque y `AppLifecycleState.resumed`.
- **Secuencia H-14 y limpieza diferida:** creación remota con `p_photo_path = null` (`rev=0 -> rev>=1`) antes de subir binario a `publication-photos`, `pending_remote_photo_path` durante reemplazos, y encolado en `storage_cleanup_queue` únicamente tras confirmación remota, respetando referencias locales (`isStorageObjectReferencedLocally`).
- **Pull incremental y resumen:** páginas de `50` registros por `sync_cursor:<uid>` y reconciliación de resumen (`200` por página, `last_full_summary_at:<uid>`) protegiendo mutaciones locales pendientes y tombstones.
- **Aislamiento de sesión:** `photo_cache_owner_id` en `session_meta` garantiza conservar la caché offline en reinicios del mismo usuario y limpiar disco, memoria y borradores ajenos al cerrar sesión o cambiar de cuenta (preservando entradas `delete` con tombstone del propietario activo en `outboxByPublicationId`).

---

## 9. Interfaz y experiencia de usuario

- **Consistencia y navegación:** Material 3 limpio con 5 pestañas (`Pendientes`, `Coincidencias`, `Chat`, `Avisos`, `Historial`) y rutas `GoRouter` (`/`, `/publication/:id`, `/chat/:threadId`).
- **Estados visibles y formularios:** `_SyncStatusChip` para los 6 estados de sincronización, `_SyncGlobalBanner`, `_ConflictResolutionCard`, y validación inline en `_PublicationFormDialog` (corregido el overflow del selector de categoría en 4C.5).
- **Cámara, galería y offline:** `_PublicationPhotoView` maneja carga, caché offline y errores `403`/`404`/sin red con botón de reintento; la captura con cámara y galería funcionan en dispositivo físico sin recompresión destructiva.
- **Detalle menor abierto:** Dos puntos de chat (`LostFoundDetailPage` línea `3043` y `DirectThreadChatPage` línea `3524`) muestran `'$e'` / `e.toString()` en lugar de un mensaje mapeado (`HALL-04`).

---

## 10. Pruebas y compilación

- **Estado de análisis y pruebas (última corrida verificada en cierre 4C.5):**
  - `flutter analyze`: **`No issues found!`** (`7.3s`).
  - `flutter test --reporter expanded`: **`61/61` pruebas aprobadas**:
    - `test/lost_found_domain_test.dart`: `25` pruebas (SQLite FFI + mocks OAuth/FCM + widget tests).
    - `test/publication_sync_test.dart`: `16` pruebas (SQLite FFI + gateway simulado 4C.3).
    - `test/publication_sync_4c4_test.dart`: `20` pruebas (SQLite FFI + fakes + widget tests 4C.4 y regresiones `4C.4-19`, `4C.4-20`).
- **Pruebas reales contra Supabase y POCO M7 Pro 5G:**
  - Registro/desactivación FCM (4B) y ciclo completo `E2E-AUTH-01..04`, `E2E-PUB-01..06`, `E2E-PHO-01..09`, `Bloque 5` offline/recuperación, `E2E-CONF-01` interrupción en vuelo, aislamiento Cuenta A/B y limpieza física de cachés al cerrar sesión (`APP_04_CIERRE_FASE_4C_5.md`).
- **Compilación Android:**
  - `flutter build apk --debug --dart-define-from-file=config/oauth.local.json` exitoso (`build/app/outputs/flutter-apk/app-debug.apk`, `206,570,733` bytes, instalado con `Success` en `DYT46HZPGAYHY96L`).
- **Escenarios fuera de ejecución física:** Verificación directa con JWT forjado externo, conflicto concurrente simultáneo entre dos teléfonos reales y recepción de push FCM remoto con app terminada.

---

## 11. Configuración y preparación del entregable

- **`pubspec.yaml` y `pubspec.lock`:** Dependencias coherentes (`flutter_bloc`, `go_router`, `equatable`, `supabase_flutter`, `google_sign_in`, `firebase_core`, `firebase_messaging`, `image_picker`, `sqflite`, `path`, `path_provider`, `uuid`, `app_links`; `flutter_lints` y `sqflite_common_ffi` en dev). Todas se utilizan en el proyecto.
- **Configuración Android:** `namespace` y `applicationId = "com.edgar.lostfound"`, `MainActivity.kt` en `com/edgar/lostfound/`, permisos `INTERNET`, `POST_NOTIFICATIONS`, `CAMERA`, `READ_EXTERNAL_STORAGE` (`maxSdkVersion="32"`), `com.google.gms.google-services` configurado. El build `release` usa `signingConfigs.getByName("debug")` (`HALL-06`).
- **Portabilidad y secretos:** `config/oauth.example.json` documenta los `--dart-define` requeridos sin exponer claves; `config/oauth.local.json` y `google-services.json` permanecen locales e ignorados por Git.
- **Documentación y limpieza:** `APP_04_CONFIGURACION_LOCAL_OAUTH.md` explica con claridad cómo compilar/ejecutar; sin embargo, `README.md` quedó desactualizado respecto a Fase 4C y existen 22 documentos `APP_04_*.md` en la raíz (`HALL-07`). En el teléfono se limpió `/sdcard/Download/e2e_4c5`; en Supabase remoto quedan registros etiquetados `[E2E-4C5]` si se desea depurarlos posteriormente.

---

## 12. Hallazgos clasificados por severidad

### `HALL-01` — Severidad: **Medio**
- **Descripción:** Mensajería 1:1 (`threads`, `thread_messages`) y eventos de notificación (`notification_events`) operan únicamente en SQLite local, sin sincronización con Supabase ni emisor backend de push FCM.
- **Evidencia:** Ausencia de llamadas `.from('threads')`, `.from('thread_messages')` o `.from('notification_events')` en `lib/*.dart`; `DirectThreadChatPage` y `LostFoundDetailPage` llaman directamente a `bloc.store`.
- **Archivo relacionado:** `lib/main.dart` (`L3030`, `L3468-L3545`, `L2719`), `lib/lost_found_store.dart`.
- **Consecuencia:** El chat y los avisos funcionan localmente en un mismo dispositivo, pero un mensaje enviado por el usuario B en un teléfono no llega remotamente al usuario A en otro dispositivo.
- **Corrección recomendada:** Implementar `ChatSyncGateway` / suscripción Supabase para `threads` y `thread_messages`, y una Edge Function/servicio backend para `notification_events` y envío push FCM.

### `HALL-02` — Severidad: **Medio**
- **Descripción:** Arquitectura monolítica en 4 archivos de gran tamaño dentro de `lib/` sin separación por carpetas `domain/`, `data/` y `presentation/`.
- **Evidencia:** `main.dart` (`4,151` líneas), `publication_sync.dart` (`3,168`), `lost_found_store.dart` (`2,761`) y `lost_found_domain.dart` (`1,474`).
- **Archivo relacionado:** `lib/`.
- **Consecuencia:** Mayor complejidad cognitiva y de mantenimiento al mezclar UI, BLoC, gateways e inicialización en `main.dart`.
- **Corrección recomendada:** Refactorizar gradualmente en módulos por capa manteniendo contratos y pruebas existentes.

### `HALL-03` — Severidad: **Medio**
- **Descripción:** Caché `publication_photo_cache/` sin política de evicción LRU/límite de cuota y escenarios de ataque externo con JWT forjado o conflicto real simultáneo no ejecutados físicamente en vivo.
- **Evidencia:** `PublicationPhotoService._writeValidatedBytesToCache` (`lib/publication_sync.dart:3036-3057`) y sección 11 de `APP_04_CIERRE_FASE_4C_5.md`.
- **Archivo relacionado:** `lib/publication_sync.dart`, `APP_04_CIERRE_FASE_4C_5.md`.
- **Consecuencia:** Posible crecimiento acumulativo de caché en sesiones largas de un mismo usuario; validación de conflictos concurrentes sustentada en pruebas automatizadas (`4C.4-15`, `4C.4-16`) y revisión SQL más que en choque en vivo de dos dispositivos.
- **Corrección recomendada:** Añadir cuota máxima/LRU a `publication_photo_cache/` y ejecutar prueba opcional de conflicto con dos dispositivos simultáneos si se requiere demostración en vivo.

### `HALL-04` — Severidad: **Bajo**
- **Descripción:** Exposición de `e.toString()` / `'$e'` en errores de creación o carga de chat privado.
- **Evidencia:** `lib/main.dart:3043` (`SnackBar(content: Text('$e'))`) y `lib/main.dart:3524` (`_error = e.toString()`).
- **Archivo relacionado:** `lib/main.dart`.
- **Consecuencia:** El usuario podría ver prefijos técnicos (`Bad state: ...`) en caso de error inesperado en chat.
- **Corrección recomendada:** Reemplazar por mensajes amigables en español mediante un helper similar a `friendlySyncErrorMessage`.

### `HALL-05` — Severidad: **Bajo**
- **Descripción:** Listeners de `AppLinks.uriLinkStream`, `FirebaseMessaging.onMessage` y `FirebaseMessaging.onMessageOpenedApp` registrados sin guardar referencia `StreamSubscription`.
- **Evidencia:** `lib/main.dart:346`, `L372`, `L474` (protegidos con `!bloc.isClosed`).
- **Archivo relacionado:** `lib/main.dart`.
- **Consecuencia:** Impacto práctico nulo durante la vida normal de la app (viven en `main()`), pero mejorable para limpieza explícita en pruebas o reinicios de contenedor.
- **Corrección recomendada:** Almacenar y cancelar las suscripciones si se encapsula el bootstrap en un coordinador de aplicación.

### `HALL-06` — Severidad: **Bajo**
- **Descripción:** Configuración `release` de Android firmada temporalmente con `signingConfigs.getByName("debug")` y comentarios `TODO` de plantilla Flutter.
- **Evidencia:** `android/app/build.gradle.kts:19` y `L35-L37`.
- **Archivo relacionado:** `android/app/build.gradle.kts`.
- **Consecuencia:** No afecta la entrega académica ni el APK debug validado, pero impide publicar un AAB/APK de producción en Google Play.
- **Corrección recomendada:** Configurar `key.properties` y keystore de release únicamente si se planea distribución pública.

### `HALL-07` — Severidad: **Bajo**
- **Descripción:** `README.md` desactualizado respecto a Fase 4C y acumulación de 22 documentos históricos `APP_04_*.md` en la raíz del proyecto.
- **Evidencia:** `README.md` (`45` líneas) no describe `config/oauth.local.json`, migraciones `001`–`006` ni la sincronización Offline-First 4C.
- **Archivo relacionado:** `README.md`, raíz de `lost_found_oauth_fcm_app`.
- **Consecuencia:** Un revisor externo debe consultar `APP_04_CONFIGURACION_LOCAL_OAUTH.md` y los cierres `APP_04_CIERRE_FASE_*.md` para conocer el estado real completo.
- **Corrección recomendada:** Actualizar `README.md` con las instrucciones actuales y mover documentos de auditoría/cierre previos a una carpeta `docs/` al preparar la entrega final.

### `HALL-08` — Severidad: **Informativo**
- **Descripción:** Cambios acumulados de las fases 4A–4C.5 pendientes de commit en el repositorio Git local (`git log` contiene únicamente el commit inicial `ac3daed`).
- **Evidencia:** `git status --short` y `git log -5 --oneline`.
- **Consecuencia:** Sin impacto funcional; se mantiene intacto por regla de no realizar commits sin autorización expresa.
- **Corrección recomendada:** Realizar un commit limpio cuando el usuario apruebe la entrega (verificando que `config/oauth.local.json` y `google-services.json` sigan ignorados).

### `HALL-09` — Severidad: **Informativo**
- **Descripción:** Artefacto `build/app/outputs/flutter-apk/app-debug.apk` (`206.57 MB`) generado localmente y datos de prueba `[E2E-4C5]` aún presentes en Supabase remoto.
- **Evidencia:** Listado de `build/app/outputs/flutter-apk/` y `APP_04_CIERRE_FASE_4C_5.md`.
- **Consecuencia:** Ninguna sobre el código; los registros `[E2E-4C5]` pueden conservarse como evidencia o depurarse luego con autorización expresa.
- **Corrección recomendada:** Conservar o limpiar `[E2E-4C5]` en Supabase según criterio de evaluación.

---

## 13. Limitaciones conocidas

1. **Chat 1:1 y notificaciones de negocio son locales:** La interfaz y persistencia SQLite existen y funcionan en un dispositivo, pero no sincronizan remotamente ni envían push entre dos teléfonos distintos (`HALL-01`).
2. **Emisión push FCM:** El cliente registra/rota/desactiva tokens en `public.user_fcm_devices` y procesa payloads entrantes, pero no existe backend/Edge Function emisor en este repositorio.
3. **Reconexión pasiva en primer plano:** Sin interacción del usuario ni reintento programado activo, la sincronización automática depende del cambio de ciclo de vida (`resumed`), reintento con backoff o timer periódico de 15 minutos.
4. **Caché de disco sin cuota LRU:** `publication_photo_cache/` se limpia al cerrar o cambiar sesión, pero no aplica evicción automática por tamaño dentro de una misma sesión.

---

## 14. Riesgos residuales

- **Riesgo de expectativa funcional en demostración multi-dispositivo de Chat/Push:** Si un evaluador intenta enviar un mensaje de chat desde el teléfono B y espera verlo instantáneamente en el teléfono A, no ocurrirá porque `threads`/`thread_messages` son locales (`HALL-01`).
- **Riesgo de mantenibilidad a mediano plazo:** Evolucionar `lib/main.dart` (`4,151` líneas) sin modularización incrementa la probabilidad de regresiones (`HALL-02`).
- **Riesgo de firma/despliegue en producción:** El APK debug actual requiere configuración de keystore propio si se migra fuera de entorno académico/pruebas (`HALL-06`).

---

## 15. Recomendaciones (Plan de acción sugerido, sin ejecutar en esta auditoría)

1. **Inmediatas antes de la entrega (documentación y orden):**
   - Actualizar `README.md` integrando `config/oauth.example.json`, `--dart-define-from-file=config/oauth.local.json`, migraciones `001`–`006` y aclarando explícitamente el alcance local del chat/avisos frente al alcance remoto sincronizado de publicaciones, fotos y tokens FCM.
   - Reemplazar los dos `'$e'` / `e.toString()` en chat (`lib/main.dart:3043,3524`) por mensajes amigables.
   - Opcionalmente organizar los `APP_04_*.md` en `docs/` y registrar un commit autorizado.
2. **Evolutivas post-entrega (si se busca producto multi-dispositivo completo):**
   - Implementar sincronización remota de `threads`, `thread_messages` y `notification_events` + Edge Function emisora de FCM.
   - Modularizar `lib/` en `domain/`, `data/` y `presentation/`, y añadir límite LRU en `publication_photo_cache/`.

---

## 16. Veredicto final

### **B. LISTA PARA ENTREGA CON OBSERVACIONES**

**Justificación basada en evidencias:**
No existen defectos **Críticos** ni **Altos** abiertos: la aplicación compila, pasa `flutter analyze` con `0` problemas y `61/61` pruebas automatizadas, protege secretos y credenciales fuera de Git, aplica RLS y Storage privado H-14 en Supabase, y demostró funcionamiento real en el **Xiaomi POCO M7 Pro 5G** para Google OAuth 2.0, CRUD Offline-First de publicaciones, cámara/galería y validación de fotografías, recuperación tras corte real de red e interrupción de proceso, aislamiento entre dos cuentas Google y limpieza de cachés privadas al cerrar sesión.

Se asigna la categoría **B** (y no **A**) porque permanecen **3 hallazgos Medios** y **4 Bajos** documentados con transparencia: principalmente que la mensajería 1:1 y los avisos (`threads`, `thread_messages`, `notification_events`) operan solo en SQLite local sin sincronización remota ni emisor push backend (`HALL-01`), la estructura monolítica en 4 archivos grandes (`HALL-02`), y la ausencia de cuota LRU en caché de disco junto con escenarios multi-dispositivo concurrentes/JWT forjado no ejecutados en vivo (`HALL-03`), además de `README.md` pendiente de actualización (`HALL-07`).