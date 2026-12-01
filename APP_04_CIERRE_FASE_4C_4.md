# App 04 (`lost_found_oauth_fcm_app`) — Cierre Técnico de Fase 4C.4
**Integración de sincronización Offline-First, fotografías privadas en Storage y resolución de conflictos**

---

## 1. Resumen ejecutivo

La **Fase 4C.4** conecta completamente la infraestructura Offline-First construida en 4C.1–4C.3 (`sync_publication_mutation`, SQLite v3, `sync_outbox`, `storage_cleanup_queue`, `PublicationSyncCoordinator` y `PublicationSyncGateway`) con la aplicación Flutter real (`LostFoundBloc`, `WidgetsBindingObserver`, formularios, listas y pantalla de detalle), añadiendo además el ciclo de vida completo de fotografías sobre el bucket privado `publication-photos` bajo las políticas H-14 corregidas en la migración `006`.

Principales resultados alcanzados:
- **Sincronización no bloqueante y única cola persistente:** todas las operaciones del usuario autenticado con Google OAuth (`SaveNewPublication`, `EditOwnPublication`, `ChangePublicationStatus`, `DeleteOwnPublication`) persisten primero en SQLite v3 y encolan/consolidan en `sync_outbox`, ejecutando la sincronización en segundo plano sin colas paralelas y con prevención de concurrencia (*coalescing* + CAS).
- **Ciclo de vida real integrado:** `_LostFoundHomeState` implementa `WidgetsBindingObserver` para recuperar trabajo `in_flight` interrumpido y disparar sincronización al reanudar la aplicación (`AppLifecycleState.resumed`), además de sincronizar al inicio, tras autenticación y manualmente.
- **Secuencia estricta H-14 en 2 pasos y limpieza diferida:** ninguna fotografía intenta subirse a Storage antes de existir la publicación remota (`p_photo_path = null`), todas las fotografías se validan por *magic bytes* (`JPEG`/`PNG`/`WEBP`) y tamaño (`<= 5 MB`), los reemplazos usan `pending_remote_photo_path`, las eliminaciones de Storage solo se encolan tras confirmación del servidor y nunca borran objetos referenciados ni ajenos.
- **Visualización segura offline/online y UI de conflictos:** se incorporó `PublicationPhotoService` (caché local validada en disco + caché en memoria de URLs firmadas con renovación automática), visualización de los **6 estados de sincronización** y flujo explícito en español para resolver `conflict_paused` y `reconcile_required` respetando tombstones terminales.
- **Validación local completa:** `flutter analyze` finalizó sin advertencias (`No issues found!`), `flutter test --reporter expanded` aprobó **59/59** pruebas (41 previas + 18 nuevas 4C.4) y `flutter build apk --debug` generó el APK debug sin errores. Las pruebas contra Supabase real y dispositivo físico Android permanecen pendientes para la Fase **4C.5**.

---

## 2. Archivos modificados y creados

| Archivo | Acción | Propósito principal en 4C.4 |
| --- | --- | --- |
| `lib/lost_found_store.dart` | Modificado | `documentsDirectoryProvider`, `deleteOwnedForRemoteSync`, `markOutboxPhotoUploadedCas`, `advanceOutboxAfterCreationForPendingPhotoCas`, `resetOutboxEntryForManualRetry`, parámetro `incrementAttempts` en `recordOutboxFailureCas`, confirmación/limpieza atómica de fotos en `completeOutboxOperationCas`, protección de `photo_uploaded_path` en `isStorageObjectReferencedLocally` y cuarentena segura de rutas foráneas en `claimNextReadyStorageCleanupTaskCas`. |
| `lib/publication_sync.dart` | Modificado | `StorageUploadOutcome`, `SignedPhotoUrlResult`, `uploadStoragePhoto`, `createSignedPhotoUrl` y `downloadStoragePhoto` en `PublicationSyncGateway`/`SupabasePublicationSyncGateway`; flujo H-14 en 2 pasos + reemplazo/eliminación de fotos en `PublicationSyncCoordinator.drainOutbox`; `resolveConflictPausedPublication` y `fetchRemotePublicationForResolution`; servicio `PublicationPhotoService` (`ResolvedPhotoStatus`, `ResolvedPhotoResult`). |
| `lib/main.dart` | Modificado | Integración de `PublicationSyncCoordinator` y `PublicationPhotoService` en `LostFoundBloc`; eventos de sincronización, ciclo de vida y conflictos; `WidgetsBindingObserver` en `_LostFoundHomeState`; `_SyncGlobalBanner`, `_SyncStatusChip` (6 estados), `_PublicationPhotoView`, `_ConflictResolutionCard` y validación/eliminación de fotografía en `_PublicationFormDialog`. |
| `test/publication_sync_test.dart` | Modificado | Implementación de los 3 nuevos métodos de Storage en `_FakePublicationSyncGateway` manteniendo intactas las 16 pruebas 4C.3. |
| `test/publication_sync_4c4_test.dart` | Creado | Suite automatizada con las 18 pruebas obligatorias `4C.4-01`..`4C.4-18` (unitarias, integración con SQLite FFI + fakes y widget tests). |
| `APP_04_CIERRE_FASE_4C_4.md` | Creado | Documento de cierre técnico de Fase 4C.4. |

No se añadieron dependencias en `pubspec.yaml`, no se modificaron las migraciones `supabase/migrations/001..006` ni archivos fuera de `lost_found_oauth_fcm_app`.

---

## 3. Integración con `LostFoundBloc` y ciclo de vida

1. **Única fuente de verdad (`publications` + `sync_outbox`):**
   - `SaveNewPublication`, `EditOwnPublication`, `ChangePublicationStatus` y `DeleteOwnPublication` actualizan SQLite de forma inmediata para mantener respuesta fluida en UI.
   - Para usuarios elegibles (`isRemotePublicationSyncEligibleProfile(user)`: `google_oauth` con UUID válido), encolan o consolidan la operación en `sync_outbox` antes de lanzar sincronización asíncrona.
   - Los perfiles `local_dev` (`dev-*`) quedan estrictamente aislados: no escriben en `sync_outbox`, no tocan Storage ni ejecutan llamadas remotas.
2. **Prevención de concurrencia y *coalescing*:**
   - `LostFoundBloc` coordina el disparo en segundo plano mediante `_syncInFlight` y `_queuedSyncTrigger` (con prioridad `initial > appResumed > manual > periodic`). Si llegan múltiples eventos (`SyncPublicationsRequested`, `AppLifecycleResumed`, mutaciones rápidas) mientras hay un ciclo activo, nunca se inician dos ejecuciones simultáneas; al concluir `_runBackgroundSync`, `_onSyncExecutionFinished` consume la solicitud acumulada en un único ciclo adicional.
   - A nivel de base de datos, `PublicationSyncCoordinator` y `LostFoundStore` mantienen el bloqueo CAS (`in_flight_op_id IS NULL`).
3. **Ciclo de vida y recuperación:**
   - `_LostFoundHomeState` mezcla `WidgetsBindingObserver`, registra el observador en `initState`, lo elimina en `dispose` y ante `AppLifecycleState.resumed` despacha `AppLifecycleResumed()`.
   - En `InitializeWorkspace`, `SignInGoogleRequested`, `_ExternalAuthStateChanged` (`signedIn`) y `AppLifecycleResumed`, se vincula/aísla sesión (`handleSessionChanged`, `clearForSessionChange`), se invoca `recoverInterruptedWork()` y se dispara sincronización si existe sesión elegible activa.
   - Al cerrar sesión, expirar la sesión o ejecutarse `LostFoundBloc.close()`, se cancelan `_retryTimer`, `_periodicTimer` y `_authSub`, y se limpian las cachés de sesión y calibración de reloj.

---

## 4. Flujo de fotografías y Storage implementado

1. **Validación previa al guardado y subida:**
   - Tanto `_PublicationFormDialog._pickPhoto` como `_onSaveNew`/`_onEditOwn` y `drainOutbox`/`SupabasePublicationSyncGateway.uploadStoragePhoto` validan existencia del archivo, firma binaria real (*magic bytes* JPEG, PNG o WEBP) y límite estricto de `5 MB` (`5,242,880` bytes), además de ruta canónica `{owner_id}/{publication_id}/{uuid}.{ext}`.
2. **Secuencia estricta H-14 en creación con foto:**
   - **Paso 1:** Con `base_server_revision = 0`, `drainOutbox` envía siempre `sync_publication_mutation(p_expected_server_revision: 0, p_photo_path: null)` aunque exista `pending_remote_photo_path`. Si el servidor confirma (`applied` o `already_applied`), `advanceOutboxAfterCreationForPendingPhotoCas` fija `base_server_revision = appliedRev >= 1`, emite nuevo `mutation_id` y mantiene la entrada lista en `sync_outbox`.
   - **Paso 2:** Con `base_server_revision >= 1`, si `payload['photo_uploaded_path'] != desiredPendingPhoto`, valida y sube el binario a `publication-photos` (`upsert: false`, tratando HTTP `409`/duplicado como idempotente) y registra `photo_uploaded_path` bajo CAS (`markOutboxPhotoUploadedCas`). Luego asocia la ruta en el servidor mediante `sync_publication_mutation(p_photo_path: desiredPendingPhoto)`.
   - **Confirmación:** Solo tras respuesta exitosa del RPC, `completeOutboxOperationCas(confirmedRemotePhotoPath: desiredPendingPhoto)` promueve `pending_remote_photo_path` a `remote_photo_path`, limpia `pending_remote_photo_path` y elimina la entrada de `sync_outbox`.
   - **Resiliencia ante fallos:** Un corte de red tras el Paso 1 conserva `base_server_revision = 1` sin duplicar la publicación; un corte tras subir el binario pero antes de asociarlo conserva `photo_uploaded_path`, evitando re-subir el binario al reanudar.
3. **Reemplazo y eliminación de fotografía:**
   - Al editar reemplazando foto, `remote_photo_path` anterior permanece intacto hasta la confirmación remota y la nueva ruta viaja en `pending_remote_photo_path`. Una vez confirmada la asociación, `previous_photo_path` se encola en `storage_cleanup_queue` (`photo_replaced`).
   - Al quitar la foto (`removePhoto: true`), se marca `clear_remote_photo: true` en el payload hasta la confirmación del servidor, tras lo cual se limpia `remote_photo_path` y se encola el objeto previo (`photo_removed`).
4. **Eliminación con tombstones y protección de Storage:**
   - Borradores puros locales (`base_server_revision == 0` y sin despacho previo) se descartan limpiamente en local sin crear tombstones ni llamadas remotas.
   - Publicaciones sincronizadas o posiblemente despachadas usan `deleteOwnedForRemoteSync`: marcan `deleted_at`, limpian hilos/notificaciones locales y encolan `delete` en `sync_outbox`. Solo tras recibir `applied_tombstone` o `already_deleted`, se encola el objeto remoto en `storage_cleanup_queue`.
   - `drainStorageCleanupQueue` verifica pertenencia a `auth.uid()`, rechaza/cuarentena rutas ajenas (`FORBIDDEN_FOREIGN_STORAGE_OBJECT`), difiere el borrado si `isStorageObjectReferencedLocally` detecta referencias activas (incluyendo `photo_uploaded_path`), trata `404` como completado y reintenta errores transitorios con backoff.

---

## 5. UI de estados de sincronización y resolución de conflictos

1. **Estados visibles por publicación (`_SyncStatusChip`):**
   - `Pendiente de sincronización`
   - `Sincronizando`
   - `Sincronizado`
   - `Error recuperable` (con botón directo **Reintentar sincronización**)
   - `Conflicto pendiente`
   - `Requiere reconciliación`
   *(Más etiqueta informativa `Solo en este dispositivo` para cuentas locales de desarrollo).*
2. **Banner global y acción manual:**
   - `LostFoundHome` añade botón de sincronización manual en el `AppBar` y `_SyncGlobalBanner` con conteo resumido en español cuando hay actividad pendiente, sincronización en curso o conflictos.
3. **Resolución explícita de `conflict_paused` y `reconcile_required` (`_ConflictResolutionCard`):**
   - Muestra diagnóstico claro en español (`friendlySyncErrorMessage`) sin filtrar excepciones crudas, JWTs, URLs firmadas ni rutas locales de sistema de archivos.
   - Si el servidor está accesible, muestra vista previa resumida de la versión remota.
   - Permite **Usar versión del servidor** (con diálogo de confirmación), **Verificar estado en el servidor** (en `reconcile_required` vía `autoSafe`) y **Reenviar mis cambios locales** únicamente cuando no existe un tombstone terminal remoto conocido (`TOMBSTONE_TERMINAL` / `CONFLICT_DELETED_REMOTE`).
   - Mientras la publicación permanece en `reconcile_required`, se bloquean tanto en SQLite como en la UI las acciones de edición, cambio de estado y eliminación.

---

## 6. Manejo de caché y URLs firmadas

El servicio `PublicationPhotoService` (`lib/publication_sync.dart`) y el widget `_PublicationPhotoView` (`lib/main.dart`) implementan:
- **Resolución en capas (`resolvePhoto`):**
  1. Archivo local vigente (`local_photo_path`) si existe en disco.
  2. Caché local persistente validada (`<AppSupportDir>/publication_photo_cache/<hash_compacto>.<ext>`): verifica firma binaria real (`JPEG`/`PNG`/`WEBP` y `<= 5 MB`) antes de renderizar y funciona **sin conexión**.
  3. Descarga autenticada desde el bucket privado `publication-photos` mediante `downloadStoragePhoto`, validando bytes y escribiendo de forma atómica (`.tmp` -> `rename`).
- **URLs firmadas bajo demanda (`getSignedUrlForObject`):**
  - Almacena en memoria la `SignedPhotoUrlResult` por `objectPath` vinculada al `userId` autenticado.
  - Reutiliza la URL mientras su expiración supere el margen de renovación (`signedUrlRefreshMargin = 45s` por defecto sobre TTL `300s`).
  - Renueva automáticamente al acercarse o vencer la expiración, o cuando `forceRefresh == true`.
  - Limpia íntegramente la caché en memoria al cambiar o cerrar sesión (`clearForSessionChange`).
- **Degradación segura en UI:** maneja sin romper la interfaz respuestas `404` (*Fotografía no disponible en el servidor*), `403` (*No tienes permisos para acceder a esta fotografía*), ausencia de conexión (*Fotografía disponible al recuperar conexión e iniciar sesión*) o binarios corruptos, ofreciendo botón de reintento cuando aplica.

---

## 7. Resultados exactos de pruebas y validaciones

### Validaciones estáticas y de compilación ejecutadas
| Comando | Alcance | Resultado real observado |
| --- | --- | --- |
| `dart format lib/lost_found_store.dart lib/publication_sync.dart lib/main.dart test/publication_sync_test.dart test/publication_sync_4c4_test.dart` | Formato de archivos modificados y creados | Exitoso (`5 files (0 changed)` en la verificación final). |
| `flutter analyze` | Análisis estático del proyecto completo | `No issues found!` (exit code 0). |
| `flutter build apk --debug` | Compilación APK debug Android | Exitoso: `√ Built build\app\outputs\flutter-apk\app-debug.apk` (165.5s, exit code 0). |

### Suite automatizada ejecutada (`flutter test --reporter expanded`)
Resultado total: **59/59 pruebas aprobadas** (exit code 0, 0 fallidas, 0 omitidas).

1. **Pruebas unitarias y de integración existentes preservadas (41/41 aprobadas):**
   - `test/lost_found_domain_test.dart`: **25 pruebas aprobadas** (dominio, coincidencias, filtros, chat, FCM 4B, OAuth/BLoC, GoRouter y 12 pruebas 4C.2 `4C.2-01`..`4C.2-12`).
   - `test/publication_sync_test.dart`: **16 pruebas aprobadas** (`4C.3-01`..`4C.3-16` con SQLite FFI y gateway simulado).

2. **Pruebas nuevas Fase 4C.4 (`test/publication_sync_4c4_test.dart` — 18/18 aprobadas con SQLite FFI, mocks/fakes y `testWidgets`):**
   - `4C.4-01`: Creación offline de publicación, persistencia local, encolado en `sync_outbox` sin red y badge *Pendiente de sincronización*.
   - `4C.4-02`: Sincronización posterior hacia *Sincronizado* y aislamiento total de `local_dev`.
   - `4C.4-03`: Creación con fotografía ejecutando la secuencia estricta H-14 en 2 pasos (`p_photo_path = null` -> upload -> asociación).
   - `4C.4-04`: Fallo de red posterior a la creación remota conservando `base_server_revision = 1` y reanudando sin duplicar la publicación.
   - `4C.4-05`: Fallo durante la subida conservando `local_photo_path` y `pending_remote_photo_path` en `retry_wait`.
   - `4C.4-06`: Reanudación de subida pendiente y omisión de re-subida binaria tras fallo de RPC usando `photo_uploaded_path`.
   - `4C.4-07`: Validación de formato real (`JPEG`/`PNG`/`WEBP`) y límite de `5 MB` previa a la subida.
   - `4C.4-08`: Reemplazo de fotografía conservando `remote_photo_path` previo hasta confirmación del servidor.
   - `4C.4-09`: Limpieza diferida vía `storage_cleanup_queue` únicamente tras confirmación (cero borrados en conflicto).
   - `4C.4-10`: Eliminación por tombstone con limpieza diferida vs descarte limpio de borradores offline puros.
   - `4C.4-11`: Protección en `storage_cleanup_queue` de archivos referenciados localmente.
   - `4C.4-12`: Prevención de eliminación de objetos ajenos fuera de `{auth.uid()}/...` en Store, Gateway y cola (cuarentena segura).
   - `4C.4-13`: *Widget test* con `WidgetsBindingObserver` (`AppLifecycleState.resumed`), recuperación de `in_flight` y sincronización en UI.
   - `4C.4-14`: Prevención de sincronizaciones concurrentes mediante *coalescing* en `LostFoundBloc`.
   - `4C.4-15`: *Widget test* de `conflict_paused`, UI de resolución (*Usar versión del servidor*, *Reenviar cambios*) y bloqueo ante tombstone terminal.
   - `4C.4-16`: *Widget test* de `reconcile_required` bloqueando edición/borrado en Store/UI y ejecutando reconciliación segura.
   - `4C.4-17`: Caché de URLs firmadas, hit antes de expirar, renovación automática al acercarse a expiración, invalidación por cambio de sesión y sanitización de tokens.
   - `4C.4-18`: *Widget test* de caché persistente de fotos offline, renderizado sin conexión y manejo graceful de `404`, `403` y modo sin conexión.

### Pruebas NO ejecutadas en Fase 4C.4 (alcance de Fase 4C.5)
- **Pruebas contra Supabase remoto real:** **NO ejecutadas** en esta fase. Todos los tests automatizados de 4C.4 se ejecutaron contra SQLite FFI real + implementaciones falsas/mock de `PublicationSyncGateway` y `AuthSessionGateway`.
- **Pruebas en dispositivo físico Android:** **NO ejecutadas** en esta fase (captura real con cámara/galería del sistema operativo, red móvil real, interrupción de proceso en Android, OAuth Google real y push FCM).

---

## 8. Checklist de seguridad y contratos

- [x] Sin credenciales reales, claves `service_role` ni tokens hardcoded en el código cliente.
- [x] Sanitización activa de JWTs, `Bearer`, `token=`, `apikey=`, `X-Amz-Signature=` y `Signature=` en `PublicationSyncException.sanitizeMessage` y mensajes amigables de UI sin excepciones crudas ni rutas internas.
- [x] Cumplimiento estricto del contrato H-14 (`006`): creación remota inicial siempre con `p_photo_path = null`; subida al bucket privado `publication-photos` bajo `{owner_id}/{publication_id}/{filename}` solo tras existir la fila remota.
- [x] Validación binaria real por *magic bytes* (`JPEG`, `PNG`, `WEBP`) y límite `<= 5 MB` antes de persistir/subir y al cachear descargas.
- [x] Respeto estricto a tombstones terminales (`005 TOMBSTONE_TERMINAL`): ningún flujo de rebase ni resolución permite reactivar una publicación eliminada en el servidor.
- [x] Prohibición estricta de eliminar objetos de Storage sin confirmación previa y prohibición de eliminar objetos fuera del prefijo del usuario autenticado (`auth.uid()`).
- [x] Perfiles `local_dev` / `dev-*` excluidos de `sync_outbox`, `storage_cleanup_queue`, RPCs y Storage.
- [x] No se modificaron migraciones SQL (`001..006`) ni políticas RLS remotas ni configuraciones de Supabase.

---

## 9. Riesgos residuales y limitaciones conocidas

1. **Verificación de integración end-to-end contra Supabase real pendiente:** el comportamiento real de `Supabase.instance.client.storage.uploadBinary`, `createSignedUrl` y `download` contra el proyecto `lost-found-app` (`oowlnllociimusravqfy`) y las políticas RLS `006` se validó a nivel de firma/compilación y contratos en mocks, pero requiere ejecución real en 4C.5.
2. **Límite de tamaño al seleccionar desde cámara/galería:** `ImagePicker().pickImage(..., imageQuality: 82)` reduce tamaño, pero imágenes de muy alta resolución en PNG/WEBP o sensores modernos podrían superar 5 MB; actualmente la app las rechaza limpiamente con mensaje claro antes de encolar, sin compresión/re-codificación adicional automática.
3. **Crecimiento de `publication_photo_cache`:** la caché persistente en disco almacena copias validadas para lectura offline sin política de evicción LRU automática en 4C.4 (adecuado para volumen académico moderado; puede añadirse cuota LRU si crece el uso).
4. **Reconexión pasiva mientras la app permanece abierta sin evento de ciclo de vida:** si la red vuelve mientras la app sigue en primer plano sin cambios locales ni reintento programado pendiente, el usuario dispone del botón manual **Sincronizar** y del temporizador periódico de 15 minutos (`enablePeriodicSyncTimer: supabaseReady`).

---

## 10. Preparación para Fase 4C.5 (pruebas reales en Android físico y Supabase)

Para ejecutar la validación final en dispositivo físico Android durante **Fase 4C.5**:
1. Compilar e instalar pasando los `--dart-define` correspondientes (`SUPABASE_URL`, `SUPABASE_ANON_KEY`, `GOOGLE_WEB_CLIENT_ID`, y `google-services.json` / credenciales FCM si aplica).
2. Ejecutar matriz de pruebas reales E2E con dos cuentas Google OAuth distintas (`Usuario A` y `Usuario B`):
   - Alta offline con foto real de cámara/galería -> activar red -> verificar en Supabase DB y bucket `publication-photos` orden H-14 y ruta `{owner_id}/{publication_id}/{filename}`.
   - Modo avión tras creación o durante subida -> reconectar -> confirmar ausencia de duplicados y promoción correcta a `remote_photo_path`.
   - Reemplazo y eliminación de foto -> verificar en Storage que el objeto anterior se elimina únicamente tras confirmar en DB.
   - Tombstone desde otro dispositivo o sesión -> verificar actualización en cliente y bloqueo de reactivación de tombstone terminal.
   - Visualización de foto privada entre `Usuario A` y `Usuario B`, en modo offline (caché local) y expiración de sesión.
   - Simulación de conflicto concurrente entre dos dispositivos verificando UI de resolución (*Conflicto pendiente* / *Requiere reconciliación*).
