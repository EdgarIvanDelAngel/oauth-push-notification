-- App 04 - Lost & Found
-- Migration 006: correct H-14 Storage policy references.
-- Scope: replace only the three publication-photos policies whose EXISTS
-- subqueries incorrectly referenced publications.name instead of
-- storage.objects.name. The DELETE policy is intentionally unchanged.
--
-- Target project: lost-found-app (oowlnllociimusravqfy)
-- IMPORTANT: This file is prepared and statically audited only.
-- It has NOT been applied to Supabase.

BEGIN;

DROP POLICY IF EXISTS publication_photos_insert_owner ON storage.objects;
CREATE POLICY publication_photos_insert_owner
ON storage.objects
AS PERMISSIVE
FOR INSERT
TO authenticated
WITH CHECK (
    bucket_id = 'publication-photos'
    AND array_length(storage.foldername(objects.name), 1) >= 2
    AND (storage.foldername(objects.name))[1] = (select auth.uid())::text
    AND EXISTS (
        SELECT 1
        FROM public.publications AS p
        WHERE p.id::text = (storage.foldername(objects.name))[2]
          AND p.owner_id = (select auth.uid())
    )
);

DROP POLICY IF EXISTS publication_photos_update_owner ON storage.objects;
CREATE POLICY publication_photos_update_owner
ON storage.objects
AS PERMISSIVE
FOR UPDATE
TO authenticated
USING (
    bucket_id = 'publication-photos'
    AND array_length(storage.foldername(objects.name), 1) >= 2
    AND (storage.foldername(objects.name))[1] = (select auth.uid())::text
    AND EXISTS (
        SELECT 1
        FROM public.publications AS p
        WHERE p.id::text = (storage.foldername(objects.name))[2]
          AND p.owner_id = (select auth.uid())
    )
)
WITH CHECK (
    bucket_id = 'publication-photos'
    AND array_length(storage.foldername(objects.name), 1) >= 2
    AND (storage.foldername(objects.name))[1] = (select auth.uid())::text
    AND EXISTS (
        SELECT 1
        FROM public.publications AS p
        WHERE p.id::text = (storage.foldername(objects.name))[2]
          AND p.owner_id = (select auth.uid())
    )
);

DROP POLICY IF EXISTS publication_photos_select ON storage.objects;
CREATE POLICY publication_photos_select
ON storage.objects
AS PERMISSIVE
FOR SELECT
TO anon, authenticated
USING (
    bucket_id = 'publication-photos'
    AND array_length(storage.foldername(objects.name), 1) >= 2
    AND EXISTS (
        SELECT 1
        FROM public.publications AS p
        WHERE p.id::text = (storage.foldername(objects.name))[2]
          AND p.owner_id::text = (storage.foldername(objects.name))[1]
          AND (
              p.deleted_at IS NULL
              OR p.owner_id = (select auth.uid())
          )
    )
);

COMMIT;
