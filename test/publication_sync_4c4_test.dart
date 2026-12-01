import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lost_found_oauth_fcm_app/lost_found_domain.dart';
import 'package:lost_found_oauth_fcm_app/lost_found_store.dart';
import 'package:lost_found_oauth_fcm_app/main.dart'
    show
        AppLifecycleResumed,
        AuthLifecycleEvent,
        AuthSessionGateway,
        DeleteOwnPublication,
        EditOwnPublication,
        FcmDeviceRegistryGateway,
        InitializeWorkspace,
        LostFoundBloc,
        LostFoundDetailPage,
        LostFoundHome,
        LostFoundState,
        NotificationRouteQueued,
        PublicationUiSyncBadge,
        RefreshUserActivity,
        ResolvePublicationConflictRequested,
        SaveNewPublication,
        SignInGoogleRequested,
        SignOutRequested,
        SyncPublicationsRequested,
        resolveItemSyncBadge;
import 'package:lost_found_oauth_fcm_app/publication_sync.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  const userAUuid = '11111111-2222-4333-8444-555555555501';
  const userBUuid = '22222222-3333-4444-8555-666666666602';
  const pub1Uuid = 'aaaaaaaa-bbbb-4ccc-8ddd-000000000001';
  const pub2Uuid = 'aaaaaaaa-bbbb-4ccc-8ddd-000000000002';

  // PNG real mínimo (8+ bytes header válido + IHDR).
  final validPngBytes = Uint8List.fromList([
    0x89,
    0x50,
    0x4E,
    0x47,
    0x0D,
    0x0A,
    0x1A,
    0x0A,
    0x00,
    0x00,
    0x00,
    0x0D,
    0x49,
    0x48,
    0x44,
    0x52,
    0x00,
    0x00,
    0x00,
    0x01,
    0x00,
    0x00,
    0x00,
    0x01,
    0x08,
    0x06,
    0x00,
    0x00,
    0x00,
    0x1F,
    0x15,
    0xC4,
    0x89,
    0x00,
    0x00,
    0x00,
    0x0A,
    0x49,
    0x44,
    0x41,
    0x54,
    0x78,
    0x9C,
    0x63,
    0x00,
    0x01,
    0x00,
    0x00,
    0x05,
    0x00,
    0x01,
    0x0D,
    0x0A,
    0x2D,
    0xB4,
    0x00,
    0x00,
    0x00,
    0x00,
    0x49,
    0x45,
    0x4E,
    0x44,
    0xAE,
    0x42,
    0x60,
    0x82,
  ]);

  final validJpegBytes = Uint8List.fromList([
    0xFF,
    0xD8,
    0xFF,
    0xE0,
    0x00,
    0x10,
    0x4A,
    0x46,
    0x49,
    0x46,
    0x00,
    0x01,
    0xFF,
    0xD9,
  ]);

  final validWebpBytes = Uint8List.fromList([
    0x52,
    0x49,
    0x46,
    0x46,
    0x10,
    0x00,
    0x00,
    0x00,
    0x57,
    0x45,
    0x42,
    0x50,
    0x56,
    0x50,
    0x38,
    0x20,
  ]);

  UserProfile oauthUser(String id, {String name = 'Ana OAuth'}) => UserProfile(
    id: id,
    name: name,
    email: '$id@test.edu',
    authSource: 'google_oauth',
    createdAt: DateTime.utc(2026, 6, 1),
  );

  Future<({Directory tempDir, Database db, LostFoundStore store})>
  openIsolatedStore() async {
    final tempDir = await Directory.systemTemp.createTemp('lf_4c4_');
    final dbPath = p.join(tempDir.path, 'isolated_4c4.sqlite');
    final rawDb = await databaseFactoryFfi.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: LostFoundStore.schemaVersion,
        onCreate: (db, _) => LostFoundStore.createSchema(db),
      ),
    );
    final store = LostFoundStore(
      customDatabase: rawDb,
      documentsDirectoryProvider: () async => tempDir,
    );
    return (tempDir: tempDir, db: rawDb, store: store);
  }

  Future<LostFoundState> waitForState(
    LostFoundBloc bloc,
    bool Function(LostFoundState state) predicate, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    if (predicate(bloc.state)) return bloc.state;
    return bloc.stream.firstWhere(predicate).timeout(timeout);
  }

  Future<void> pumpUntil(
    WidgetTester tester,
    LostFoundBloc bloc,
    bool Function(LostFoundState state) predicate,
  ) async {
    for (var i = 0; i < 150; i++) {
      if (predicate(bloc.state)) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(
      predicate(bloc.state),
      isTrue,
      reason: 'LostFoundBloc no alcanzó el estado esperado a tiempo.',
    );
  }

  Future<void> waitBlocSettled(LostFoundBloc bloc) async {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    for (var i = 0; i < 120; i++) {
      if (!bloc.state.loading && !bloc.state.isSyncing) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        if (!bloc.state.loading && !bloc.state.isSyncing) {
          return;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  group('Fase 4C.4 — Integración de sincronización, fotos y conflictos', () {
    test('4C.4-01: Offline publication creation persists locally, enqueues sync_outbox without remote calls, and shows Pendiente de sincronización', () async {
      final ctx = await openIsolatedStore();
      final auth = _TestAuthGateway(initialUser: oauthUser(userAUuid));
      final gateway = _MockServerSyncGateway(
        activeUser: null,
      ); // sin red/sesión
      final bloc = LostFoundBloc(
        store: ctx.store,
        authGateway: auth,
        deviceRegistryGateway: const _NoopFcmGateway(),
        publicationSyncGateway: gateway,
        enableAutoRetryTimer: false,
      );
      addTearDown(() async {
        await bloc.close();
        await auth.dispose();
        await ctx.db.close();
        if (await ctx.tempDir.exists()) {
          await ctx.tempDir.delete(recursive: true);
        }
      });

      bloc.add(const InitializeWorkspace());
      await waitBlocSettled(bloc);

      bloc.add(
        SaveNewPublication(
          kind: PublicationKind.lost,
          name: 'Credencial universitaria',
          description: 'Estuche rojo con credencial',
          category: 'Documentos e identificaciones',
          location: 'Edificio B',
          eventDate: DateTime.utc(2026, 6, 15, 10),
        ),
      );
      await waitBlocSettled(bloc);

      expect(bloc.state.items, hasLength(1));
      final created = bloc.state.items.first;
      expect(created.baseServerRevision, 0);
      expect(created.syncStatus, PublicationSyncStatus.pending);
      expect(bloc.state.badgeFor(created), PublicationUiSyncBadge.pending);
      expect(bloc.state.badgeFor(created).label, 'Pendiente de sincronización');
      expect(gateway.callLog, isEmpty);

      final outbox = await ctx.store.getOutboxEntry(entityId: created.id);
      expect(outbox, isNotNull);
      expect(outbox!.desiredOperation, SyncOutboxOperation.upsert);
      expect(outbox.status, SyncOutboxStatus.pending);
    });

    test('4C.4-02: Subsequent sync uploads offline publication to Sincronizado and keeps local_dev out of sync_outbox', () async {
      final ctx = await openIsolatedStore();
      final userA = oauthUser(userAUuid);
      final auth = _TestAuthGateway(initialUser: userA);
      final gateway = _MockServerSyncGateway(activeUser: null);
      final bloc = LostFoundBloc(
        store: ctx.store,
        authGateway: auth,
        deviceRegistryGateway: const _NoopFcmGateway(),
        publicationSyncGateway: gateway,
        enableAutoRetryTimer: false,
      );
      addTearDown(() async {
        await bloc.close();
        await auth.dispose();
        await ctx.db.close();
        if (await ctx.tempDir.exists()) {
          await ctx.tempDir.delete(recursive: true);
        }
      });

      bloc.add(const InitializeWorkspace());
      await waitBlocSettled(bloc);

      bloc.add(
        SaveNewPublication(
          kind: PublicationKind.found,
          name: 'Termo verde',
          description: 'Acero inoxidable 750ml',
          category: 'Otros',
          location: 'Cafetería',
          eventDate: DateTime.utc(2026, 6, 15),
        ),
      );
      await waitBlocSettled(bloc);
      final item = bloc.state.items.first;
      expect(bloc.state.badgeFor(item), PublicationUiSyncBadge.pending);

      // Recupera sesión/red y sincroniza posteriormente.
      gateway.activeUser = userA;
      bloc.add(const SyncPublicationsRequested());
      await waitBlocSettled(bloc);

      final synced = bloc.state.items.firstWhere((x) => x.id == item.id);
      expect(synced.syncStatus, PublicationSyncStatus.synced);
      expect(synced.baseServerRevision, 1);
      expect(bloc.state.badgeFor(synced), PublicationUiSyncBadge.synced);
      expect(bloc.state.badgeFor(synced).label, 'Sincronizado');
      expect(await ctx.store.getOutboxEntry(entityId: item.id), isNull);
      expect(gateway.remoteById[item.id]?.name, 'Termo verde');

      // Aislamiento de usuario local_dev: nunca escribe en sync_outbox.
      final devItem = LostFoundItem(
        id: 'dev-pub-local-only',
        ownerId: 'dev-ana_test_edu',
        ownerName: 'Ana Local',
        kind: PublicationKind.lost,
        name: 'Cuaderno local',
        description: 'Solo local',
        category: 'Otros',
        location: 'Salón 2',
        eventDate: DateTime.utc(2026, 6, 15),
        createdAt: DateTime.utc(2026, 6, 15),
        status: PublicationStatus.pending,
      );
      expect(bloc.state.badgeFor(devItem), PublicationUiSyncBadge.localOnly);
    });

    test('4C.4-03: Creation with photo executes strict H-14 two-step sequence (p_photo_path=null -> upload -> associate)', () async {
      final ctx = await openIsolatedStore();
      final userA = oauthUser(userAUuid);
      final rawFile = File(p.join(ctx.tempDir.path, 'picked_keys.jpg'));
      await rawFile.writeAsBytes(validJpegBytes);

      final auth = _TestAuthGateway(initialUser: userA);
      final gateway = _MockServerSyncGateway(activeUser: userA);
      final bloc = LostFoundBloc(
        store: ctx.store,
        authGateway: auth,
        deviceRegistryGateway: const _NoopFcmGateway(),
        publicationSyncGateway: gateway,
        enableAutoRetryTimer: false,
      );
      addTearDown(() async {
        await bloc.close();
        await auth.dispose();
        await ctx.db.close();
        if (await ctx.tempDir.exists()) {
          await ctx.tempDir.delete(recursive: true);
        }
      });

      bloc.add(const InitializeWorkspace());
      await waitBlocSettled(bloc);

      bloc.add(
        SaveNewPublication(
          kind: PublicationKind.lost,
          name: 'Llaves con llavero',
          description: 'Llavero azul',
          category: 'Llaves',
          location: 'Biblioteca',
          eventDate: DateTime.utc(2026, 6, 15),
          rawPhotoPath: rawFile.path,
        ),
      );
      await waitBlocSettled(bloc);

      final saved = bloc.state.items.first;
      expect(saved.syncStatus, PublicationSyncStatus.synced);
      expect(saved.baseServerRevision, 2);
      expect(saved.remotePhotoPath, isNotNull);
      expect(
        isValidCanonicalStoragePhotoPath(
          saved.remotePhotoPath,
          expectedOwnerId: userAUuid,
          expectedPublicationId: saved.id,
        ),
        isTrue,
      );
      expect(saved.pendingRemotePhotoPath, isNull);
      expect(saved.localPhotoPath, isNotNull);
      expect(await ctx.store.getOutboxEntry(entityId: saved.id), isNull);

      // Verificar orden estricto H-14: crear con p_photo_path=null -> upload -> asociar.
      expect(gateway.callLog, [
        'rpc(upsert,rev=0,photo=null)',
        'upload(${saved.remotePhotoPath})',
        'rpc(upsert,rev=1,photo=${saved.remotePhotoPath})',
      ]);
      expect(gateway.storageObjects[saved.remotePhotoPath], validJpegBytes);
    });

    test('4C.4-04: Network failure after remote creation keeps base_server_revision=1 and resumes without duplicating publication', () async {
      final ctx = await openIsolatedStore();
      final userA = oauthUser(userAUuid);
      final rawFile = File(p.join(ctx.tempDir.path, 'wallet.jpg'));
      await rawFile.writeAsBytes(validJpegBytes);

      final gateway = _MockServerSyncGateway(activeUser: userA);
      var failUploadOnce = true;
      gateway.uploadErrorFactory = () {
        if (failUploadOnce) {
          failUploadOnce = false;
          return const SocketException('Network down after Step 1');
        }
        return null;
      };

      final coordinator = PublicationSyncCoordinator(
        store: ctx.store,
        gateway: gateway,
      );
      final pendingPath = generateCanonicalStoragePhotoPath(
        ownerId: userAUuid,
        publicationId: pub1Uuid,
        photoId: '44444444-5555-4666-8777-888888888801',
        format: PhotoMediaFormat.jpeg,
      );
      final item = LostFoundItem(
        id: pub1Uuid,
        ownerId: userAUuid,
        ownerName: userA.name,
        kind: PublicationKind.lost,
        name: 'Cartera café',
        description: 'Con identificaciones',
        category: 'Documentos e identificaciones',
        location: 'Rectoría',
        eventDate: DateTime.utc(2026, 6, 15),
        createdAt: DateTime.utc(2026, 6, 15),
        updatedAt: DateTime.utc(2026, 6, 15),
        status: PublicationStatus.pending,
        localPhotoPath: rawFile.path,
        pendingRemotePhotoPath: pendingPath,
        syncStatus: PublicationSyncStatus.pending,
      );
      await ctx.store.save(item);
      await ctx.store.enqueueSyncOutbox(
        entityId: item.id,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: item.toSyncPayloadMap(),
        localRevision: 1,
        baseServerRevision: 0,
      );

      final drain1 = await coordinator.drainOutbox(activeProfile: userA);
      expect(drain1.retryScheduledCount, 1);

      // Paso 1 ya creó el registro en el servidor (rev=1); no se duplicará en el reintento.
      final midItem = await ctx.store.getPublicationById(pub1Uuid);
      expect(midItem!.baseServerRevision, 1);
      expect(midItem.remotePhotoPath, isNull);
      expect(midItem.pendingRemotePhotoPath, pendingPath);
      expect(gateway.remoteById.keys, [pub1Uuid]);

      // Forzar elegibilidad inmediata y reanudar:
      await ctx.store.resetOutboxEntryForManualRetry(publicationId: pub1Uuid);
      final drain2 = await coordinator.drainOutbox(activeProfile: userA);
      expect(drain2.appliedCount, 1);

      final finalItem = await ctx.store.getPublicationById(pub1Uuid);
      expect(finalItem!.baseServerRevision, 2);
      expect(finalItem.remotePhotoPath, pendingPath);
      expect(finalItem.pendingRemotePhotoPath, isNull);
      expect(
        gateway.callLog.where((e) => e.contains('rev=0')).toList(),
        hasLength(1),
      );
    });

    test('4C.4-05: Failure during photo upload preserves local_photo_path, pending_remote_photo_path, and schedules retry_wait without corrupting server', () async {
      final ctx = await openIsolatedStore();
      final userA = oauthUser(userAUuid);
      final rawFile = File(p.join(ctx.tempDir.path, 'glasses.png'));
      await rawFile.writeAsBytes(validPngBytes);

      final gateway = _MockServerSyncGateway(activeUser: userA);
      gateway.uploadErrorFactory = () =>
          TimeoutException('Storage upload timed out');
      gateway.remoteById[pub1Uuid] = RemotePublicationRecord(
        id: pub1Uuid,
        ownerId: userAUuid,
        ownerName: userA.name,
        kind: PublicationKind.lost,
        name: 'Lentes',
        description: 'Armazón negro',
        category: 'Otros',
        location: 'Auditorio',
        eventDateUtc: DateTime.utc(2026, 6, 15),
        createdAtUtc: DateTime.utc(2026, 6, 15),
        updatedAtUtc: DateTime.utc(2026, 6, 15),
        status: PublicationStatus.pending,
        serverRevision: 1,
      );

      final pendingPath = generateCanonicalStoragePhotoPath(
        ownerId: userAUuid,
        publicationId: pub1Uuid,
        photoId: '44444444-5555-4666-8777-888888888802',
        format: PhotoMediaFormat.png,
      );
      final item = LostFoundItem(
        id: pub1Uuid,
        ownerId: userAUuid,
        ownerName: userA.name,
        kind: PublicationKind.lost,
        name: 'Lentes',
        description: 'Armazón negro',
        category: 'Otros',
        location: 'Auditorio',
        eventDate: DateTime.utc(2026, 6, 15),
        createdAt: DateTime.utc(2026, 6, 15),
        updatedAt: DateTime.utc(2026, 6, 15),
        status: PublicationStatus.pending,
        localPhotoPath: rawFile.path,
        pendingRemotePhotoPath: pendingPath,
        syncStatus: PublicationSyncStatus.pending,
        localRevision: 2,
        baseServerRevision: 1,
      );
      await ctx.store.save(item);
      await ctx.store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: item.toSyncPayloadMap(),
        localRevision: 2,
        baseServerRevision: 1,
      );

      final coordinator = PublicationSyncCoordinator(
        store: ctx.store,
        gateway: gateway,
      );
      final drain = await coordinator.drainOutbox(activeProfile: userA);
      expect(drain.retryScheduledCount, 1);

      final outbox = await ctx.store.getOutboxEntry(entityId: pub1Uuid);
      expect(outbox!.status, SyncOutboxStatus.retryWait);
      expect(outbox.nextRetryAt, isNotNull);
      final preserved = await ctx.store.getPublicationById(pub1Uuid);
      expect(preserved!.localPhotoPath, rawFile.path);
      expect(preserved.pendingRemotePhotoPath, pendingPath);
      expect(preserved.remotePhotoPath, isNull);
      // No envió p_photo_path al RPC si falló Storage.
      expect(gateway.callLog.where((c) => c.startsWith('rpc(')), isEmpty);
      expect(
        resolveItemSyncBadge(
          preserved,
          outboxEntry: outbox,
          isSyncRunning: false,
        ),
        PublicationUiSyncBadge.recoverableError,
      );
    });

    test('4C.4-06: Resumes pending upload and avoids re-uploading binary when post-upload RPC fails (photo_uploaded_path)', () async {
      final ctx = await openIsolatedStore();
      final userA = oauthUser(userAUuid);
      final rawFile = File(p.join(ctx.tempDir.path, 'watch.png'));
      await rawFile.writeAsBytes(validPngBytes);

      final gateway = _MockServerSyncGateway(activeUser: userA);
      gateway.remoteById[pub1Uuid] = RemotePublicationRecord(
        id: pub1Uuid,
        ownerId: userAUuid,
        ownerName: userA.name,
        kind: PublicationKind.found,
        name: 'Reloj',
        description: 'Correa metálica',
        category: 'Otros',
        location: 'Patio',
        eventDateUtc: DateTime.utc(2026, 6, 15),
        createdAtUtc: DateTime.utc(2026, 6, 15),
        updatedAtUtc: DateTime.utc(2026, 6, 15),
        status: PublicationStatus.pending,
        serverRevision: 1,
      );
      var failRpcOnce = true;
      gateway.rpcErrorFactory = (_) {
        if (failRpcOnce) {
          failRpcOnce = false;
          return const SocketException('RPC timeout after upload');
        }
        return null;
      };

      final pendingPath = generateCanonicalStoragePhotoPath(
        ownerId: userAUuid,
        publicationId: pub1Uuid,
        photoId: '44444444-5555-4666-8777-888888888803',
        format: PhotoMediaFormat.png,
      );
      final item = LostFoundItem(
        id: pub1Uuid,
        ownerId: userAUuid,
        ownerName: userA.name,
        kind: PublicationKind.found,
        name: 'Reloj',
        description: 'Correa metálica',
        category: 'Otros',
        location: 'Patio',
        eventDate: DateTime.utc(2026, 6, 15),
        createdAt: DateTime.utc(2026, 6, 15),
        updatedAt: DateTime.utc(2026, 6, 15),
        status: PublicationStatus.pending,
        localPhotoPath: rawFile.path,
        pendingRemotePhotoPath: pendingPath,
        syncStatus: PublicationSyncStatus.pending,
        localRevision: 2,
        baseServerRevision: 1,
      );
      await ctx.store.save(item);
      await ctx.store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: item.toSyncPayloadMap(),
        localRevision: 2,
        baseServerRevision: 1,
      );

      final coordinator = PublicationSyncCoordinator(
        store: ctx.store,
        gateway: gateway,
      );

      // Intento 1: sube binario, pero falla RPC de asociación.
      final drain1 = await coordinator.drainOutbox(activeProfile: userA);
      expect(drain1.retryScheduledCount, 1);
      expect(gateway.uploadCount, 1);
      final outboxAfter1 = await ctx.store.getOutboxEntry(entityId: pub1Uuid);
      expect(outboxAfter1!.decodedPayload['photo_uploaded_path'], pendingPath);

      // Intento 2 tras reintento manual: NO re-sube el binario y completa asociación.
      await ctx.store.resetOutboxEntryForManualRetry(publicationId: pub1Uuid);
      final drain2 = await coordinator.drainOutbox(activeProfile: userA);
      expect(drain2.appliedCount, 1);
      expect(gateway.uploadCount, 1);
      final completed = await ctx.store.getPublicationById(pub1Uuid);
      expect(completed!.remotePhotoPath, pendingPath);
      expect(completed.pendingRemotePhotoPath, isNull);
      expect(completed.syncStatus, PublicationSyncStatus.synced);
    });

    test('4C.4-07: Photo validation rejects forged/oversized files before upload and associates valid WEBP/PNG/JPEG', () async {
      final ctx = await openIsolatedStore();
      final userA = oauthUser(userAUuid);

      final fakeJpg = File(p.join(ctx.tempDir.path, 'spoofed.jpg'));
      await fakeJpg.writeAsBytes([0x47, 0x49, 0x46, 0x38, 0x39, 0x61]); // GIF
      final bigJpg = File(p.join(ctx.tempDir.path, 'oversize.jpg'));
      final bigBytes = Uint8List(kMaxPublicationPhotoBytes + 10);
      bigBytes[0] = 0xFF;
      bigBytes[1] = 0xD8;
      bigBytes[2] = 0xFF;
      await bigJpg.writeAsBytes(bigBytes);
      final realWebp = File(p.join(ctx.tempDir.path, 'good.webp'));
      await realWebp.writeAsBytes(validWebpBytes);

      final auth = _TestAuthGateway(initialUser: userA);
      final gateway = _MockServerSyncGateway(activeUser: userA);
      final bloc = LostFoundBloc(
        store: ctx.store,
        authGateway: auth,
        deviceRegistryGateway: const _NoopFcmGateway(),
        publicationSyncGateway: gateway,
        enableAutoRetryTimer: false,
      );
      addTearDown(() async {
        await bloc.close();
        await auth.dispose();
        await ctx.db.close();
        if (await ctx.tempDir.exists()) {
          await ctx.tempDir.delete(recursive: true);
        }
      });

      bloc.add(const InitializeWorkspace());
      await waitBlocSettled(bloc);

      // Archivo falso y archivo > 5 MB se rechazan localmente sin subir ni guardar.
      bloc.add(
        SaveNewPublication(
          kind: PublicationKind.lost,
          name: 'Inválida GIF',
          description: 'Formato no permitido',
          category: 'Otros',
          location: 'Aula 1',
          eventDate: DateTime.utc(2026, 6, 15),
          rawPhotoPath: fakeJpg.path,
        ),
      );
      await waitBlocSettled(bloc);
      expect(bloc.state.items, isEmpty);
      expect(gateway.uploadCount, 0);

      bloc.add(
        SaveNewPublication(
          kind: PublicationKind.lost,
          name: 'Inválida 5MB',
          description: 'Excede tamaño',
          category: 'Otros',
          location: 'Aula 1',
          eventDate: DateTime.utc(2026, 6, 15),
          rawPhotoPath: bigJpg.path,
        ),
      );
      await waitBlocSettled(bloc);
      expect(bloc.state.items, isEmpty);
      expect(gateway.uploadCount, 0);

      // WEBP válido sí sube y se asocia con Content-Type image/webp.
      bloc.add(
        SaveNewPublication(
          kind: PublicationKind.lost,
          name: 'Cámara WebP',
          description: 'Foto WEBP real',
          category: 'Electrónica',
          location: 'Laboratorio',
          eventDate: DateTime.utc(2026, 6, 15),
          rawPhotoPath: realWebp.path,
        ),
      );
      await waitBlocSettled(bloc);
      expect(bloc.state.items, hasLength(1));
      expect(bloc.state.items.first.remotePhotoPath, endsWith('.webp'));
      expect(gateway.lastUploadedContentType, 'image/webp');
    });

    test('4C.4-08: Photo replacement uses pending_remote_photo_path and preserves previous remote_photo_path until server confirmation', () async {
      final ctx = await openIsolatedStore();
      final userA = oauthUser(userAUuid);
      final firstImg = File(p.join(ctx.tempDir.path, 'first.jpg'));
      await firstImg.writeAsBytes(validJpegBytes);
      final secondImg = File(p.join(ctx.tempDir.path, 'second.png'));
      await secondImg.writeAsBytes(validPngBytes);

      final auth = _TestAuthGateway(initialUser: userA);
      final gateway = _MockServerSyncGateway(activeUser: userA);
      final bloc = LostFoundBloc(
        store: ctx.store,
        authGateway: auth,
        deviceRegistryGateway: const _NoopFcmGateway(),
        publicationSyncGateway: gateway,
        enableAutoRetryTimer: false,
      );
      addTearDown(() async {
        await bloc.close();
        await auth.dispose();
        await ctx.db.close();
        if (await ctx.tempDir.exists()) {
          await ctx.tempDir.delete(recursive: true);
        }
      });

      bloc.add(const InitializeWorkspace());
      await waitBlocSettled(bloc);

      bloc.add(
        SaveNewPublication(
          kind: PublicationKind.lost,
          name: 'Audífonos',
          description: 'Estuche blanco',
          category: 'Electrónica',
          location: 'Sala',
          eventDate: DateTime.utc(2026, 6, 15),
          rawPhotoPath: firstImg.path,
        ),
      );
      await waitBlocSettled(bloc);
      final created = bloc.state.items.first;
      final pathA = created.remotePhotoPath!;

      // Simular fallo de red durante el reemplazo: pathA debe mantenerse intacto.
      gateway.uploadErrorFactory = () => const SocketException('Offline');
      bloc.add(
        EditOwnPublication(
          original: created,
          name: 'Audífonos Pro',
          description: 'Con foto nueva',
          category: 'Electrónica',
          location: 'Sala',
          eventDate: DateTime.utc(2026, 6, 15),
          rawPhotoPath: secondImg.path,
        ),
      );
      await waitForState(
        bloc,
        (s) =>
            s.items.any(
              (x) =>
                  x.id == created.id &&
                  x.name == 'Audífonos Pro' &&
                  x.pendingRemotePhotoPath != null,
            ) &&
            !s.isSyncing &&
            s.outboxByPublicationId[created.id]?.status ==
                SyncOutboxStatus.retryWait,
      );

      final whileFailed = bloc.state.items.first;
      expect(whileFailed.remotePhotoPath, pathA);
      expect(whileFailed.pendingRemotePhotoPath, isNotNull);
      expect(whileFailed.pendingRemotePhotoPath, isNot(pathA));
      expect(gateway.storageObjects.containsKey(pathA), isTrue);

      // Recupera red y confirma reemplazo -> promueve pending a remote_photo_path.
      gateway.uploadErrorFactory = null;
      await ctx.store.resetOutboxEntryForManualRetry(publicationId: created.id);
      bloc.add(const SyncPublicationsRequested());
      await waitForState(
        bloc,
        (s) =>
            s.items.any(
              (x) =>
                  x.id == created.id &&
                  x.syncStatus == PublicationSyncStatus.synced &&
                  x.pendingRemotePhotoPath == null,
            ) &&
            !s.isSyncing,
      );

      final replaced = bloc.state.items.first;
      expect(replaced.remotePhotoPath, isNot(pathA));
      expect(replaced.remotePhotoPath, endsWith('.png'));
      expect(replaced.pendingRemotePhotoPath, isNull);
      expect(replaced.syncStatus, PublicationSyncStatus.synced);
    });

    test('4C.4-09: Deferred cleanup deletes previous photo from Storage ONLY after server confirms replacement', () async {
      final ctx = await openIsolatedStore();
      final userA = oauthUser(userAUuid);
      final secondImg = File(p.join(ctx.tempDir.path, 'new_photo.png'));
      await secondImg.writeAsBytes(validPngBytes);

      final oldPath =
          '$userAUuid/$pub1Uuid/11111111-1111-4111-8111-111111111111.jpg';
      final newPath =
          '$userAUuid/$pub1Uuid/22222222-2222-4222-8222-222222222222.png';

      final gateway = _MockServerSyncGateway(activeUser: userA);
      gateway.storageObjects[oldPath] = validJpegBytes;
      gateway.remoteById[pub1Uuid] = RemotePublicationRecord(
        id: pub1Uuid,
        ownerId: userAUuid,
        ownerName: userA.name,
        kind: PublicationKind.lost,
        name: 'Teclado',
        description: 'Mecánico',
        category: 'Electrónica',
        location: 'Lab',
        eventDateUtc: DateTime.utc(2026, 6, 15),
        createdAtUtc: DateTime.utc(2026, 6, 15),
        updatedAtUtc: DateTime.utc(2026, 6, 15),
        status: PublicationStatus.pending,
        photoPath: oldPath,
        serverRevision: 1,
      );

      final item = LostFoundItem(
        id: pub1Uuid,
        ownerId: userAUuid,
        ownerName: userA.name,
        kind: PublicationKind.lost,
        name: 'Teclado',
        description: 'Mecánico',
        category: 'Electrónica',
        location: 'Lab',
        eventDate: DateTime.utc(2026, 6, 15),
        createdAt: DateTime.utc(2026, 6, 15),
        updatedAt: DateTime.utc(2026, 6, 15),
        status: PublicationStatus.pending,
        localPhotoPath: secondImg.path,
        remotePhotoPath: oldPath,
        pendingRemotePhotoPath: newPath,
        syncStatus: PublicationSyncStatus.pending,
        localRevision: 2,
        baseServerRevision: 1,
      );
      await ctx.store.save(item);
      await ctx.store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: item.toSyncPayloadMap(),
        localRevision: 2,
        baseServerRevision: 1,
      );

      final coordinator = PublicationSyncCoordinator(
        store: ctx.store,
        gateway: gateway,
      );

      // Si el servidor responde conflicto, 0 eliminaciones en Storage ni encolado de cleanup.
      gateway.nextForcedRpcOutcome = PublicationRpcOutcome.conflictDeleted;
      await coordinator.drainOutbox(activeProfile: userA);
      expect(await ctx.store.listStorageCleanupTasks(), isEmpty);
      expect(gateway.deletedPaths, isEmpty);

      // Reintento limpio con confirmación real: reemplaza en RPC y encola oldPath.
      gateway.nextForcedRpcOutcome = null;
      await ctx.store.applyExpiredReconciliationDecision(
        publicationId: pub1Uuid,
        expectedOutboxId: (await ctx.store.getOutboxEntry(entityId: pub1Uuid))!
            .id,
        mode: 'reissue_new',
        verifiedServerRevision: 1,
        newMutationId: '99999999-8888-4777-8666-000000000099',
      );

      await coordinator.drainOutbox(activeProfile: userA);
      final queuedCleanup = await ctx.store.listStorageCleanupTasks();
      expect(queuedCleanup, hasLength(1));
      expect(queuedCleanup.first.objectPath, oldPath);
      expect(queuedCleanup.first.reason, StorageCleanupReason.photoReplaced);
      expect(
        gateway.deletedPaths,
        isEmpty,
      ); // aún diferida hasta drainStorageCleanupQueue

      final cleanRes = await coordinator.drainStorageCleanupQueue(
        activeProfile: userA,
      );
      expect(cleanRes.completedCount, 1);
      expect(gateway.deletedPaths, [oldPath]);
      expect(gateway.storageObjects.containsKey(oldPath), isFalse);
      expect(gateway.storageObjects.containsKey(newPath), isTrue);
    });

    test('4C.4-10: Deletion creates tombstone with deferred Storage cleanup for synced items and cleanly drops pure offline drafts', () async {
      final ctx = await openIsolatedStore();
      final userA = oauthUser(userAUuid);
      final auth = _TestAuthGateway(initialUser: userA);
      final gateway = _MockServerSyncGateway(activeUser: null);
      final bloc = LostFoundBloc(
        store: ctx.store,
        authGateway: auth,
        deviceRegistryGateway: const _NoopFcmGateway(),
        publicationSyncGateway: gateway,
        enableAutoRetryTimer: false,
      );
      addTearDown(() async {
        await bloc.close();
        await auth.dispose();
        await ctx.db.close();
        if (await ctx.tempDir.exists()) {
          await ctx.tempDir.delete(recursive: true);
        }
      });

      bloc.add(const InitializeWorkspace());
      await waitForState(
        bloc,
        (s) => !s.loading && !s.isSyncing && s.currentUser != null,
      );

      // 1. Borrador puro offline -> descartado sin tombstone ni llamadas remotas.
      bloc.add(
        SaveNewPublication(
          kind: PublicationKind.lost,
          name: 'Borrador local',
          description: 'Nunca enviado',
          category: 'Otros',
          location: 'Patio',
          eventDate: DateTime.utc(2026, 6, 15),
        ),
      );
      await waitForState(
        bloc,
        (s) => !s.loading && !s.isSyncing && s.items.length == 1,
      );
      final draftId = bloc.state.items.first.id;
      bloc.add(DeleteOwnPublication(draftId));
      await waitForState(
        bloc,
        (s) => !s.loading && !s.isSyncing && s.items.isEmpty,
      );
      expect(
        await ctx.store.getPublicationById(draftId, includeDeleted: true),
        isNull,
      );
      expect(await ctx.store.getOutboxEntry(entityId: draftId), isNull);

      // 2. Publicación sincronizada con foto -> crea tombstone, borra Storage SOLO tras confirmar.
      gateway.activeUser = userA;
      final img = File(p.join(ctx.tempDir.path, 'to_delete.jpg'));
      await img.writeAsBytes(validJpegBytes);
      bloc.add(
        SaveNewPublication(
          kind: PublicationKind.found,
          name: 'Mochila negra',
          description: 'Con foto remota',
          category: 'Mochilas y bolsos',
          location: 'Canchas',
          eventDate: DateTime.utc(2026, 6, 15),
          rawPhotoPath: img.path,
        ),
      );
      await waitForState(
        bloc,
        (s) =>
            !s.loading &&
            !s.isSyncing &&
            s.items.any(
              (x) =>
                  x.name == 'Mochila negra' &&
                  x.syncStatus == PublicationSyncStatus.synced &&
                  x.remotePhotoPath != null,
            ),
      );
      final syncedPub = bloc.state.items.first;
      final remotePhoto = syncedPub.remotePhotoPath!;

      // Desconectar un momento antes de eliminar para verificar estado antes de confirmar.
      gateway.activeUser = null;
      bloc.add(DeleteOwnPublication(syncedPub.id));
      await waitForState(
        bloc,
        (s) =>
            !s.loading &&
            !s.isSyncing &&
            s.items.isEmpty &&
            s.outboxByPublicationId[syncedPub.id]?.desiredOperation ==
                SyncOutboxOperation.delete,
      );
      expect(bloc.state.items, isEmpty);
      final tombstonedLocal = await ctx.store.getPublicationById(
        syncedPub.id,
        includeDeleted: true,
      );
      expect(tombstonedLocal!.isDeleted, isTrue);
      expect(gateway.storageObjects.containsKey(remotePhoto), isTrue);

      // Reconectar y sincronizar tombstone + limpieza diferida.
      gateway.activeUser = userA;
      bloc.add(const SyncPublicationsRequested());
      await waitForState(
        bloc,
        (s) =>
            !s.loading &&
            !s.isSyncing &&
            s.outboxByPublicationId[syncedPub.id] == null &&
            s.pendingCleanupCount == 0,
      );

      expect(gateway.remoteById[syncedPub.id]?.isDeleted, isTrue);
      expect(gateway.deletedPaths, contains(remotePhoto));
      expect(gateway.storageObjects.containsKey(remotePhoto), isFalse);
    });

    test('4C.4-11: storage_cleanup_queue protects files still referenced by active publications or pending upserts', () async {
      final ctx = await openIsolatedStore();
      final userA = oauthUser(userAUuid);
      final referencedPath =
          '$userAUuid/$pub1Uuid/33333333-3333-4333-8333-333333333301.jpg';
      final gateway = _MockServerSyncGateway(activeUser: userA);
      gateway.storageObjects[referencedPath] = validJpegBytes;

      final activeItem = LostFoundItem(
        id: pub1Uuid,
        ownerId: userAUuid,
        ownerName: userA.name,
        kind: PublicationKind.lost,
        name: 'Bicicleta',
        description: 'Rodada 26',
        category: 'Otros',
        location: 'Bicipuerto',
        eventDate: DateTime.utc(2026, 6, 15),
        createdAt: DateTime.utc(2026, 6, 15),
        updatedAt: DateTime.utc(2026, 6, 15),
        status: PublicationStatus.pending,
        remotePhotoPath: referencedPath,
        syncStatus: PublicationSyncStatus.synced,
        baseServerRevision: 1,
      );
      await ctx.store.save(activeItem);
      final task = await ctx.store.enqueueStorageCleanup(
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        publicationId: pub1Uuid,
        objectPath: referencedPath,
        reason: StorageCleanupReason.photoRemoved,
      );

      final coordinator = PublicationSyncCoordinator(
        store: ctx.store,
        gateway: gateway,
      );
      final deferredRes = await coordinator.drainStorageCleanupQueue(
        activeProfile: userA,
      );
      expect(deferredRes.deferredActiveReferenceCount, 1);
      expect(deferredRes.completedCount, 0);
      expect(gateway.deletedPaths, isEmpty);
      expect(gateway.storageObjects.containsKey(referencedPath), isTrue);

      // Si tampoco se elimina de la fila pero la publicación cambia a null y sale el upsert, se limpia.
      await ctx.store.updateOwnedPublication(
        updated: activeItem.copyWith(clearRemotePhotoPath: true),
        actorUserId: userAUuid,
      );
      await ctx.db.update(
        'storage_cleanup_queue',
        {'status': StorageCleanupStatus.pending.dbValue, 'next_retry_at': null},
        where: 'id = ?',
        whereArgs: [task.id],
      );
      final cleanRes = await coordinator.drainStorageCleanupQueue(
        activeProfile: userA,
      );
      expect(cleanRes.completedCount, 1);
      expect(gateway.deletedPaths, [referencedPath]);
    });

    test('4C.4-12: Prevents deleting foreign Storage objects outside auth.uid() prefix', () async {
      final ctx = await openIsolatedStore();
      final userA = oauthUser(userAUuid);
      final foreignPath =
          '$userBUuid/$pub2Uuid/55555555-5555-4555-8555-555555555501.jpg';
      final gateway = _MockServerSyncGateway(activeUser: userA);
      gateway.storageObjects[foreignPath] = validJpegBytes;

      // 1. Store rechaza encolar objetos de otro propietario.
      await expectLater(
        () => ctx.store.enqueueStorageCleanup(
          ownerId: userAUuid,
          ownerAuthSource: 'google_oauth',
          publicationId: pub2Uuid,
          objectPath: foreignPath,
          reason: StorageCleanupReason.tombstone,
        ),
        throwsArgumentError,
      );

      // 2. Gateway rechaza eliminación directa de objetos ajenos.
      await expectLater(
        () => gateway.deleteStorageObject(
          bucketId: kPublicationPhotosBucketId,
          objectPath: foreignPath,
        ),
        throwsA(
          isA<PublicationSyncException>().having(
            (e) => e.kind,
            'kind',
            PublicationSyncErrorKind.forbidden,
          ),
        ),
      );

      // 3. Una fila manipulada/corrupta en SQLite con owner_id = userA y ruta de userB
      //    es puesta en cuarentena (failed_permanent) sin tocar Storage.
      await ctx.db.insert('storage_cleanup_queue', {
        'id': '66666666-6666-4666-8666-666666666601',
        'owner_id': userAUuid,
        'publication_id': pub2Uuid,
        'bucket_id': kPublicationPhotosBucketId,
        'object_path': foreignPath,
        'reason': StorageCleanupReason.tombstone.dbValue,
        'status': StorageCleanupStatus.pending.dbValue,
        'attempts': 0,
        'created_at': DateTime.utc(2026, 6, 15).toIso8601String(),
        'updated_at': DateTime.utc(2026, 6, 15).toIso8601String(),
      });

      final coordinator = PublicationSyncCoordinator(
        store: ctx.store,
        gateway: gateway,
      );
      final res = await coordinator.drainStorageCleanupQueue(
        activeProfile: userA,
      );
      expect(res.completedCount, 0);
      expect(gateway.deletedPaths, isEmpty);
      expect(gateway.storageObjects.containsKey(foreignPath), isTrue);

      final rowsAfter = await ctx.db.query(
        'storage_cleanup_queue',
        where: 'id = ?',
        whereArgs: ['66666666-6666-4666-8666-666666666601'],
      );
      expect(rowsAfter, hasLength(1));
      expect(
        rowsAfter.first['status'],
        StorageCleanupStatus.failedPermanent.dbValue,
      );
      expect(rowsAfter.first['last_error'], 'FORBIDDEN_FOREIGN_STORAGE_OBJECT');
    });

    testWidgets(
      '4C.4-13: WidgetsBindingObserver on AppLifecycleState.resumed triggers interrupted recovery and sync',
      (WidgetTester tester) async {
        final ctx = (await tester.runAsync(openIsolatedStore))!;
        final userA = oauthUser(userAUuid);
        final auth = _TestAuthGateway(initialUser: userA);
        final gateway = _MockServerSyncGateway(
          activeUser: null,
        ); // arranca sin sesión remota

        final bloc = LostFoundBloc(
          store: ctx.store,
          authGateway: auth,
          deviceRegistryGateway: const _NoopFcmGateway(),
          publicationSyncGateway: gateway,
          enableAutoRetryTimer: false,
        );
        final router = GoRouter(
          routes: [
            GoRoute(path: '/', builder: (_, _) => const LostFoundHome()),
          ],
        );
        addTearDown(() async {
          router.dispose();
          await auth.dispose();
        });

        // Dejar una operación in_flight huérfana de una sesión interrumpida.
        final item = LostFoundItem(
          id: pub1Uuid,
          ownerId: userAUuid,
          ownerName: userA.name,
          kind: PublicationKind.lost,
          name: 'Paraguas rojo',
          description: 'Interrumpido al cerrar app',
          category: 'Otros',
          location: 'Entrada sur',
          eventDate: DateTime.utc(2026, 6, 15),
          createdAt: DateTime.utc(2026, 6, 15),
          updatedAt: DateTime.utc(2026, 6, 15),
          status: PublicationStatus.pending,
          syncStatus: PublicationSyncStatus.pending,
        );
        await tester.runAsync(() async {
          await ctx.store.save(item);
          final outbox = await ctx.store.enqueueSyncOutbox(
            entityId: pub1Uuid,
            ownerId: userAUuid,
            ownerAuthSource: 'google_oauth',
            operation: SyncOutboxOperation.upsert,
            payload: item.toSyncPayloadMap(),
            localRevision: 1,
            baseServerRevision: 0,
          );
          await ctx.store.claimOutboxOperationCas(outbox.id);
        });
        bloc.add(const InitializeWorkspace());
        await pumpUntil(
          tester,
          bloc,
          (s) =>
              !s.loading &&
              !s.isSyncing &&
              s.items.any((x) => x.id == pub1Uuid),
        );
        await tester.pumpWidget(
          BlocProvider.value(
            value: bloc,
            child: MaterialApp.router(routerConfig: router),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Pendiente de sincronización'), findsOneWidget);

        // Activar conectividad y simular vuelta al primer plano del SO.
        gateway.activeUser = userA;
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await pumpUntil(
          tester,
          bloc,
          (s) =>
              !s.loading &&
              !s.isSyncing &&
              s.items.any(
                (x) =>
                    x.id == pub1Uuid &&
                    x.syncStatus == PublicationSyncStatus.synced,
              ),
        );
        await tester.pumpAndSettle();

        expect(bloc.state.items.first.syncStatus, PublicationSyncStatus.synced);
        expect(find.text('Sincronizado'), findsOneWidget);
        final outboxAfter = await tester.runAsync(
          () => ctx.store.getOutboxEntry(entityId: pub1Uuid),
        );
        expect(outboxAfter, isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        await tester.runAsync(() async {
          await bloc.close();
          await ctx.db.close();
          if (await ctx.tempDir.exists()) {
            try {
              await ctx.tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      },
    );

    test('4C.4-14: Prevents concurrent sync execution by coalescing simultaneous triggers in LostFoundBloc', () async {
      final ctx = await openIsolatedStore();
      final userA = oauthUser(userAUuid);
      final auth = _TestAuthGateway(initialUser: userA);
      final firstRpcGate = Completer<void>();
      final gateway = _MockServerSyncGateway(activeUser: userA);
      gateway.beforeRpc = (req) async {
        if (!firstRpcGate.isCompleted) {
          await firstRpcGate.future;
        }
      };

      final bloc = LostFoundBloc(
        store: ctx.store,
        authGateway: auth,
        deviceRegistryGateway: const _NoopFcmGateway(),
        publicationSyncGateway: gateway,
        enableAutoRetryTimer: false,
      );
      addTearDown(() async {
        await bloc.close();
        await auth.dispose();
        await ctx.db.close();
        if (await ctx.tempDir.exists()) {
          await ctx.tempDir.delete(recursive: true);
        }
      });

      bloc.add(const InitializeWorkspace());
      await waitBlocSettled(bloc);

      final offlineItem = LostFoundItem(
        id: pub1Uuid,
        ownerId: userAUuid,
        ownerName: userA.name,
        kind: PublicationKind.lost,
        name: 'USB 64GB',
        description: 'Negra con tapa',
        category: 'Electrónica',
        location: 'Cómputo',
        eventDate: DateTime.utc(2026, 6, 15),
        createdAt: DateTime.utc(2026, 6, 15),
        updatedAt: DateTime.utc(2026, 6, 15),
        status: PublicationStatus.pending,
        syncStatus: PublicationSyncStatus.pending,
      );
      await ctx.store.save(offlineItem);
      await ctx.store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: offlineItem.toSyncPayloadMap(),
        localRevision: 1,
        baseServerRevision: 0,
      );

      // Disparar múltiples sincronizaciones simultáneas mientras la primera espera red.
      bloc.add(const SyncPublicationsRequested());
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(bloc.state.isSyncing, isTrue);

      bloc.add(const AppLifecycleResumed());
      bloc.add(const SyncPublicationsRequested());
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(gateway.maxConcurrentRpc, 1);

      firstRpcGate.complete();
      await waitBlocSettled(bloc);

      expect(bloc.state.isSyncing, isFalse);
      expect(gateway.maxConcurrentRpc, 1);
      expect(bloc.state.items.first.syncStatus, PublicationSyncStatus.synced);
    });

    testWidgets(
      '4C.4-15: conflict_paused displays UI badge/card, supports adopt & reissue, and blocks reactivating remote tombstones',
      (WidgetTester tester) async {
        final ctx = (await tester.runAsync(openIsolatedStore))!;
        final userA = oauthUser(userAUuid);
        final auth = _TestAuthGateway(initialUser: userA);
        final gateway = _MockServerSyncGateway(activeUser: userA);
        gateway.remoteById[pub1Uuid] = RemotePublicationRecord(
          id: pub1Uuid,
          ownerId: userAUuid,
          ownerName: userA.name,
          kind: PublicationKind.lost,
          name: 'Versión Servidor',
          description: 'Editado desde la web',
          category: 'Otros',
          location: 'Dirección',
          eventDateUtc: DateTime.utc(2026, 6, 15),
          createdAtUtc: DateTime.utc(2026, 6, 15),
          updatedAtUtc: DateTime.utc(2026, 6, 16),
          status: PublicationStatus.recovered,
          serverRevision: 4,
        );

        final localItem = LostFoundItem(
          id: pub1Uuid,
          ownerId: userAUuid,
          ownerName: userA.name,
          kind: PublicationKind.lost,
          name: 'Versión Local',
          description: 'Cambio offline',
          category: 'Otros',
          location: 'Cafetería',
          eventDate: DateTime.utc(2026, 6, 15),
          createdAt: DateTime.utc(2026, 6, 15),
          updatedAt: DateTime.utc(2026, 6, 15),
          status: PublicationStatus.pending,
          syncStatus: PublicationSyncStatus.conflict,
          localRevision: 2,
          baseServerRevision: 1,
        );
        await tester.runAsync(() async {
          await ctx.store.save(localItem);
          final outbox = await ctx.store.enqueueSyncOutbox(
            entityId: pub1Uuid,
            ownerId: userAUuid,
            ownerAuthSource: 'google_oauth',
            operation: SyncOutboxOperation.upsert,
            payload: localItem.toSyncPayloadMap(),
            localRevision: 2,
            baseServerRevision: 1,
          );
          final claimed = await ctx.store.claimOutboxOperationCas(outbox.id);
          await ctx.store.recordOutboxFailureCas(
            outboxId: outbox.id,
            claimToken: claimed!.inFlightOpId!,
            nextStatus: SyncOutboxStatus.conflictPaused,
            errorMessage: 'CONFLICT_MAX_REBASES_EXCEEDED',
          );
        });

        final bloc = LostFoundBloc(
          store: ctx.store,
          authGateway: auth,
          deviceRegistryGateway: const _NoopFcmGateway(),
          publicationSyncGateway: gateway,
          enableAutoRetryTimer: false,
        );
        final router = GoRouter(
          initialLocation: '/publication/$pub1Uuid',
          routes: [
            GoRoute(path: '/', builder: (_, _) => const LostFoundHome()),
            GoRoute(
              path: '/publication/:id',
              builder: (_, st) =>
                  LostFoundDetailPage(id: st.pathParameters['id']!),
            ),
          ],
        );
        addTearDown(() async {
          router.dispose();
          await auth.dispose();
        });

        // Iniciar con gateway desconectado temporalmente en Initialize para inspeccionar el conflicto pausado en UI.
        gateway.activeUser = null;
        bloc.add(const InitializeWorkspace());
        await pumpUntil(
          tester,
          bloc,
          (s) =>
              !s.loading &&
              !s.isSyncing &&
              s.items.any((x) => x.id == pub1Uuid),
        );

        gateway.activeUser = userA;
        await tester.pumpWidget(
          BlocProvider.value(
            value: bloc,
            child: MaterialApp.router(routerConfig: router),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Conflicto pendiente'), findsOneWidget);
        expect(find.text('Conflicto de sincronización'), findsOneWidget);
        expect(find.text('Usar versión del servidor'), findsOneWidget);
        expect(find.text('Reenviar mis cambios locales'), findsOneWidget);

        // Adoptar versión del servidor desde la UI.
        await tester.tap(find.text('Usar versión del servidor'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Confirmar'));
        await pumpUntil(
          tester,
          bloc,
          (s) =>
              !s.loading &&
              !s.isSyncing &&
              s.outboxByPublicationId[pub1Uuid] == null &&
              s.items.any((x) => x.name == 'Versión Servidor'),
        );
        await tester.pumpAndSettle();

        expect(find.text('Versión Servidor'), findsOneWidget);
        expect(find.text('Sincronizado'), findsOneWidget);
        final out1 = await tester.runAsync(
          () => ctx.store.getOutboxEntry(entityId: pub1Uuid),
        );
        expect(out1, isNull);

        // Además verificar protección TOMBSTONE_TERMINAL al intentar reenviar sobre tombstone remoto.
        gateway.remoteById[pub2Uuid] = RemotePublicationRecord(
          id: pub2Uuid,
          ownerId: userAUuid,
          ownerName: userA.name,
          kind: PublicationKind.lost,
          name: 'Eliminada remoto',
          description: 'Tombstone',
          category: 'Otros',
          location: 'Patio',
          eventDateUtc: DateTime.utc(2026, 6, 15),
          createdAtUtc: DateTime.utc(2026, 6, 15),
          updatedAtUtc: DateTime.utc(2026, 6, 17),
          deletedAtUtc: DateTime.utc(2026, 6, 17),
          status: PublicationStatus.pending,
          serverRevision: 3,
        );
        final item2 = LostFoundItem(
          id: pub2Uuid,
          ownerId: userAUuid,
          ownerName: userA.name,
          kind: PublicationKind.lost,
          name: 'Intento reactivar',
          description: 'Editado offline',
          category: 'Otros',
          location: 'Patio',
          eventDate: DateTime.utc(2026, 6, 15),
          createdAt: DateTime.utc(2026, 6, 15),
          updatedAt: DateTime.utc(2026, 6, 15),
          status: PublicationStatus.pending,
          syncStatus: PublicationSyncStatus.conflict,
          localRevision: 2,
          baseServerRevision: 1,
        );
        final refuseReactivate = (await tester.runAsync(() async {
          await ctx.store.save(item2);
          final out2 = await ctx.store.enqueueSyncOutbox(
            entityId: pub2Uuid,
            ownerId: userAUuid,
            ownerAuthSource: 'google_oauth',
            operation: SyncOutboxOperation.upsert,
            payload: item2.toSyncPayloadMap(),
            localRevision: 2,
            baseServerRevision: 1,
          );
          final cl2 = await ctx.store.claimOutboxOperationCas(out2.id);
          await ctx.store.recordOutboxFailureCas(
            outboxId: out2.id,
            claimToken: cl2!.inFlightOpId!,
            nextStatus: SyncOutboxStatus.conflictPaused,
            errorMessage: 'CONFLICT_DELETED_REMOTE',
          );

          final coordinator = PublicationSyncCoordinator(
            store: ctx.store,
            gateway: gateway,
          );
          return coordinator.resolveConflictPausedPublication(
            pub2Uuid,
            strategy: ExpiredReconciliationStrategy.reissueLocalOnRemoteBase,
            activeProfile: userA,
          );
        }))!;
        expect(
          refuseReactivate.outcome,
          ExpiredReconciliationOutcome.pausedOnConflict,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        await tester.runAsync(() async {
          await bloc.close();
          await ctx.db.close();
          if (await ctx.tempDir.exists()) {
            try {
              await ctx.tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      },
    );

    testWidgets(
      '4C.4-16: reconcile_required blocks edits/deletes in UI & Store and allows safe reconciliation',
      (WidgetTester tester) async {
        final ctx = (await tester.runAsync(openIsolatedStore))!;
        final userA = oauthUser(userAUuid);
        final auth = _TestAuthGateway(initialUser: userA);
        final gateway = _MockServerSyncGateway(activeUser: null);
        gateway.remoteById[pub1Uuid] = RemotePublicationRecord(
          id: pub1Uuid,
          ownerId: userAUuid,
          ownerName: userA.name,
          kind: PublicationKind.lost,
          name: 'Mochila expirada',
          description: 'Estado en servidor rev=1',
          category: 'Mochilas y bolsos',
          location: 'Biblioteca',
          eventDateUtc: DateTime.utc(2026, 5, 1),
          createdAtUtc: DateTime.utc(2026, 5, 1),
          updatedAtUtc: DateTime.utc(2026, 5, 1),
          status: PublicationStatus.pending,
          serverRevision: 1,
        );

        final localItem = LostFoundItem(
          id: pub1Uuid,
          ownerId: userAUuid,
          ownerName: userA.name,
          kind: PublicationKind.lost,
          name: 'Mochila expirada',
          description: 'Edición tras >14 días',
          category: 'Mochilas y bolsos',
          location: 'Biblioteca',
          eventDate: DateTime.utc(2026, 5, 1),
          createdAt: DateTime.utc(2026, 5, 1),
          updatedAt: DateTime.utc(2026, 5, 20),
          status: PublicationStatus.pending,
          syncStatus: PublicationSyncStatus.pending,
          localRevision: 2,
          baseServerRevision: 1,
        );
        await tester.runAsync(() async {
          await ctx.store.save(localItem);
          final outbox = await ctx.store.enqueueSyncOutbox(
            entityId: pub1Uuid,
            ownerId: userAUuid,
            ownerAuthSource: 'google_oauth',
            operation: SyncOutboxOperation.upsert,
            payload: localItem.toSyncPayloadMap(),
            localRevision: 2,
            baseServerRevision: 1,
          );
          final claimed = await ctx.store.claimOutboxOperationCas(outbox.id);
          await ctx.store.recordOutboxFailureCas(
            outboxId: outbox.id,
            claimToken: claimed!.inFlightOpId!,
            nextStatus: SyncOutboxStatus.reconcileRequired,
            errorMessage: 'EXPIRED_COOPERATIVE_WINDOW_14D',
          );
        });

        // El Store bloquea mutaciones directas mientras está en reconcile_required.
        Object? blockedError;
        await tester.runAsync(() async {
          try {
            await ctx.store.updateOwnedPublication(
              updated: localItem.copyWith(name: 'Cambio prohibido'),
              actorUserId: userAUuid,
            );
          } catch (e) {
            blockedError = e;
          }
        });
        expect(blockedError, isStateError);

        final bloc = LostFoundBloc(
          store: ctx.store,
          authGateway: auth,
          deviceRegistryGateway: const _NoopFcmGateway(),
          publicationSyncGateway: gateway,
          enableAutoRetryTimer: false,
        );
        final router = GoRouter(
          initialLocation: '/publication/$pub1Uuid',
          routes: [
            GoRoute(path: '/', builder: (_, _) => const LostFoundHome()),
            GoRoute(
              path: '/publication/:id',
              builder: (_, st) =>
                  LostFoundDetailPage(id: st.pathParameters['id']!),
            ),
          ],
        );
        addTearDown(() async {
          router.dispose();
          await auth.dispose();
        });

        bloc.add(const InitializeWorkspace());
        await pumpUntil(
          tester,
          bloc,
          (s) =>
              !s.loading &&
              !s.isSyncing &&
              s.items.any((x) => x.id == pub1Uuid),
        );

        await tester.pumpWidget(
          BlocProvider.value(
            value: bloc,
            child: MaterialApp.router(routerConfig: router),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Requiere reconciliación'), findsOneWidget);
        expect(find.text('Reconciliación obligatoria'), findsOneWidget);
        expect(find.text('Verificar estado en el servidor'), findsOneWidget);

        // Botones de mutación local deshabilitados hasta completar reconciliación.
        final recoverBtn = tester.widget<ButtonStyleButton>(
          find.widgetWithText(FilledButton, 'Marcar recuperado'),
        );
        expect(recoverBtn.onPressed, isNull);
        final deleteBtn = tester.widget<ButtonStyleButton>(
          find.widgetWithText(OutlinedButton, 'Eliminar'),
        );
        expect(deleteBtn.onPressed, isNull);

        // Reconectar y reconciliar de forma segura.
        gateway.activeUser = userA;
        bloc.add(
          const ResolvePublicationConflictRequested(
            publicationId: pub1Uuid,
            strategy: ExpiredReconciliationStrategy.autoSafe,
          ),
        );
        await pumpUntil(
          tester,
          bloc,
          (s) =>
              !s.loading &&
              !s.isSyncing &&
              s.outboxByPublicationId[pub1Uuid] == null &&
              s.items.any(
                (x) =>
                    x.id == pub1Uuid &&
                    x.syncStatus == PublicationSyncStatus.synced,
              ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Sincronizado'), findsOneWidget);
        final outAfter = await tester.runAsync(
          () => ctx.store.getOutboxEntry(entityId: pub1Uuid),
        );
        expect(outAfter, isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        await tester.runAsync(() async {
          await bloc.close();
          await ctx.db.close();
          if (await ctx.tempDir.exists()) {
            try {
              await ctx.tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      },
    );

    test('4C.4-17: Signed URLs cache hit before expiration, refresh near/past expiry, clear on session switch, and never leak tokens', () async {
      final tempDir = await Directory.systemTemp.createTemp('lf_signed_url_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      var clock = DateTime.utc(2026, 6, 15, 12, 0, 0);
      final gateway = _MockServerSyncGateway(activeUser: oauthUser(userAUuid));
      final photoService = PublicationPhotoService(
        gateway: gateway,
        cacheDirectoryProvider: () async => tempDir,
        clockUtc: () => clock,
        signedUrlTtlSeconds: 300,
        signedUrlRefreshMargin: const Duration(seconds: 45),
      );

      final path = '$userAUuid/$pub1Uuid/foto.jpg';

      // t=0: solicita primera URL firmada.
      final u1 = await photoService.getSignedUrlForObject(path);
      expect(gateway.signedUrlRequestCount, 1);

      // t=120s: dentro de vigencia (>45s restantes), reutiliza caché.
      clock = clock.add(const Duration(seconds: 120));
      final u2 = await photoService.getSignedUrlForObject(path);
      expect(u2.signedUrl, u1.signedUrl);
      expect(gateway.signedUrlRequestCount, 1);

      // t=260s: dentro del margen de 45s antes de los 300s, renueva automáticamente.
      clock = clock.add(const Duration(seconds: 140));
      final u3 = await photoService.getSignedUrlForObject(path);
      expect(u3.signedUrl, isNot(u1.signedUrl));
      expect(gateway.signedUrlRequestCount, 2);

      // Cambio de sesión invalida caché de URLs firmadas inmediatamente.
      gateway.activeUser = oauthUser(userBUuid);
      photoService.clearForSessionChange(userBUuid);
      final u4 = await photoService.getSignedUrlForObject(path);
      expect(u4.signedUrl, isNot(u3.signedUrl));
      expect(gateway.signedUrlRequestCount, 3);

      // Nunca exponer tokens/firmas en excepciones sanitizadas.
      final sanitized = PublicationSyncException.sanitizeMessage(
        'Error GET https://x.supabase.co/storage/v1/object/sign/publication-photos/a.jpg?token=SECRET_TOK_1&X-Amz-Signature=SIG_999',
      );
      expect(sanitized, isNot(contains('SECRET_TOK_1')));
      expect(sanitized, isNot(contains('SIG_999')));
    });

    testWidgets(
      '4C.4-18: Offline cached photo renders without connection and UI handles 404, 403, and offline misses gracefully',
      (WidgetTester tester) async {
        final ctx = (await tester.runAsync(openIsolatedStore))!;
        final userA = oauthUser(userAUuid);
        final remotePath =
            '$userAUuid/$pub1Uuid/77777777-7777-4777-8777-777777777701.png';
        final gateway = _MockServerSyncGateway(activeUser: userA);
        gateway.storageObjects[remotePath] = validPngBytes;

        final photoService = PublicationPhotoService(
          gateway: gateway,
          cacheDirectoryProvider: () async => ctx.tempDir,
        );

        final syncedItem = LostFoundItem(
          id: pub1Uuid,
          ownerId: userAUuid,
          ownerName: userA.name,
          kind: PublicationKind.found,
          name: 'Audífonos cacheados',
          description: 'Con foto en Storage',
          category: 'Electrónica',
          location: 'Biblioteca',
          eventDate: DateTime.utc(2026, 6, 15),
          createdAt: DateTime.utc(2026, 6, 15),
          updatedAt: DateTime.utc(2026, 6, 15),
          status: PublicationStatus.pending,
          remotePhotoPath: remotePath,
          syncStatus: PublicationSyncStatus.synced,
          baseServerRevision: 1,
        );

        // 1. Online: descarga y guarda en caché local persistente.
        final onlineResolved = (await tester.runAsync(
          () => photoService.resolvePhoto(syncedItem),
        ))!;
        expect(onlineResolved.status, ResolvedPhotoStatus.cachedFile);
        expect(onlineResolved.file, isNotNull);
        expect(onlineResolved.file!.existsSync(), isTrue);
        expect(gateway.downloadCount, 1);

        // 2. Desconectado completamente: lee desde caché local sin tocar Storage.
        gateway.activeUser = null;
        final offlineResolved = (await tester.runAsync(
          () => photoService.resolvePhoto(syncedItem),
        ))!;
        expect(offlineResolved.status, ResolvedPhotoStatus.cachedFile);
        expect(gateway.downloadCount, 1);

        // 3. Renderizar UI offline con fotografía cacheada en LostFoundDetailPage.
        final auth = _TestAuthGateway(initialUser: userA);
        final bloc = LostFoundBloc(
          store: ctx.store,
          authGateway: auth,
          deviceRegistryGateway: const _NoopFcmGateway(),
          publicationSyncGateway: gateway,
          photoService: photoService,
          enableAutoRetryTimer: false,
        );
        final router = GoRouter(
          initialLocation: '/publication/$pub1Uuid',
          routes: [
            GoRoute(path: '/', builder: (_, _) => const LostFoundHome()),
            GoRoute(
              path: '/publication/:id',
              builder: (_, st) =>
                  LostFoundDetailPage(id: st.pathParameters['id']!),
            ),
          ],
        );
        addTearDown(() async {
          router.dispose();
          await auth.dispose();
        });

        await tester.runAsync(() async {
          await ctx.store.save(syncedItem);
        });
        bloc.add(const InitializeWorkspace());
        await pumpUntil(
          tester,
          bloc,
          (s) =>
              !s.loading &&
              !s.isSyncing &&
              s.items.any((x) => x.id == pub1Uuid),
        );

        await tester.pumpWidget(
          BlocProvider.value(
            value: bloc,
            child: MaterialApp.router(routerConfig: router),
          ),
        );
        for (var i = 0; i < 50 && find.byType(Image).evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        await tester.pumpAndSettle();

        expect(find.byType(Image), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 4. Manejo graceful de 404 y 403 y sin conexión sin caché previa.
        gateway.activeUser = userA;
        final missingItem = syncedItem.copyWith(
          remotePhotoPath:
              '$userAUuid/$pub1Uuid/88888888-8888-4888-8888-888888888404.png',
        );
        final res404 = (await tester.runAsync(
          () => photoService.resolvePhoto(missingItem),
        ))!;
        expect(res404.status, ResolvedPhotoStatus.missingRemote);

        final forbiddenItem = syncedItem.copyWith(
          remotePhotoPath:
              '$userAUuid/$pub1Uuid/88888888-8888-4888-8888-888888888403.png',
        );
        gateway.forcedDownloadError = const PublicationSyncException(
          kind: PublicationSyncErrorKind.forbidden,
          message: 'Forbidden',
          sqlStateOrStatus: '403',
        );
        final res403 = (await tester.runAsync(
          () => photoService.resolvePhoto(forbiddenItem),
        ))!;
        expect(res403.status, ResolvedPhotoStatus.forbidden);

        gateway.forcedDownloadError = null;
        gateway.activeUser = null;
        final resOfflineMiss = (await tester.runAsync(
          () => photoService.resolvePhoto(missingItem),
        ))!;
        expect(resOfflineMiss.status, ResolvedPhotoStatus.offlineUnavailable);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        await tester.runAsync(() async {
          await bloc.close();
          await ctx.db.close();
          if (await ctx.tempDir.exists()) {
            try {
              await ctx.tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      },
    );

    test('4C.4-19: RefreshUserActivity during InitializeWorkspace never clears restored currentUser', () async {
      final ctx = await openIsolatedStore();
      final userA = oauthUser(userAUuid);
      final gateway = _MockServerSyncGateway(activeUser: userA);
      final auth = _TestAuthGateway(initialUser: userA);
      final bloc = LostFoundBloc(
        store: ctx.store,
        authGateway: auth,
        deviceRegistryGateway: const _NoopFcmGateway(),
        publicationSyncGateway: gateway,
        enableAutoRetryTimer: false,
      );

      bloc
        ..add(const RefreshUserActivity())
        ..add(const InitializeWorkspace())
        ..add(const RefreshUserActivity());

      await waitForState(
        bloc,
        (s) => !s.loading && !s.isSyncing && s.currentUser?.id == userAUuid,
      );
      // Dar tiempo a cualquier RefreshUserActivity rezagado para confirmar que no limpia currentUser.
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(bloc.state.currentUser?.id, userAUuid);

      await bloc.close();
      await auth.dispose();
      await ctx.db.close();
      if (await ctx.tempDir.exists()) {
        await ctx.tempDir.delete(recursive: true);
      }
    });

    test('4C.4-20: Same-user restart preserves photo cache while sign-out and account switch wipe private caches and isolate unpublished drafts', () async {
      final ctx = await openIsolatedStore();
      final userA = oauthUser(userAUuid, name: 'Usuario A');
      final userB = oauthUser(userBUuid, name: 'Usuario B');
      final syncedRemotePath =
          '$userAUuid/$pub1Uuid/11111111-1111-4111-8111-111111111101.png';

      final gateway = _MockServerSyncGateway(activeUser: userA);
      gateway.storageObjects[syncedRemotePath] = validPngBytes;
      final syncedRecord = RemotePublicationRecord(
        id: pub1Uuid,
        ownerId: userAUuid,
        ownerName: userA.name,
        kind: PublicationKind.lost,
        name: 'Sincronizada A',
        description: 'Con foto remota y local',
        category: 'Documentos',
        location: 'Edificio A',
        eventDateUtc: DateTime.utc(2026, 6, 15),
        createdAtUtc: DateTime.utc(2026, 6, 15),
        updatedAtUtc: DateTime.utc(2026, 6, 15),
        status: PublicationStatus.pending,
        photoPath: syncedRemotePath,
        serverRevision: 1,
      );
      gateway.remoteById[pub1Uuid] = syncedRecord;

      final photoDir = Directory(p.join(ctx.tempDir.path, 'lost_found_photos'));
      await photoDir.create(recursive: true);
      final syncedLocalFile = File(p.join(photoDir.path, 'synced_a.png'));
      await syncedLocalFile.writeAsBytes(validPngBytes, flush: true);
      final draftLocalFile = File(p.join(photoDir.path, 'draft_a.png'));
      await draftLocalFile.writeAsBytes(validPngBytes, flush: true);

      await ctx.store.saveActiveProfile(userA);
      await ctx.store.save(
        syncedRecord.toDomainItem().copyWith(
          localPhotoPath: syncedLocalFile.path,
        ),
      );
      final draftItem = LostFoundItem(
        id: pub2Uuid,
        ownerId: userAUuid,
        ownerName: userA.name,
        kind: PublicationKind.lost,
        name: 'Borrador Offline A',
        description: 'No subido aún',
        category: 'Llaves',
        location: 'Cancha',
        eventDate: DateTime.utc(2026, 6, 15),
        createdAt: DateTime.utc(2026, 6, 15),
        updatedAt: DateTime.utc(2026, 6, 15),
        status: PublicationStatus.pending,
        localPhotoPath: draftLocalFile.path,
        syncStatus: PublicationSyncStatus.pending,
        baseServerRevision: 0,
        localRevision: 1,
      );
      await ctx.store.save(draftItem);
      await ctx.store.enqueueSyncOutbox(
        entityId: pub2Uuid,
        ownerId: userAUuid,
        ownerAuthSource: userA.authSource,
        operation: SyncOutboxOperation.upsert,
        payload: {'name': draftItem.name},
        localRevision: 1,
        baseServerRevision: 0,
        mutationId: '99999999-9999-4999-8999-999999999901',
      );

      final photoService = PublicationPhotoService(
        gateway: gateway,
        cacheDirectoryProvider: () async => ctx.tempDir,
      );
      final syncedBeforeInit = (await ctx.store.getPublicationById(pub1Uuid))!;
      final cacheDir = Directory(
        p.join(ctx.tempDir.path, 'publication_photo_cache'),
      );
      expect(
        await photoService.resolvePhoto(
          syncedBeforeInit.copyWith(clearPhotoPath: true),
        ),
        isA<ResolvedPhotoResult>().having(
          (r) => r.status,
          'status',
          ResolvedPhotoStatus.cachedFile,
        ),
      );
      expect(cacheDir.listSync().whereType<File>().length, 1);

      // (a) Reinicio en frío con el mismo usuario A conserva la caché offline.
      gateway.activeUser = null;
      await ctx.store.savePhotoCacheOwnerId(userAUuid);
      final auth = _TestAuthGateway(initialUser: userA, nextSignInUser: userB);
      final bloc1 = LostFoundBloc(
        store: ctx.store,
        authGateway: auth,
        deviceRegistryGateway: const _NoopFcmGateway(),
        publicationSyncGateway: gateway,
        photoService: photoService,
        enableAutoRetryTimer: false,
      );
      bloc1.add(const InitializeWorkspace());
      await waitForState(
        bloc1,
        (s) => !s.loading && !s.isSyncing && s.currentUser?.id == userAUuid,
      );
      expect(cacheDir.listSync().whereType<File>().length, 1);
      expect(await ctx.store.getPhotoCacheOwnerId(), userAUuid);
      expect(bloc1.state.items.any((i) => i.id == pub2Uuid), isTrue);

      // (b) Cerrar sesión limpia caché de disco, desvincula fotos ya sincronizadas,
      //     borra ruta pendiente y oculta borradores/outbox sin perder el borrador de A.
      bloc1.add(const NotificationRouteQueued('/chat/private-thread-a'));
      await waitForState(
        bloc1,
        (s) => s.pendingNotificationRoute == '/chat/private-thread-a',
      );

      gateway.activeUser = null;
      bloc1.add(const SignOutRequested());
      await waitForState(
        bloc1,
        (s) => s.currentUser == null && s.feedbackMessage == 'Sesión cerrada.',
      );
      expect(cacheDir.listSync().whereType<File>(), isEmpty);
      expect(await ctx.store.getPhotoCacheOwnerId(), isNull);
      expect(await syncedLocalFile.exists(), isFalse);
      expect(await draftLocalFile.exists(), isTrue);
      final syncedAfterSignOut = (await ctx.store.getPublicationById(
        pub1Uuid,
      ))!;
      expect(syncedAfterSignOut.localPhotoPath, isNull);
      expect(bloc1.state.pendingNotificationRoute, isNull);
      expect(bloc1.state.items.any((i) => i.id == pub2Uuid), isFalse);
      expect(bloc1.state.outboxByPublicationId, isEmpty);

      // (c) Cambio directo de cuenta A -> B limpia caché en disco de A y aísla borradores/outbox.
      await bloc1.close();
      await ctx.store.saveActiveProfile(userA);
      await ctx.store.savePhotoCacheOwnerId(userAUuid);
      gateway.activeUser = userA;
      final cachedAgain = await photoService.resolvePhoto(
        syncedRecord.toDomainItem(),
      );
      expect(cachedAgain.file?.existsSync(), isTrue);
      expect(cacheDir.listSync().whereType<File>().length, 1);

      final authSwitch = _TestAuthGateway(
        initialUser: userA,
        nextSignInUser: userB,
      );
      gateway.activeUser = null;
      final bloc2 = LostFoundBloc(
        store: ctx.store,
        authGateway: authSwitch,
        deviceRegistryGateway: const _NoopFcmGateway(),
        publicationSyncGateway: gateway,
        photoService: photoService,
        enableAutoRetryTimer: false,
      );
      bloc2.add(const InitializeWorkspace());
      await waitForState(
        bloc2,
        (s) => !s.loading && !s.isSyncing && s.currentUser?.id == userAUuid,
      );

      gateway.activeUser = userB;
      bloc2.add(const SignInGoogleRequested());
      await waitForState(
        bloc2,
        (s) => !s.loading && !s.isSyncing && s.currentUser?.id == userBUuid,
      );
      expect(cacheDir.listSync().whereType<File>(), isEmpty);
      expect(await ctx.store.getPhotoCacheOwnerId(), userBUuid);
      expect(bloc2.state.items.any((i) => i.id == pub2Uuid), isFalse);
      expect(bloc2.state.outboxByPublicationId, isEmpty);
      // Borrador offline de A continúa resguardado en SQLite por si A vuelve.
      expect(await ctx.store.getPublicationById(pub2Uuid), isNotNull);

      await bloc2.close();
      await auth.dispose();
      await authSwitch.dispose();
      await ctx.db.close();
      if (await ctx.tempDir.exists()) {
        await ctx.tempDir.delete(recursive: true);
      }
    });
  });
}

final class _TestAuthGateway implements AuthSessionGateway {
  _TestAuthGateway({this.initialUser, this.nextSignInUser});

  UserProfile? initialUser;
  final UserProfile? nextSignInUser;
  final StreamController<AuthLifecycleEvent> _controller =
      StreamController<AuthLifecycleEvent>.broadcast();

  @override
  bool get isConfigured => true;

  @override
  UserProfile? get currentUser => initialUser;

  @override
  Stream<AuthLifecycleEvent> get onAuthStateChange => _controller.stream;

  @override
  Future<UserProfile> signInWithGoogle() async {
    final next = nextSignInUser ?? initialUser!;
    initialUser = next;
    return next;
  }

  @override
  Future<void> signOut() async {
    initialUser = null;
  }

  Future<void> dispose() => _controller.close();
}

final class _NoopFcmGateway implements FcmDeviceRegistryGateway {
  const _NoopFcmGateway();

  @override
  bool get canSync => false;

  @override
  Future<void> registerDevice({
    required String token,
    required String platform,
    String? previousToken,
  }) async {}

  @override
  Future<void> deactivateDevice({required String token}) async {}
}

final class _MockServerSyncGateway implements PublicationSyncGateway {
  _MockServerSyncGateway({this.activeUser});

  UserProfile? activeUser;
  final Map<String, RemotePublicationRecord> remoteById =
      <String, RemotePublicationRecord>{};
  final Map<String, Uint8List> storageObjects = <String, Uint8List>{};
  final List<String> callLog = <String>[];
  final List<String> deletedPaths = <String>[];

  int uploadCount = 0;
  int downloadCount = 0;
  int signedUrlRequestCount = 0;
  String? lastUploadedContentType;
  int _activeRpcCount = 0;
  int maxConcurrentRpc = 0;

  Object? Function()? uploadErrorFactory;
  Object? Function(PublicationMutationRequest req)? rpcErrorFactory;
  Future<void> Function(PublicationMutationRequest req)? beforeRpc;
  PublicationRpcOutcome? nextForcedRpcOutcome;
  Object? forcedDownloadError;

  @override
  bool get hasActiveSession => activeUser != null;

  @override
  UserProfile? get authenticatedUser => activeUser;

  @override
  Future<void> ensureRemoteProfile(UserProfile profile) async {
    if (!isRemotePublicationSyncEligibleProfile(profile)) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.forbidden,
        message: 'Perfil no elegible.',
      );
    }
  }

  @override
  Future<PublicationMutationRpcResponse> syncPublicationMutation(
    PublicationMutationRequest request,
  ) async {
    _activeRpcCount++;
    if (_activeRpcCount > maxConcurrentRpc) {
      maxConcurrentRpc = _activeRpcCount;
    }
    try {
      callLog.add(
        'rpc(${request.operation.dbValue},rev=${request.expectedServerRevision},photo=${request.photoPath})',
      );
      if (beforeRpc != null) {
        await beforeRpc!(request);
      }
      final rpcErr = rpcErrorFactory?.call(request);
      if (rpcErr != null) {
        throw rpcErr;
      }

      final now = DateTime.utc(2026, 6, 15, 12, 0, 0);
      if (nextForcedRpcOutcome != null) {
        return PublicationMutationRpcResponse(
          outcome: nextForcedRpcOutcome!,
          currentServerRevision: remoteById[request.id]?.serverRevision ?? 1,
          serverNowUtc: now,
        );
      }

      final existing = remoteById[request.id];
      if (request.operation == SyncOutboxOperation.delete) {
        final prevPhoto = existing?.photoPath;
        final nextRev = (existing?.serverRevision ?? 0) + 1;
        remoteById[request.id] = RemotePublicationRecord(
          id: request.id,
          ownerId: request.ownerId,
          ownerName: existing?.ownerName ?? request.ownerName ?? 'Usuario',
          kind: existing?.kind ?? request.kind ?? PublicationKind.lost,
          name: existing?.name ?? request.name ?? 'Eliminada',
          description: existing?.description ?? request.description ?? '',
          category: existing?.category ?? request.category ?? 'Otros',
          location: existing?.location ?? request.location ?? '',
          eventDateUtc: existing?.eventDateUtc ?? request.eventDateUtc ?? now,
          createdAtUtc: existing?.createdAtUtc ?? now,
          updatedAtUtc: now,
          deletedAtUtc: now,
          status:
              existing?.status ?? request.status ?? PublicationStatus.pending,
          photoPath: null,
          serverRevision: nextRev,
          lastMutationId: request.mutationId,
        );
        return PublicationMutationRpcResponse(
          outcome: PublicationRpcOutcome.appliedTombstone,
          appliedServerRevision: nextRev,
          currentServerRevision: nextRev,
          deletedAtUtc: now,
          previousPhotoPath: prevPhoto,
          serverNowUtc: now,
        );
      }

      final prevPhoto = existing?.photoPath;
      final nextRev = existing == null ? 1 : existing.serverRevision + 1;
      remoteById[request.id] = RemotePublicationRecord(
        id: request.id,
        ownerId: request.ownerId,
        ownerName: request.ownerName ?? 'Usuario',
        kind: request.kind!,
        name: request.name!,
        description: request.description!,
        category: request.category!,
        location: request.location!,
        eventDateUtc: request.eventDateUtc!,
        createdAtUtc: existing?.createdAtUtc ?? now,
        updatedAtUtc: now,
        resolvedAtUtc: request.resolvedAtUtc,
        status: request.status!,
        photoPath: request.photoPath,
        serverRevision: nextRev,
        lastMutationId: request.mutationId,
      );
      return PublicationMutationRpcResponse(
        outcome: PublicationRpcOutcome.applied,
        appliedServerRevision: nextRev,
        currentServerRevision: nextRev,
        previousPhotoPath: prevPhoto != request.photoPath ? prevPhoto : null,
        serverNowUtc: now,
      );
    } finally {
      _activeRpcCount--;
    }
  }

  @override
  Future<RemotePublicationRecord?> fetchPublicationById(
    String publicationId,
  ) async => remoteById[publicationId.trim().toLowerCase()];

  @override
  Future<List<RemotePublicationRecord>> fetchPublicationsByIds(
    List<String> publicationIds,
  ) async => publicationIds
      .map((id) => remoteById[id.trim().toLowerCase()])
      .whereType<RemotePublicationRecord>()
      .toList();

  @override
  Future<List<RemotePublicationRecord>> fetchIncrementalPublicationsPage({
    DateTime? updatedAtOnOrAfterUtc,
    required int limit,
    required int offset,
  }) async {
    if (offset > 0) return const [];
    return remoteById.values.toList(growable: false);
  }

  @override
  Future<List<RemotePublicationSummary>> fetchPublicationSummariesPage({
    required int limit,
    required int offset,
  }) async {
    if (offset > 0) return const [];
    return remoteById.values
        .map(
          (r) => RemotePublicationSummary(
            id: r.id,
            ownerId: r.ownerId,
            updatedAtUtc: r.updatedAtUtc,
            deletedAtUtc: r.deletedAtUtc,
            serverRevision: r.serverRevision,
          ),
        )
        .toList(growable: false);
  }

  @override
  Future<StorageUploadOutcome> uploadStoragePhoto({
    required String bucketId,
    required String objectPath,
    required Uint8List bytes,
    required String contentType,
  }) async {
    callLog.add('upload($objectPath)');
    final err = uploadErrorFactory?.call();
    if (err != null) {
      throw err;
    }
    uploadCount++;
    lastUploadedContentType = contentType;
    if (storageObjects.containsKey(objectPath)) {
      return StorageUploadOutcome.alreadyExists;
    }
    storageObjects[objectPath] = Uint8List.fromList(bytes);
    return StorageUploadOutcome.uploaded;
  }

  @override
  Future<StorageDeleteOutcome> deleteStorageObject({
    required String bucketId,
    required String objectPath,
  }) async {
    final sessionUid = activeUser?.id.trim().toLowerCase() ?? '';
    if (!isValidCanonicalStoragePhotoPath(
      objectPath,
      expectedOwnerId: sessionUid,
    )) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.forbidden,
        message: 'FORBIDDEN_FOREIGN_STORAGE_OBJECT',
        sqlStateOrStatus: '403',
      );
    }
    deletedPaths.add(objectPath);
    final existed = storageObjects.remove(objectPath) != null;
    return existed
        ? StorageDeleteOutcome.deleted
        : StorageDeleteOutcome.alreadyMissing;
  }

  @override
  Future<SignedPhotoUrlResult> createSignedPhotoUrl({
    required String bucketId,
    required String objectPath,
    int expiresInSeconds = 300,
  }) async {
    signedUrlRequestCount++;
    return SignedPhotoUrlResult(
      signedUrl:
          'https://example.invalid/sign/$bucketId/$objectPath?v=$signedUrlRequestCount&token=signed_$signedUrlRequestCount',
      expiresAtUtc: DateTime.utc(2026, 6, 15, 12).add(
        Duration(seconds: expiresInSeconds + (signedUrlRequestCount - 1) * 260),
      ),
    );
  }

  @override
  Future<Uint8List> downloadStoragePhoto({
    required String bucketId,
    required String objectPath,
  }) async {
    if (forcedDownloadError != null) {
      throw forcedDownloadError!;
    }
    final data = storageObjects[objectPath];
    if (data == null) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.invalidPayload,
        message: 'Fotografía no encontrada.',
        sqlStateOrStatus: '404',
      );
    }
    downloadCount++;
    return data;
  }
}
