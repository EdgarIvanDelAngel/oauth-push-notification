# App 04 — Lista de Comprobación de Despliegue (Fase 4A)

**Proyecto Supabase destino:** `lost-found-app` (`oowlnllociimusravqfy`)  
**Nota de seguridad:** No incluir ni mostrar claves (`anon`, `service_role`), tokens ni secretos en las capturas.

---

## Capturas y evidencias solicitadas al usuario

- [ ] **1. Confirmación del proyecto Supabase destino:** captura del encabezado/URL confirmando `lost-found-app` (`oowlnllociimusravqfy`).
- [ ] **2. Pre-verificación de objetos preexistentes (Sección A):** captura confirmando ausencia de conflictos en tablas, columnas, funciones, triggers, políticas RLS y en **todas** las políticas de `storage.objects`.
- [ ] **3. Migración `001_initial_schema.sql`:** captura del resultado `Success` en SQL Editor.
- [ ] **4. Migración `002_rls_policies.sql`:** captura del resultado `Success` en SQL Editor.
- [ ] **5. Migración `003_storage_policies.sql`:** captura del resultado `Success` en SQL Editor.
- [ ] **6. Comparación estructural y conteos (Consulta C.0):** captura donde `actual = esperado` en todas las filas (tablas, RLS, `0` `owner_email`, funciones/sobrecargas, triggers con función objetivo, políticas RLS con `permissive`/`roles`/`cmd` exactos, bucket y detección preliminar de Storage).
- [ ] **7. Restricciones y claves foráneas (Consulta C.3):** captura mostrando `p` (PK), `f` (FK), `c` (`CHECK`) y `u` (`UNIQUE`) en las 5 tablas.
- [ ] **8. Índices (Consulta C.4):** captura mostrando los índices creados en las 5 tablas (incluido `idx_thread_messages_sender_id`).
- [ ] **9. Firmas de las 3 funciones y asociación exacta de los 5 triggers con sus funciones objetivo (Consulta C.5):** captura confirmando 1 firma sin argumentos por función (`plpgsql`, `is_security_definer = false`, `proconfig = {search_path=public}`) y los 5 triggers en estado `OK` mostrando `timing_real = BEFORE`, `evento_real = UPDATE`, `nivel_real = ROW` y `funcion_real` (`set_updated_at()`, `protect_thread_immutable_columns()`, `protect_notification_immutable_columns()`).
- [ ] **10. Propiedades completas y comparación semántica de las 14 políticas RLS públicas (Consulta C.6):** captura mostrando `permissive_real = PERMISSIVE`, `cmd_real`, `roles_reales`, `using_real` y `with_check_real` de las 14 políticas, verificadas manualmente contra `002_rls_policies.sql`.
- [ ] **11. Revisión manual obligatoria de expresiones de Storage y regla H-14 (Consulta C.7):** captura mostrando el bucket `publication-photos` (`public = false`, `5242880` bytes, MIME types permitidos) y **todas** las políticas de `storage.objects` (`permissive`, `cmd`, `roles`, `qual`, `with_check`), confirmando manualmente contra `003_storage_policies.sql` que `publication_photos_insert_owner` y `publication_photos_update_owner` validan `EXISTS` sobre `public.publications` (`id` = segundo segmento y `owner_id = auth.uid()`), que `publication_photos_delete_owner` permite al propietario limpiar archivos huérfanos de su carpeta, y que cualquier política adicional mantiene aislamiento.
