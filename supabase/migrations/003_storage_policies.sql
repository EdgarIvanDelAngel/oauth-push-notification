-- App 04 (lost_found_oauth_fcm_app) - Fase 4A
-- Migración 003: Bucket y políticas de Supabase Storage para fotografías de publicaciones.
-- Convención de ruta: {owner_id}/{publication_id}/{archivo}.{ext}
-- Orden de sincronización requerido (H-14): la fila remota en public.publications debe existir
-- antes de cargar o actualizar su fotografía en Storage (no usar SECURITY DEFINER).
-- No ejecutar automáticamente sin revisión y autorización expresa.

BEGIN;

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'publication-photos',
  'publication-photos',
  false,
  5242880, -- 5 MB máximo por fotografía
  ARRAY['image/jpeg', 'image/png', 'image/webp']
)
ON CONFLICT (id) DO UPDATE
SET
  public = EXCLUDED.public,
  file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

-- H-02: Lectura restringida a fotografías asociadas con publicaciones existentes y visibles
-- (deleted_at IS NULL) o pertenecientes al propietario autenticado.
DROP POLICY IF EXISTS "publication_photos_select" ON storage.objects;
CREATE POLICY "publication_photos_select"
  ON storage.objects
  FOR SELECT
  TO anon, authenticated
  USING (
    bucket_id = 'publication-photos'
    AND array_length(storage.foldername(name), 1) >= 2
    AND EXISTS (
      SELECT 1
      FROM public.publications p
      WHERE p.id::text = (storage.foldername(name))[2]
        AND p.owner_id::text = (storage.foldername(name))[1]
        AND (p.deleted_at IS NULL OR p.owner_id = auth.uid())
    )
  );

-- H-14: Carga restringida al propietario y vinculada a una publicación existente suya.
-- Implicación RLS: la subconsulta sobre public.publications se evalúa bajo RLS normal
-- (publications_select_visible permite SELECT al propietario cuando owner_id = auth.uid()).
DROP POLICY IF EXISTS "publication_photos_insert_owner" ON storage.objects;
CREATE POLICY "publication_photos_insert_owner"
  ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'publication-photos'
    AND array_length(storage.foldername(name), 1) >= 2
    AND (storage.foldername(name))[1] = auth.uid()::text
    AND EXISTS (
      SELECT 1
      FROM public.publications p
      WHERE p.id::text = (storage.foldername(name))[2]
        AND p.owner_id = auth.uid()
    )
  );

-- H-14: Actualización restringida al propietario y a publicaciones existentes suyas
-- (evita reasignar archivos a publicaciones inexistentes o de otro usuario).
DROP POLICY IF EXISTS "publication_photos_update_owner" ON storage.objects;
CREATE POLICY "publication_photos_update_owner"
  ON storage.objects
  FOR UPDATE
  TO authenticated
  USING (
    bucket_id = 'publication-photos'
    AND array_length(storage.foldername(name), 1) >= 2
    AND (storage.foldername(name))[1] = auth.uid()::text
    AND EXISTS (
      SELECT 1
      FROM public.publications p
      WHERE p.id::text = (storage.foldername(name))[2]
        AND p.owner_id = auth.uid()
    )
  )
  WITH CHECK (
    bucket_id = 'publication-photos'
    AND array_length(storage.foldername(name), 1) >= 2
    AND (storage.foldername(name))[1] = auth.uid()::text
    AND EXISTS (
      SELECT 1
      FROM public.publications p
      WHERE p.id::text = (storage.foldername(name))[2]
        AND p.owner_id = auth.uid()
    )
  );

-- Eliminación restringida al propietario de la carpeta raíz
-- (permite al propietario limpiar archivos huérfanos dentro de su propia carpeta).
DROP POLICY IF EXISTS "publication_photos_delete_owner" ON storage.objects;
CREATE POLICY "publication_photos_delete_owner"
  ON storage.objects
  FOR DELETE
  TO authenticated
  USING (
    bucket_id = 'publication-photos'
    AND (storage.foldername(name))[1] = auth.uid()::text
  );

COMMIT;
