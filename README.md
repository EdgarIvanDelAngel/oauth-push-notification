# Aplicación 04 — Lost & Found

Aplicación móvil Flutter para la gestión de objetos perdidos y encontrados. Paquete Android: `com.edgar.lostfound`.

## Funcionalidades y alcance validado

- **Autenticación:** Google OAuth 2.0 con Supabase Auth, recuperación de sesión, cierre de sesión y cambio de cuenta.
- **Publicaciones:** creación, consulta, edición, filtros, historial, cambio de estado y eliminación lógica mediante tombstones.
- **Coincidencias:** sugerencias entre publicaciones pendientes de tipo opuesto.
- **Persistencia y sincronización:** SQLite v3 con estrategia Offline-First, `sync_outbox`, reintentos, idempotencia, control de revisiones y reconciliación con Supabase.
- **Fotografías:** cámara y galería, validación JPEG/PNG/WEBP por contenido binario, límite de 5 MB, Storage privado y caché offline.
- **FCM:** registro y desactivación de dispositivos/tokens. La recepción de push se procesa en el cliente, pero este repositorio no incluye un servicio backend emisor.
- **Chat y avisos:** la interfaz y persistencia local están implementadas en SQLite. Los mensajes y eventos de negocio no se sincronizan entre dispositivos; no se debe presentar el chat como mensajería remota.

## Arquitectura y servicios

- Flutter, Dart, BLoC y GoRouter.
- SQLite local (schemaVersion 3).
- Supabase Auth, Postgres, RLS, RPC y Storage.
- Firebase Cloud Messaging para registro de dispositivos y procesamiento de mensajes entrantes.

Las migraciones SQL están en `supabase/migrations/` (001–006). El bucket `publication-photos` es privado.

## Configuración local

No subir credenciales, tokens, archivos OAuth locales ni archivos de configuración Firebase privados.

1. Copiar/crear `config/oauth.local.json` a partir de `config/oauth.example.json`.
2. Completar localmente los valores requeridos por el entorno de Supabase y Google OAuth.
3. Colocar el archivo `google-services.json` correspondiente en `android/app/`.
4. Instalar dependencias y ejecutar:

```powershell
flutter pub get
flutter run --dart-define-from-file=config/oauth.local.json
```

Para generar el APK de depuración:

```powershell
flutter build apk --debug --dart-define-from-file=config/oauth.local.json
```

No se incluyen en Git `config/oauth.local.json`, `google-services.json`, claves privadas, keystores, APKs ni carpetas de compilación.

## Validación documentada

La auditoría integral del 1 de diciembre de 2026 registra:

- `flutter analyze`: sin problemas reportados.
- `flutter test`: 61/61 pruebas automatizadas aprobadas en la última ejecución documentada.
- Compilación e instalación de APK debug en un Xiaomi POCO M7 Pro 5G.
- Pruebas físicas de OAuth con dos cuentas, publicaciones, fotos, recuperación offline y aislamiento de datos.

La mensajería remota entre dos teléfonos, la emisión backend de push FCM, el conflicto simultáneo entre dos dispositivos y la prueba directa con JWT forjado no se consideran demostrados por esa auditoría.

## Documentación

- [Auditoría integral final](APP_04_AUDITORIA_INTEGRAL_FINAL.md)
- [Configuración local OAuth](APP_04_CONFIGURACION_LOCAL_OAUTH.md)
- Informes de cierre de fases y plan de implementación: archivos `APP_04_*.md` disponibles en el proyecto.

## Estado de entrega

**Lista para entrega con observaciones**, según la auditoría integral final. El alcance validado para demostración en un solo teléfono incluye autenticación, publicaciones, fotografías, persistencia offline y sincronización remota de publicaciones. Chat y avisos permanecen locales.
