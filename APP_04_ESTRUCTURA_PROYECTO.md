# Estructura del Proyecto — App 04 (`lost_found_oauth_fcm_app`)

**Ubicación:** `C:\Users\Rafa\Documents\Desarrollo Movil\oauth + push notification\lost_found_oauth_fcm_app`  
**Framework:** Flutter (Dart SDK `^3.13.7`) · **Gestor de estado:** `flutter_bloc ^9.1.2` · **Rutas:** `go_router ^18.1.4`

---

## 1. Árbol real del proyecto

*(Excluye carpetas generadas o de IDE: `build/`, `.dart_tool/`, `.gradle/`, `.kotlin/`, `.idea/`.)*

```text
lost_found_oauth_fcm_app/
├── android/
│   ├── app/
│   │   ├── build.gradle.kts              # Configuración Android (applicationId: com.edgar.lostfound)
│   │   └── src/main/
│   │       ├── AndroidManifest.xml       # Permisos (INTERNET, POST_NOTIFICATIONS, CAMERA, READ_EXTERNAL_STORAGE<=32) y deep links lostfound://app
│   │       └── kotlin/.../MainActivity.kt
│   ├── build.gradle.kts
│   ├── gradle.properties                 # Memoria Gradle/JVM
│   └── settings.gradle.kts
├── ios/
│   └── Runner/
│       └── Info.plist                    # Permisos cámara/galería, UIBackgroundModes (remote-notification) y esquema URL lostfound
├── lib/
│   ├── lost_found_domain.dart            # Entidades, filtros combinados y motor de posibles coincidencias
│   ├── lost_found_store.dart             # Almacén SQLite v2 (profiles, publications, threads, thread_messages, notification_events, fcm_tokens) y copia local de fotos
│   └── main.dart                         # Inicialización Supabase/GoogleSignIn/Firebase/AppLinks, LostFoundBloc, GoRouter y pantallas UI
├── test/
│   └── lost_found_domain_test.dart       # 5 pruebas unitarias y de widgets (coincidencias, filtros, SQLite, rutas FCM/URI, LostFoundAuthSheet)
├── analysis_options.yaml                 # Reglas flutter_lints
├── pubspec.yaml                          # Dependencias (supabase_flutter, google_sign_in, firebase_core, firebase_messaging, app_links, sqflite, flutter_bloc, go_router)
├── pubspec.lock                          # Versiones resueltas
└── README.md                             # Documentación de funcionalidades y parámetros --dart-define
```

---

## 2. Responsabilidades de los componentes principales

- **`lib/lost_found_domain.dart` (571 líneas):** Define modelos inmutables (`UserProfile`, `LostFoundPublication`, `PublicationFilter`, `PotentialMatch`, `ChatThread`, `ChatMessage`, `LocalNotificationEvent`), reglas de filtrado (`applyPublicationFilter`) y puntuación de coincidencias (`possibleMatchScore`, `findPotentialMatches`).
- **`lib/lost_found_store.dart` (564 líneas):** Administra `lost_found.db` (SQLite v2 con migración desde v1), control de autoría en edición/eliminación/cambio de estado, eliminación en cascada, almacenamiento de fotos en `lost_found_photos/`, deduplicación de alertas y tabla `fcm_tokens`.
- **`lib/main.dart` (2,146 líneas):** Inicializa `Supabase`, `GoogleSignIn`, `Firebase`, `FirebaseMessaging` y `AppLinks`; define `LostFoundBloc`, `LostFoundApp` (`GoRouter` con `/`, `/publication/:id`, `/chat/:threadId`) y todas las pantallas/diálogos (`LostFoundHome`, `LostFoundAuthSheet`, `_PublicationFormDialog`, `LostFoundDetailPage`, `ChatThreadPage`).
- **`test/lost_found_domain_test.dart` (325 líneas):** Verifica reglas de negocio, persistencia SQLite en memoria (`sqflite_common_ffi`), parseo de mensajes FCM / deep links y renderizado responsive de `LostFoundAuthSheet`.

---

## 3. Configuración de plataformas

- **Android (`AndroidManifest.xml` y `build.gradle.kts`):**
  - `applicationId`: `com.edgar.lostfound`.
  - Permisos: `INTERNET`, `POST_NOTIFICATIONS`, `CAMERA`, `READ_EXTERNAL_STORAGE` (`maxSdkVersion="32"`), `<uses-feature android:name="android.hardware.camera" android:required="false" />`.
  - Deep links: `lostfound://app/publication/` y `lostfound://app/chat/` (`flutter_deeplinking_enabled = false`, delegando a `app_links`).
- **iOS (`Info.plist`):**
  - `NSCameraUsageDescription`, `NSPhotoLibraryUsageDescription`.
  - `UIBackgroundModes`: `remote-notification`.
  - `CFBundleURLSchemes`: `lostfound`.
