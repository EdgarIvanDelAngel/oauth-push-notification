# App 04 (`lost_found_oauth_fcm_app`) — Cierre Técnico de Fase 4C.5
## Validación integral E2E con Supabase y dispositivo físico Android

**Fecha:** 2026-12-01  
**Proyecto:** `lost_found_oauth_fcm_app` (`C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app`)  
**Package Android:** `com.edgar.lostfound`  
**Backend remoto:** Supabase `lost-found-app` (`oowlnllociimusravqfy.supabase.co`), bucket privado `publication-photos` (límite 5 MB, JPEG/PNG/WEBP)  

---

## 1. Resumen ejecutivo

La Fase **4C.5** validó de extremo a extremo la integración real de `lost_found_oauth_fcm_app` contra el proyecto Supabase `lost-found-app` usando un dispositivo físico **Xiaomi POCO M7 Pro 5G** (`2409FPCC4G`, serial ADB `DYT46HZPGAYHY96L`, Android 15 / API 35, `1080x2400`).

Durante la validación física y las inspecciones de SQLite/disco se ejecutaron flujos reales de:
- Autenticación Google OAuth 2.0 y cambio entre dos cuentas autorizadas (Cuenta A y Cuenta B).
- Creación, consulta, edición, cambio de estado y borrado por tombstone de publicaciones `[E2E-4C5]`.
- Carga, reemplazo con limpieza diferida en Storage (`storage_cleanup_queue`), rechazo local de archivos > 5 MB y MIME/magic bytes inválidos (`.gif`, `.jpg` falso), captura real con cámara, descarga autenticada desde bucket privado y renderizado offline desde caché en disco.
- Corte real de red móvil/Wi-Fi (`svc wifi disable` / `svc data disable`), persistencia offline entre `am force-stop`, reintento con `retry_wait` y recuperación automática, además de interrupción en vuelo durante sincronización (`remote_effect_possible=1`).
- Aislamiento multiusuario y limpieza de cachés privadas/contexto local al cerrar sesión y cambiar de cuenta.

Asimismo, se detectaron y corrigieron **cuatro defectos reales** surgidos durante las pruebas físicas e inspección de estado en disco, cubiertos con nuevas pruebas de regresión (`4C.4-19` y `4C.4-20`), cerrando con `flutter analyze` en `No issues found!`, `61/61` pruebas automatizadas aprobadas y reverificación física en el teléfono.

**Regla de datos preservada:** Las publicaciones y registros preexistentes ajenos a `[E2E-4C5]` (incluida `Cargador`, `c861bb32-efb0-4183-a011-1b02d745aac3`, `rev=1`, `recovered`) permanecieron intactos, sin modificaciones ni eliminaciones destructivas de migraciones, RLS u OAuth. Al concluir, se eliminó la carpeta temporal `/sdcard/Download/e2e_4c5` del teléfono y se dejó activa la sesión de la cuenta principal.

---

## 2. Entorno físico, backend y cuentas de prueba

- **Dispositivo:** Xiaomi POCO M7 Pro 5G (`model:2409FPCC4G`, `device:citrine`, serial ADB `DYT46HZPGAYHY96L`, Android 15 / API 35, build `AP3A.240905.015.A2`).
- **Cuenta A (principal):** `edgarivandelangel.gary@gmail.com` (`owner_id = efc1bb8a-ef42-4f63-8d81-999539d289ce`).
- **Cuenta B (segunda cuenta autorizada):** `edgarivandelangelvargas0@gmail.com` (`owner_id = 1c610f1d-1ef3-42ba-84c6-35978b7ec6a7`).
- **Evidencias locales de sesión (scratch fuera del repositorio):**
  - Capturas: `scratch/e2e_4c5/screenshots/` (55 archivos PNG desde `01_launch.png` hasta `10_back_to_account_a.png`).
  - Snapshots SQLite (`lost_found.sqlite`): `scratch/e2e_4c5/db/` (33 snapshots de estado local).
  - Logs sanitizados y dumps UI XML: `scratch/e2e_4c5/logs/` (`*_logcat.txt`, `*_ui.xml`).

---

## 3. Verificación remota de solo lectura en Supabase

Las consultas de solo lectura ejecutadas por el usuario en Supabase SQL Editor y Storage Dashboard confirmaron antes y durante las pruebas físicas:
- Las 4 columnas de sincronización en `public.publications`.
- Las funciones RPC (`sync_publication_mutation` y `register_fcm_device`).
- Los privilegios de roles (sin exposición indebida).
- Las 19 políticas RLS activas y sus expresiones (migraciones `001`–`006`).
- La configuración privada del bucket `publication-photos` (límite de 5 MB y MIME permitidos JPEG/PNG/WEBP).
- La existencia remota de las publicaciones `[E2E-4C5]`, mutaciones y objetos en Storage generados desde el dispositivo durante la validación.

No se ejecutaron sentencias `CREATE`, `ALTER`, `DROP` ni modificaciones de esquema, RLS o configuración OAuth en Supabase.

---

## 4. Suite automatizada, análisis estático y compilación final

Comandos ejecutados tras las correcciones finales en `C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app`:

1. **Formato:**
   - `dart format lib/main.dart lib/lost_found_store.dart lib/publication_sync.dart test/lost_found_domain_test.dart test/publication_sync_4c4_test.dart`
   - Última ejecución tras ajuste final en `lib/main.dart`: `Formatted 1 file (0 changed) in 0.20 seconds.`
2. **Análisis estático:**
   - `flutter analyze` -> **`No issues found!`** (`ran in 7.3s`).
3. **Suite automatizada:**
   - `flutter test --reporter expanded` -> **`00:16 +61: All tests passed!`** (`61/61`, incluyendo regresión `4C.4-19` y `4C.4-20`).
4. **Compilación e instalación en dispositivo físico:**
   - `flutter build apk --debug --dart-define-from-file=config/oauth.local.json` -> `Built build\app\outputs\flutter-apk\app-debug.apk` (`109.7s`).
   - `adb -s DYT46HZPGAYHY96L install -r build/app/outputs/flutter-apk/app-debug.apk` -> `Performing Streamed Install` -> **`Success`**.

---

## 5. Resultados E2E: Autenticación y ciclo de sesión (`E2E-AUTH`)

| ID | Caso | Resultado | Evidencia observada |
| :--- | :--- | :--- | :--- |
| `E2E-AUTH-01` | Inicio de sesión real con Google OAuth 2.0 (Cuenta A) | **Aprobada** | Cuenta `edgarivandelangel.gary@gmail.com` autenticada como `efc1bb8a-ef42-4f63-8d81-999539d289ce` (`06_auth_01_primary_ok`). |
| `E2E-AUTH-02` | Recuperación de sesión tras cierre en frío (`am force-stop`) | **Aprobada** | Relanzamiento restaura sesión OAuth/Supabase de Cuenta A tras blindar race de `RefreshUserActivity` (`02_auth_reopen`, regresión `4C.4-19`). |
| `E2E-AUTH-03` | Cierre de sesión (`Cerrar sesión`), desactivación FCM y bloqueo de creación | **Aprobada** | Elimina `active_user_id`, registra `[FCM] Dispositivo desactivado remotamente al cerrar sesión.`, bloquea publicación con `LostFoundAuthSheet` sin `local_dev` (`02_auth_03_signed_out`, `02_auth_03b_auth_sheet`). |
| `E2E-AUTH-04` | Cambio de cuenta Google real (Cuenta A -> Cuenta B) | **Aprobada** | Cierre de sesión e inicio OAuth con `edgarivandelangelvargas0@gmail.com` (`1c610f1d-1ef3-42ba-84c6-35978b7ec6a7`) (`08_signout_before_switch`, `08_auth_04_account_b`). |

---

## 6. Resultados E2E: CRUD de publicaciones y tombstone (`E2E-PUB`)

Publicación de prueba: **`[E2E-4C5] Cuaderno sin foto`** (`id = 0bc503f4-4e7e-419d-926c-6a789e3a8108`).

| ID | Caso | Resultado | Evidencia observada |
| :--- | :--- | :--- | :--- |
| `E2E-PUB-01` | Creación y sincronización remota (`rev=1`) | **Aprobada** | Persistida y sincronizada como `synced`, `rev=1` (`03_pub_01_created`). |
| `E2E-PUB-02` | Visualización en detalle | **Aprobada** | Detalle completo renderizado sin errores (`03_pub_02_detail`). |
| `E2E-PUB-03` | Edición de título (`... editado`) y sincronización (`rev=2`) | **Aprobada** | Incremento verificado a `rev=2`, `synced` (`03_pub_03_edited`). |
| `E2E-PUB-04` | Cambio de estado a `recovered` (`rev=3`) | **Aprobada** | Estado `recovered` y `rev=3` confirmados (`03_pub_04_status`). |
| `E2E-PUB-05` | Persistencia tras `am force-stop` | **Aprobada** | Conserva datos y `rev=3` tras reinicio en frío (`03_pub_05_persisted`). |
| `E2E-PUB-06` | Eliminación lógica por tombstone (`rev=4`) | **Aprobada** | Tombstone `deleted_at=2026-12-01T17:55:55.809757Z`, `rev=4`, sin afectar `Cargador` (`c861bb32-...`) (`03_pub_06_after_delete_tap`). |

---

## 7. Resultados E2E: Fotografías, validaciones, cámara y caché (`E2E-PHO`)

| ID | Caso | Resultado | Evidencia observada |
| :--- | :--- | :--- | :--- |
| `E2E-PHO-01` | Subida JPEG válida (`e2e_4c5_valid_1.jpg`) | **Aprobada** | `[E2E-4C5] Foto JPEG` (`55bb4191-...`), `synced`, ruta `{owner}/{pub}/...` (`04_pho_01_jpeg_saved`). |
| `E2E-PHO-02` | Subida PNG válida (`e2e_4c5_valid.png`) | **Aprobada** | `[E2E-4C5] Foto PNG` (`79df0a62-...`), `rev=2`, `.png` (`04_pho_02_png_saved`). |
| `E2E-PHO-03` | Subida WEBP válida sin recompresión corrupta (`e2e_4c5_valid.webp`) | **Aprobada** | Requirió eliminar `imageQuality: 82`; `[E2E-4C5] Foto WEBP` (`6412de88-...`), `rev=2`, `.webp` (`04_pho_03_webp_saved`). |
| `E2E-PHO-04` | Toma real de fotografía con cámara del dispositivo | **Aprobada** | Captura real `2,363,287` B; `[E2E-4C5] Foto Camara` (`549d88b8-917b-4c7f-b6a8-ccac895eb4ce`), `rev=2`, `synced`, `.../afc536d0-8d35-4c04-81a7-452f552cfc93.jpg` (`07_pho_04a..d`, `07_pho_04_camera_saved`). |
| `E2E-PHO-05` | Rechazo local de imagen > 5 MB (`e2e_4c5_oversize.jpg`, 10.94 MB) | **Aprobada** | Bloqueo antes de subir tras corregir `imageQuality: 82` (`04_pho_05_oversize_fixed`). |
| `E2E-PHO-06` | Rechazo local de MIME/magic bytes inválidos (`.gif` y `.jpg` falso) | **Aprobada** | Rechazados antes de subida (`04_pho_06_gif_fixed`, `04_pho_06a_fake_result`). |
| `E2E-PHO-07` | Descarga autenticada desde bucket privado sin archivo local | **Aprobada** | Borrado el archivo local, se descargó y cacheó en `files/publication_photo_cache/` (`04_pho_07_remote_view`). |
| `E2E-PHO-08` | Renderizado offline desde caché en disco | **Aprobada** | Con red cortada (`ping` -> `Network is unreachable`), renderizó desde caché persistente (`04_pho_08b_remote_cache_offline`). |
| `E2E-PHO-09` | Reemplazo de foto + drenado diferido de `storage_cleanup_queue` | **Aprobada** | `[E2E-4C5] Foto JPEG` reemplazada (`eb309464...` -> `62998fa5...`), `rev=3`, cola de limpieza vaciada (`04_pho_09_replaced`). |

---

## 8. Resultados E2E: Modo offline real, reintentos e interrupción (`Bloque 5` + `E2E-CONF-01`)

- **Creación y edición offline real (`svc wifi disable` + `svc data disable`):** Se creó `[E2E-4C5] Offline Pendiente` (`78f8a9bd-...`), sobrevivió a `am force-stop` offline, se editó a `[E2E-4C5] Offline Pendiente Editada` entrando en `retry_wait` con banner `Error recuperable`, y se recuperó automáticamente ~1.8s tras `next_retry_at` vía `_retryTimer` alcanzando `rev=2`, `synced` (`05_off_01..04`).
- **Interrupción en vuelo (`E2E-CONF-01`):** Se forzó `am force-stop` a ~350 ms durante la subida de `[E2E-4C5] Interrupcion` (`0602f527-...`, quedando `remote_effect_possible=1`); al reabrir recuperó sin duplicados alcanzando `rev=2`, `synced` (`05_off_05a`, `05_off_05b_recovered`).

---

## 9. Aislamiento entre propietarios (Cuenta A vs Cuenta B) y limpieza de cachés/contexto

### 9.1 Pruebas con Cuenta B (`1c610f1d-1ef3-42ba-84c6-35978b7ec6a7`)
- **UI y consultas privadas (`09_iso_02_b_feed`, `09_iso_03_b_detail_foreign`, `09_iso_03b_chat`, `09_iso_03c_avisos`):**
  - `Historial` mostró **`Mis publicaciones (0)`** (y el archivo comunitario resuelto `Cargador` conforme a `publications_select_visible`).
  - `Pendientes` ocultó el botón `Editar mi publicación` en las tarjetas de Cuenta A.
  - El detalle ajeno `[E2E-4C5] Foto Camara` mostró únicamente `Contactar a Edgar Ivan Del Angel Vargas por chat` (sin `Marcar recuperado`, `Marcar entregado` ni `Eliminar`).
  - Tablas locales `threads` y `notification_events`: **0 registros** filtrados para Cuenta B; el tombstone previo de Cuenta A (`0bc503f4-...`) no apareció en la base local de Cuenta B.
- **Publicación y borrado propio de Cuenta B (`09_iso_04_b_own_pub`, `09_iso_05_b_tombstone`):**
  - Creó `[E2E-4C5] Cuenta B Aislamiento` (`b60266af-2124-408b-8ba3-c61d4a281222`) con `e2e_4c5_valid_2.jpg`: `owner_id=1c610f1d-1ef3-42ba-84c6-35978b7ec6a7`, `rev=2`, `synced`, `remote_photo_path=1c610f1d-1ef3-42ba-84c6-35978b7ec6a7/b60266af-2124-408b-8ba3-c61d4a281222/d27eadb0-02e9-4949-9a78-ddae6ea270ad.jpg`, `sync_outbox` y `storage_cleanup_queue` vacíos. Solo su tarjeta mostró `Editar mi publicación` y `Historial` mostró `Mis publicaciones (1)`.
  - Al eliminarla por tombstone (`09_iso_05_b_tombstone`): `rev=3`, `deleted_at=2026-12-01T20:20:28.843182Z`, `sync_status=synced`, `sync_outbox` vacío y `storage_cleanup_queue` drenada. Los registros de Cuenta A permanecieron intactos.

### 9.2 Verificación física tras corrección de limpieza al cerrar sesión y retorno a Cuenta A
- **Antes de `Cerrar sesión`:** `app_flutter/lost_found_photos/` contenía **5 archivos** (`2,434` bloques) y `files/publication_photo_cache/` contenía **2 archivos** (`1d00a1ad27b9ba52575c970f_114.jpg`, `9adf06da4d51a4e55cacd492_114.png`).
- **Después de `Cerrar sesión` (`10_cache_clean_signout`):**
  - `app_flutter/lost_found_photos/`: **vacío** (`0` archivos).
  - `files/publication_photo_cache/`: **vacío** (`0` archivos).
  - `session_meta`: sin `active_user_id` y sin `photo_cache_owner_id`.
  - `publications`: `local_photo_path` en `NULL` para todas las filas sincronizadas.
- **Retorno a Cuenta A (`10_back_to_account_a`):**
  - `active_user_id = efc1bb8a-ef42-4f63-8d81-999539d289ce` y `photo_cache_owner_id = efc1bb8a-ef42-4f63-8d81-999539d289ce`.
  - Intactas las 6 publicaciones activas `[E2E-4C5]` + `Cargador` (`c861bb32-...`); el tombstone de Cuenta B (`b60266af-...`) no se filtró a Cuenta A.
  - Descarga autenticada desde bucket privado regenerada en `files/publication_photo_cache/` (`12b2cf1c6d11e8942533c060_114.jpg`, `9d9953af4dcd29a16d9db75d_114.jpg`, `a8893dd151c057bfceb483bb_114.jpg`, `d745d6c8e21f1746f33db57c_114.jpg`).

---

## 10. Defectos reales detectados y corregidos durante la Fase 4C.5

1. **`ImagePicker` con `imageQuality: 82` (`lib/main.dart`):** Re-codificaba `.webp` válidos a bytes PNG conservando extensión `.webp` (fallo de magic bytes) y recomprimía JPEG de 10.9 MB a 4.93 MB eludiendo la validación local `> 5 MB`. **Corrección:** se eliminó `imageQuality: 82`, pasando a validación directa del archivo original.
2. **Race entre `RefreshUserActivity` de FCM e `InitializeWorkspace` (`lib/main.dart`):** Un refresco temprano durante el arranque en caliente podía sobrescribir `currentUser` restaurado con `null`. **Corrección:** guardia `_workspaceInitialized` y resolución `overrideUser ?? state.currentUser` en `_reloadAll` + prueba de regresión **`4C.4-19`**.
3. **Overflow horizontal en selector de categoría (`lib/main.dart`):** `RIGHT OVERFLOWED BY 41 PIXELS` en `DropdownButtonFormField<String>`. **Corrección:** `isExpanded: true`.
4. **Persistencia residual de cachés de fotografías y borradores en disco tras `Cerrar sesión` / cambio de cuenta (`lib/publication_sync.dart`, `lib/lost_found_store.dart`, `lib/main.dart`):**
   - `clearForSessionChange` solo limpiaba `_signedUrlCache` en memoria; `files/publication_photo_cache/`, copias locales sincronizadas en `app_flutter/lost_found_photos/`, `PaintingBinding.instance.imageCache` y borradores locales no publicados (`baseServerRevision == 0`) o `pendingNotificationRoute` podían persistir tras `Cerrar sesión` o al cambiar de cuenta.
   - **Corrección:**
     - `PublicationPhotoService.clearDiskCache()` (`lib/publication_sync.dart`) para limpiar `publication_photo_cache/` en disco e invalidar `_signedUrlCache`.
     - `LostFoundStore.getPhotoCacheOwnerId`, `savePhotoCacheOwnerId`, `clearPhotoCacheOwnerId` y `pruneSyncedLocalPhotosForSessionChange()` (`lib/lost_found_store.dart`) para limpiar `local_photo_path` y archivos en `lost_found_photos/` únicamente de filas ya sincronizadas con respaldo remoto (preservando borradores locales offline de su propietario).
     - `LostFoundBloc._syncPhotoCachesForSession`, `_clearFlutterImageCache`, `_visibleItemsForUser` y `_loadOutboxForItems` filtrado por propietario (manteniendo soporte de tombstones offline vía `decodedPayload['owner_id']`) + limpieza de `pendingNotificationRoute` en `Cerrar sesión` y `signedOut`, manteniendo intacta la caché offline ante reinicio en frío del mismo usuario.
     - Prueba de regresión **`4C.4-20`** en `test/publication_sync_4c4_test.dart`.

---

## 11. Auditoría de seguridad, limitaciones y dictamen

### Auditoría de logs y código fuente
- Escaneo completo sobre todos los archivos `scratch/e2e_4c5/logs/*_logcat.txt` para `service_role`, `eyJ`, `Bearer `, `sb_publishable`, `sign/`, `token=`: **`0` coincidencias sensibles**.
- Escaneo en `lib/*.dart`: **4 coincidencias**, todas correspondientes exclusivamente a las expresiones regulares de enmascaramiento dentro de `PublicationSyncException.sanitizeMessage` en `lib/publication_sync.dart`.

### Pruebas bloqueadas / no ejecutadas en esta corrida física
- **Ataque directo externo contra PostgREST/Storage con JWT forjado de Cuenta B sobre recurso privado de Cuenta A:** **No ejecutada** fuera de la app por restricción explícita de no extraer tokens OAuth del almacenamiento ni enviar mutaciones/pruebas externas fuera del flujo de la aplicación y SQL de solo lectura. El aislamiento quedó validado a nivel de políticas RLS revisadas en Supabase y mediante flujo real Cuenta A / Cuenta B en la app + SQLite.
- **Conflicto real concurrente desde dos dispositivos simultáneos (`conflict_paused`) y recepción real de push FCM remoto con app terminada:** **No ejecutada** en vivo en esta sesión (cubiertas a nivel de integración BLoC/SQLite en `test/publication_sync_4c4_test.dart` y `test/lost_found_domain_test.dart`).

### Dictamen de Fase 4C.5
La validación integral E2E de la Fase **4C.5** para `lost_found_oauth_fcm_app` queda **aprobada en el alcance ejecutado**, con evidencia física en el Xiaomi POCO M7 Pro 5G, `flutter analyze` limpio (`0` issues) y `61/61` pruebas automatizadas aprobadas tras la última modificación.
