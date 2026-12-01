import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lost_found_oauth_fcm_app/lost_found_domain.dart';
import 'package:lost_found_oauth_fcm_app/lost_found_store.dart';
import 'package:lost_found_oauth_fcm_app/publication_sync.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show AuthException, PostgrestException, StorageException;

void main() {
  sqfliteFfiInit();

  const userAUuid = '11111111-2222-4333-8444-555555555501';
  const userBUuid = '22222222-3333-4444-8555-666666666602';
  const pub1Uuid = 'aaaaaaaa-bbbb-4ccc-8ddd-000000000001';
  const pub2Uuid = 'aaaaaaaa-bbbb-4ccc-8ddd-000000000002';
  const pub3Uuid = 'aaaaaaaa-bbbb-4ccc-8ddd-000000000003';
  const mut1Uuid = '99999999-8888-4777-8666-000000000001';
  const mut2Uuid = '99999999-8888-4777-8666-000000000002';

  UserProfile oauthUser(String id, {String name = 'Ana OAuth'}) => UserProfile(
    id: id,
    name: name,
    email: '$id@test.edu',
    authSource: 'google_oauth',
    createdAt: DateTime.utc(2026, 6, 1),
  );

  LostFoundItem sampleLocalPub({
    required String id,
    required String ownerId,
    String name = 'Mochila azul',
    String? remotePhotoPath,
    PublicationSyncStatus syncStatus = PublicationSyncStatus.pending,
    int localRevision = 1,
    int baseServerRevision = 0,
    DateTime? createdAtUtc,
    DateTime? updatedAtUtc,
  }) {
    final created = createdAtUtc ?? DateTime.utc(2026, 6, 10, 10);
    return LostFoundItem(
      id: id,
      ownerId: ownerId,
      ownerName: 'Ana OAuth',
      kind: PublicationKind.lost,
      name: name,
      description: 'Mochila con cierre metálico',
      category: 'Mochilas y bolsos',
      location: 'Biblioteca',
      eventDate: DateTime.utc(2026, 6, 10, 9),
      createdAt: created,
      updatedAt: updatedAtUtc ?? created,
      status: PublicationStatus.pending,
      remotePhotoPath: remotePhotoPath,
      syncStatus: syncStatus,
      localRevision: localRevision,
      baseServerRevision: baseServerRevision,
    );
  }

  RemotePublicationRecord sampleRemoteRecord({
    required String id,
    required String ownerId,
    String name = 'Mochila remota',
    int serverRevision = 1,
    DateTime? updatedAtUtc,
    DateTime? deletedAtUtc,
    String? photoPath,
    String? lastMutationId,
  }) {
    final updated = updatedAtUtc ?? DateTime.utc(2026, 6, 10, 12);
    return RemotePublicationRecord(
      id: id,
      ownerId: ownerId,
      ownerName: 'Autor Remoto',
      kind: PublicationKind.found,
      name: name,
      description: 'Descripción remota válida',
      category: 'Mochilas y bolsos',
      location: 'Biblioteca',
      eventDateUtc: DateTime.utc(2026, 6, 10, 8),
      createdAtUtc: DateTime.utc(2026, 6, 10, 9),
      updatedAtUtc: updated,
      status: PublicationStatus.pending,
      photoPath: photoPath,
      deletedAtUtc: deletedAtUtc,
      serverRevision: serverRevision,
      lastMutationId: lastMutationId,
    );
  }

  Future<({Database db, LostFoundStore store})> openTestStore() async {
    final rawDb = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: LostFoundStore.schemaVersion,
        onCreate: (db, _) => LostFoundStore.createSchema(db),
      ),
    );
    return (db: rawDb, store: LostFoundStore(customDatabase: rawDb));
  }

  group('Fase 4C.3 — PublicationSyncGateway y sincronización Offline-First', () {
    test('4C.3-01: SupabasePublicationSyncGateway validates session/owner eligibility, builds exact RPC params, and redacts sensitive tokens', () async {
      final offlineGateway = SupabasePublicationSyncGateway(
        isReadyProvider: () => false,
      );
      expect(offlineGateway.hasActiveSession, isFalse);
      expect(offlineGateway.authenticatedUser, isNull);

      await expectLater(
        () => offlineGateway.ensureRemoteProfile(oauthUser(userAUuid)),
        throwsA(
          isA<PublicationSyncException>().having(
            (e) => e.kind,
            'kind',
            PublicationSyncErrorKind.unauthenticated,
          ),
        ),
      );

      // Rechaza perfiles local_dev y dev-* antes de tocar el cliente.
      final devProfile = UserProfile(
        id: 'dev-ana',
        name: 'Ana Dev',
        email: 'ana@dev.local',
        authSource: 'local_dev',
        createdAt: DateTime.utc(2026, 1, 1),
      );
      await expectLater(
        () => offlineGateway.ensureRemoteProfile(devProfile),
        throwsA(
          isA<PublicationSyncException>().having(
            (e) => e.kind,
            'kind',
            PublicationSyncErrorKind.forbidden,
          ),
        ),
      );

      // Verifica contrato exacto de los 16 parámetros de sync_publication_mutation.
      final canonicalPhoto = '$userAUuid/$pub1Uuid/foto1.jpg';
      final issuedAt = DateTime.utc(2026, 6, 10, 12, 0, 0);
      final req = PublicationMutationRequest(
        id: pub1Uuid.toUpperCase(),
        ownerId: userAUuid,
        operation: SyncOutboxOperation.upsert,
        expectedServerRevision: 0,
        mutationId: mut1Uuid.toUpperCase(),
        mutationIssuedAtUtc: issuedAt,
        ownerName: 'Ana OAuth',
        kind: PublicationKind.lost,
        name: 'Llaves',
        description: 'Tres llaves plateadas',
        category: 'Llaves',
        location: 'Aula 10',
        eventDateUtc: DateTime.utc(2026, 6, 10, 8),
        status: PublicationStatus.pending,
        photoPath: canonicalPhoto,
      );
      final params = req.toRpcParams();
      expect(params['p_id'], pub1Uuid);
      expect(params['p_operation'], 'upsert');
      expect(params['p_expected_server_revision'], 0);
      expect(params['p_mutation_id'], mut1Uuid);
      expect(params['p_mutation_issued_at'], '2026-06-10T12:00:00.000Z');
      expect(params['p_superseded_mutation_id'], isNull);
      expect(params['p_photo_path'], canonicalPhoto);
      expect(params.length, 16);

      // Clasificación tipada de errores PostgREST / Storage / Red y redacción de secretos.
      final leakedRaw =
          'Auth failed Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjMifQ.sig_secret '
          'url=https://x.supabase.co/storage?token=super_secret_123&apikey=anon_secret_456';
      final sanitized = PublicationSyncException.sanitizeMessage(leakedRaw);
      expect(sanitized, isNot(contains('eyJhbGci')));
      expect(sanitized, isNot(contains('super_secret_123')));
      expect(sanitized, isNot(contains('anon_secret_456')));
      expect(sanitized, contains('[REDACTED'));

      expect(
        PublicationSyncException.fromError(
          const PostgrestException(message: 'PROFILE_REQUIRED', code: '23503'),
        ).kind,
        PublicationSyncErrorKind.profileRequired,
      );
      expect(
        PublicationSyncException.fromError(
          const PostgrestException(
            message: 'FORBIDDEN_PUBLICATION_OWNER',
            code: '42501',
          ),
        ).kind,
        PublicationSyncErrorKind.forbidden,
      );
      expect(
        PublicationSyncException.fromError(
          const PostgrestException(
            message: 'CONCURRENT_INSERT_READ_FAILED',
            code: '40001',
          ),
        ).isTransient,
        isTrue,
      );
      expect(
        PublicationSyncException.fromError(
          const StorageException('Forbidden', statusCode: '403'),
        ).kind,
        PublicationSyncErrorKind.forbidden,
      );
      expect(
        PublicationSyncException.fromError(
          const SocketException('No route to host'),
        ).isTransient,
        isTrue,
      );
      expect(
        PublicationSyncException.fromError(
          const AuthException('JWT expired', statusCode: '401'),
        ).kind,
        PublicationSyncErrorKind.unauthenticated,
      );
    });

    test('4C.3-02: Synchronizes remote profile in public.profiles before creating publication and recovers from 23503 PROFILE_REQUIRED', () async {
      final (:db, :store) = await openTestStore();
      addTearDown(() => db.close());

      final callOrder = <String>[];
      var failFirstWithProfileRequired = true;
      final fakeGateway = _FakePublicationSyncGateway(
        activeUser: oauthUser(userAUuid),
        onEnsureProfile: (p) async {
          callOrder.add('ensureProfile:${p.id}');
        },
        onSyncMutation: (req) async {
          callOrder.add('rpc:${req.mutationId}');
          if (failFirstWithProfileRequired) {
            failFirstWithProfileRequired = false;
            throw const PublicationSyncException(
              kind: PublicationSyncErrorKind.profileRequired,
              message: 'PROFILE_REQUIRED',
              sqlStateOrStatus: '23503',
            );
          }
          return PublicationMutationRpcResponse(
            outcome: PublicationRpcOutcome.applied,
            appliedServerRevision: 1,
            currentServerRevision: 1,
            serverNowUtc: DateTime.utc(2026, 6, 10, 12, 0, 5),
          );
        },
      );

      final pub = sampleLocalPub(id: pub1Uuid, ownerId: userAUuid);
      await store.save(pub);
      await store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: pub.toSyncPayloadMap(),
        localRevision: 1,
        baseServerRevision: 0,
        mutationId: mut1Uuid,
      );

      final coordinator = PublicationSyncCoordinator(
        store: store,
        gateway: fakeGateway,
      );
      final res = await coordinator.drainOutbox();

      expect(res.appliedCount, 1);
      expect(callOrder, [
        'ensureProfile:$userAUuid',
        'rpc:$mut1Uuid',
        'ensureProfile:$userAUuid',
        'rpc:$mut1Uuid',
      ]);
    });

    test('4C.3-03: Parses RPC RETURNS TABLE payload and reconciles when current_server_revision > applied_server_revision', () async {
      final parsed = PublicationMutationRpcResponse.fromRpcPayload([
        {
          'outcome': 'already_applied',
          'applied_server_revision': '2',
          'current_server_revision': 4,
          'deleted_at': null,
          'previous_photo_path': null,
          'server_now': '2026-06-10T12:10:00.000Z',
        },
      ]);
      expect(parsed.outcome, PublicationRpcOutcome.alreadyApplied);
      expect(parsed.appliedServerRevision, 2);
      expect(parsed.currentServerRevision, 4);

      final (:db, :store) = await openTestStore();
      addTearDown(() => db.close());

      final remoteLatest = sampleRemoteRecord(
        id: pub1Uuid,
        ownerId: userAUuid,
        name: 'Mochila editada en otro dispositivo (rev 4)',
        serverRevision: 4,
      );
      final fakeGateway = _FakePublicationSyncGateway(
        activeUser: oauthUser(userAUuid),
        remoteById: {pub1Uuid: remoteLatest},
        onSyncMutation: (_) async => parsed,
      );

      final pub = sampleLocalPub(
        id: pub1Uuid,
        ownerId: userAUuid,
        baseServerRevision: 1,
      );
      await store.save(pub);
      await store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: pub.toSyncPayloadMap(),
        localRevision: 1,
        baseServerRevision: 1,
        mutationId: mut1Uuid,
      );

      final coordinator = PublicationSyncCoordinator(
        store: store,
        gateway: fakeGateway,
      );
      final summary = await coordinator.drainOutbox();
      expect(summary.appliedCount, 1);

      final updatedLocal = await store.getPublicationById(pub1Uuid);
      expect(updatedLocal?.baseServerRevision, 4);
      expect(updatedLocal?.name, 'Mochila editada en otro dispositivo (rev 4)');
      expect(updatedLocal?.syncStatus, PublicationSyncStatus.synced);
    });

    test('4C.3-04: Preserves idempotency across network retries (same mutation_id & first_dispatched_at) and sends p_superseded_mutation_id', () async {
      final (:db, :store) = await openTestStore();
      addTearDown(() => db.close());

      var clockNow = DateTime.utc(2026, 6, 10, 12, 0, 0);
      var mono = Duration.zero;
      final calibrator = ServerClockCalibrator(
        store: store,
        wallClockUtc: () => clockNow,
        monotonicElapsed: () => mono,
      );

      final capturedRequests = <PublicationMutationRequest>[];
      var shouldFailNetwork = true;
      final fakeGateway = _FakePublicationSyncGateway(
        activeUser: oauthUser(userAUuid),
        onSyncMutation: (req) async {
          capturedRequests.add(req);
          if (shouldFailNetwork) {
            shouldFailNetwork = false;
            throw const SocketException('Connection reset after server commit');
          }
          return PublicationMutationRpcResponse(
            outcome: PublicationRpcOutcome.alreadyApplied,
            appliedServerRevision: 1,
            currentServerRevision: 1,
            serverNowUtc: DateTime.utc(2026, 6, 10, 12, 1, 0),
          );
        },
      );

      final pub = sampleLocalPub(id: pub1Uuid, ownerId: userAUuid);
      await store.save(pub);
      await store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: pub.toSyncPayloadMap(),
        localRevision: 1,
        baseServerRevision: 0,
        mutationId: mut1Uuid,
        nowUtc: clockNow,
      );

      final coordinator = PublicationSyncCoordinator(
        store: store,
        gateway: fakeGateway,
        clockCalibrator: calibrator,
      );

      // Intento 1: falla la red tras despachar -> retry_wait.
      final firstDrain = await coordinator.drainOutbox();
      expect(firstDrain.retryScheduledCount, 1);

      // Avanzar reloj más allá del backoff (5s) y reintentar.
      clockNow = clockNow.add(const Duration(seconds: 10));
      mono += const Duration(seconds: 10);
      final secondDrain = await coordinator.drainOutbox();
      expect(secondDrain.appliedCount, 1);

      expect(capturedRequests, hasLength(2));
      expect(capturedRequests[0].mutationId, mut1Uuid);
      expect(capturedRequests[1].mutationId, mut1Uuid);
      expect(
        capturedRequests[1].mutationIssuedAtUtc,
        capturedRequests[0].mutationIssuedAtUtc,
      );

      // Verificar p_superseded_mutation_id cuando un create incierto (rev=0) pasa a delete local.
      final pub2 = sampleLocalPub(id: pub2Uuid, ownerId: userAUuid);
      await store.save(pub2);
      final createdOutbox = await store.enqueueSyncOutbox(
        entityId: pub2Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: pub2.toSyncPayloadMap(),
        localRevision: 1,
        baseServerRevision: 0,
        mutationId: mut1Uuid,
      );
      // Simular que el create llegó a despacharse sin confirmación y luego el usuario eliminó localmente.
      final cl = await store.claimOutboxOperationCas(createdOutbox.id);
      await store.markOutboxDispatchedCas(
        outboxId: createdOutbox.id,
        claimToken: cl!.inFlightOpId!,
        dispatchedAtUtc: clockNow,
      );
      await store.recordOutboxFailureCas(
        outboxId: createdOutbox.id,
        claimToken: cl.inFlightOpId!,
        nextStatus: SyncOutboxStatus.retryWait,
        errorMessage: 'Timeout',
        nowUtc: clockNow,
      );
      await store.enqueueSyncOutbox(
        entityId: pub2Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.delete,
        payload: pub2.toSyncPayloadMap(),
        localRevision: 2,
        baseServerRevision: 0,
        mutationId: mut2Uuid,
        nowUtc: clockNow,
      );

      capturedRequests.clear();
      fakeGateway.onSyncMutation = (req) async {
        capturedRequests.add(req);
        return PublicationMutationRpcResponse(
          outcome: PublicationRpcOutcome.appliedTombstone,
          appliedServerRevision: 2,
          currentServerRevision: 2,
          deletedAtUtc: clockNow,
          serverNowUtc: clockNow,
        );
      };

      final supDrain = await coordinator.drainOutbox();
      expect(supDrain.tombstonedCount, 1);
      expect(capturedRequests.single.operation, SyncOutboxOperation.delete);
      expect(capturedRequests.single.supersededMutationId, mut1Uuid);
    });

    test('4C.3-05: Handles conflict_version with a strict maximum of 2 rebases before pausing in conflict_paused', () async {
      final (:db, :store) = await openTestStore();
      addTearDown(() => db.close());

      var serverRev = 2;
      final expectedRevsSent = <int>[];
      final fakeGateway = _FakePublicationSyncGateway(
        activeUser: oauthUser(userAUuid),
        onFetchById: (id) async => sampleRemoteRecord(
          id: id,
          ownerId: userAUuid,
          serverRevision: serverRev,
        ),
        onSyncMutation: (req) async {
          if (expectedRevsSent.isNotEmpty) {
            serverRev++; // Otro dispositivo avanzó la revisión justo antes de este intento.
          }
          expectedRevsSent.add(req.expectedServerRevision);
          return PublicationMutationRpcResponse(
            outcome: PublicationRpcOutcome.conflictVersion,
            currentServerRevision: serverRev,
            serverNowUtc: DateTime.utc(2026, 6, 10, 12, 0, serverRev),
          );
        },
      );

      final pub = sampleLocalPub(
        id: pub1Uuid,
        ownerId: userAUuid,
        baseServerRevision: 1,
      );
      await store.save(pub);
      await store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: pub.toSyncPayloadMap(),
        localRevision: 2,
        baseServerRevision: 1,
        mutationId: mut1Uuid,
      );

      final coordinator = PublicationSyncCoordinator(
        store: store,
        gateway: fakeGateway,
      );
      final summary = await coordinator.drainOutbox();

      // Exactamente 2 rebases automáticos y al 3er conflicto pasa a conflict_paused.
      expect(summary.rebasedCount, 2);
      expect(summary.conflictPausedCount, 1);
      expect(expectedRevsSent, [1, 2, 3]);

      final pausedOutbox = await store.getOutboxEntry(entityId: pub1Uuid);
      expect(pausedOutbox?.status, SyncOutboxStatus.conflictPaused);
      expect(pausedOutbox?.conflictRebaseCount, 2);
      expect(
        (await store.getPublicationById(pub1Uuid))?.syncStatus,
        PublicationSyncStatus.conflict,
      );
    });

    test('4C.3-06: Recovers interrupted in-flight operations and prevents concurrent duplicate drain execution', () async {
      final (:db, :store) = await openTestStore();
      addTearDown(() => db.close());

      final pub = sampleLocalPub(id: pub1Uuid, ownerId: userAUuid);
      await store.save(pub);
      final t0 = DateTime.utc(2026, 6, 10, 12, 0, 0);
      final entry = await store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: pub.toSyncPayloadMap(),
        localRevision: 1,
        baseServerRevision: 0,
        mutationId: mut1Uuid,
        nowUtc: t0,
      );

      // Simular cierre abrupto de app con la operación reclamada y despachada en vuelo.
      final orphanClaim = await store.claimOutboxOperationCas(
        entry.id,
        nowUtc: t0,
      );
      await store.markOutboxDispatchedCas(
        outboxId: entry.id,
        claimToken: orphanClaim!.inFlightOpId!,
        dispatchedAtUtc: t0,
      );

      var rpcCalls = 0;
      final fakeGateway = _FakePublicationSyncGateway(
        activeUser: oauthUser(userAUuid),
        onSyncMutation: (req) async {
          rpcCalls++;
          await Future<void>.delayed(const Duration(milliseconds: 25));
          expect(req.mutationId, mut1Uuid);
          expect(req.mutationIssuedAtUtc, t0);
          return PublicationMutationRpcResponse(
            outcome: PublicationRpcOutcome.alreadyApplied,
            appliedServerRevision: 1,
            currentServerRevision: 1,
            serverNowUtc: t0.add(const Duration(seconds: 5)),
          );
        },
      );

      final coordinator = PublicationSyncCoordinator(
        store: store,
        gateway: fakeGateway,
        clockCalibrator: ServerClockCalibrator(
          store: store,
          wallClockUtc: () => t0.add(const Duration(seconds: 5)),
        ),
      );

      final results = await Future.wait([
        coordinator.drainOutbox(),
        coordinator.drainOutbox(),
      ]);
      expect(rpcCalls, 1);
      expect(results.fold<int>(0, (acc, r) => acc + r.appliedCount), 1);
      expect(await store.getOutboxEntry(entityId: pub1Uuid), isNull);
    });

    test('4C.3-07: Calibrates server_now monotonically from clock_timestamp, persists offset per user, and isolates across session switches', () async {
      final (:db, :store) = await openTestStore();
      addTearDown(() => db.close());

      // Reloj local adelantado +3 horas respecto al servidor real.
      var badWallClock = DateTime.utc(2026, 6, 10, 15, 0, 0);
      var monotonic = const Duration(minutes: 10);
      final realServerNow = DateTime.utc(2026, 6, 10, 12, 0, 0);

      final calibrator = ServerClockCalibrator(
        store: store,
        wallClockUtc: () => badWallClock,
        monotonicElapsed: () => monotonic,
      );
      await calibrator.bindSessionUser(userAUuid);
      expect(calibrator.hasServerCalibration, isFalse);

      await calibrator.recordServerNow(
        userId: userAUuid,
        serverNowUtc: realServerNow,
      );
      expect(calibrator.hasLiveAnchor, isTrue);
      expect(calibrator.hasServerCalibration, isTrue);

      // Aunque el usuario manipule el reloj del sistema +10 días en caliente,
      // el ancla monotónica de sesión avanza exactamente +30s reales.
      badWallClock = DateTime.utc(2026, 6, 20, 0, 0, 0);
      monotonic += const Duration(seconds: 30);
      expect(
        calibrator.estimatedServerNowUtc(),
        DateTime.utc(2026, 6, 10, 12, 0, 30),
      );

      // En un reinicio en frío para el mismo usuario se restaura el desfase persistido.
      final restartWall = DateTime.utc(2026, 6, 10, 15, 5, 0);
      final coldCalibrator = ServerClockCalibrator(
        store: store,
        wallClockUtc: () => restartWall,
        monotonicElapsed: () => Duration.zero,
      );
      await coldCalibrator.bindSessionUser(userAUuid);
      expect(coldCalibrator.hasLiveAnchor, isFalse);
      expect(coldCalibrator.hasServerCalibration, isTrue);
      expect(
        coldCalibrator.estimatedServerNowUtc(),
        DateTime.utc(2026, 6, 10, 12, 5, 0),
      );

      // Cambiar a otra cuenta B limpia el desfase de A.
      await coldCalibrator.bindSessionUser(userBUuid);
      expect(coldCalibrator.hasServerCalibration, isFalse);
    });

    test('4C.3-08: Enforces 14d/30d retention & reconcileExpiredPublication without mutating original first_dispatched_at', () async {
      final (:db, :store) = await openTestStore();
      addTearDown(() => db.close());

      final tDispatched = DateTime.utc(2026, 5, 1, 12, 0, 0);
      // 35 días después (>14d ventana cliente y >30d retención log servidor).
      final tServerNow = tDispatched.add(const Duration(days: 35));

      final calibrator = ServerClockCalibrator(
        store: store,
        wallClockUtc: () => tServerNow,
        monotonicElapsed: () => Duration.zero,
      );
      await calibrator.recordServerNow(
        userId: userAUuid,
        serverNowUtc: tServerNow,
      );

      final pub = sampleLocalPub(
        id: pub1Uuid,
        ownerId: userAUuid,
        baseServerRevision: 1,
      );
      await store.save(pub);
      final entry = await store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: pub.toSyncPayloadMap(),
        localRevision: 2,
        baseServerRevision: 1,
        mutationId: mut1Uuid,
        nowUtc: tDispatched,
      );
      final cl = await store.claimOutboxOperationCas(
        entry.id,
        nowUtc: tDispatched,
      );
      await store.markOutboxDispatchedCas(
        outboxId: entry.id,
        claimToken: cl!.inFlightOpId!,
        dispatchedAtUtc: tDispatched,
      );
      await store.recordOutboxFailureCas(
        outboxId: entry.id,
        claimToken: cl.inFlightOpId!,
        nextStatus: SyncOutboxStatus.retryWait,
        errorMessage: 'Offline prolongado',
        nowUtc: tDispatched,
      );

      // Otro dispositivo aplicó M2 llevando el servidor a rev=4 durante los 35 días.
      final remoteAtRev4 = sampleRemoteRecord(
        id: pub1Uuid,
        ownerId: userAUuid,
        name: 'Versión remota M2 en rev 4',
        serverRevision: 4,
        lastMutationId: mut2Uuid,
      );
      var rpcSent = 0;
      final fakeGateway = _FakePublicationSyncGateway(
        activeUser: oauthUser(userAUuid),
        remoteById: {pub1Uuid: remoteAtRev4},
        onSyncMutation: (_) async {
          rpcSent++;
          return PublicationMutationRpcResponse(
            outcome: PublicationRpcOutcome.applied,
            appliedServerRevision: 5,
            currentServerRevision: 5,
            serverNowUtc: tServerNow,
          );
        },
      );

      final coordinator = PublicationSyncCoordinator(
        store: store,
        gateway: fakeGateway,
        clockCalibrator: calibrator,
      );

      // drainOutbox NO reactiva silenciosamente la operación vencida: la pasa a reconcile_required.
      final drain1 = await coordinator.drainOutbox();
      expect(drain1.reconcileRequiredCount, 1);
      expect(rpcSent, 0);

      final lockedEntry = await store.getOutboxEntry(entityId: pub1Uuid);
      expect(lockedEntry?.status, SyncOutboxStatus.reconcileRequired);
      expect(lockedEntry?.firstDispatchedAt, tDispatched); // inmutable

      // autoSafe detecta >30d + avance remoto a rev=4 -> pausa en conflicto sin sobrescribir M2.
      final autoRes = await coordinator.reconcileExpiredPublication(pub1Uuid);
      expect(autoRes.outcome, ExpiredReconciliationOutcome.pausedOnConflict);
      expect(autoRes.withinServer30DayRetention, isFalse);
      expect(autoRes.verifiedServerRevision, 4);
      expect(
        (await store.getOutboxEntry(entityId: pub1Uuid))?.firstDispatchedAt,
        tDispatched,
      );

      // Decisión explícita reissueLocalOnRemoteBase emite un NUEVO mutation_id != mut1Uuid sobre rev=4.
      final reissueRes = await coordinator.reconcileExpiredPublication(
        pub1Uuid,
        strategy: ExpiredReconciliationStrategy.reissueLocalOnRemoteBase,
      );
      expect(
        reissueRes.outcome,
        ExpiredReconciliationOutcome.reissuedWithNewMutationId,
      );
      expect(reissueRes.newMutationId, isNotNull);
      expect(reissueRes.newMutationId, isNot(mut1Uuid));

      final drainAfterReconcile = await coordinator.drainOutbox();
      expect(drainAfterReconcile.appliedCount, 1);
      expect(rpcSent, 1);
    });

    test('4C.3-09: Distinguishes >20d offline drafts (never dispatched) from >14d already-dispatched operations', () async {
      final (:db, :store) = await openTestStore();
      addTearDown(() => db.close());

      final tServerNow = DateTime.utc(2026, 6, 30, 12, 0, 0);
      final t25DaysAgo = tServerNow.subtract(const Duration(days: 25));
      final t20DaysAgo = tServerNow.subtract(const Duration(days: 20));

      final calibrator = ServerClockCalibrator(
        store: store,
        wallClockUtc: () => tServerNow,
        monotonicElapsed: () => Duration.zero,
      );
      await calibrator.recordServerNow(
        userId: userAUuid,
        serverNowUtc: tServerNow,
      );

      // Pub 1: borrador offline creado hace 25 días (first_dispatched_at == null).
      final draftPub = sampleLocalPub(
        id: pub1Uuid,
        ownerId: userAUuid,
        createdAtUtc: t25DaysAgo,
      );
      await store.save(draftPub);
      await store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: draftPub.toSyncPayloadMap(),
        localRevision: 1,
        baseServerRevision: 0,
        mutationId: mut1Uuid,
        nowUtc: t25DaysAgo,
      );

      // Pub 2: operación despachada hace 20 días sin respuesta.
      final dispatchedPub = sampleLocalPub(
        id: pub2Uuid,
        ownerId: userAUuid,
        createdAtUtc: t20DaysAgo,
      );
      await store.save(dispatchedPub);
      final dispEntry = await store.enqueueSyncOutbox(
        entityId: pub2Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: dispatchedPub.toSyncPayloadMap(),
        localRevision: 1,
        baseServerRevision: 0,
        mutationId: mut2Uuid,
        nowUtc: t20DaysAgo,
      );
      final cl = await store.claimOutboxOperationCas(
        dispEntry.id,
        nowUtc: t20DaysAgo,
      );
      await store.markOutboxDispatchedCas(
        outboxId: dispEntry.id,
        claimToken: cl!.inFlightOpId!,
        dispatchedAtUtc: t20DaysAgo,
      );
      await store.recordOutboxFailureCas(
        outboxId: dispEntry.id,
        claimToken: cl.inFlightOpId!,
        nextStatus: SyncOutboxStatus.retryWait,
        errorMessage: 'Timeout',
        nowUtc: t20DaysAgo,
      );

      final fakeGateway = _FakePublicationSyncGateway(
        activeUser: oauthUser(userAUuid),
        onSyncMutation: (req) async => PublicationMutationRpcResponse(
          outcome: PublicationRpcOutcome.applied,
          appliedServerRevision: 1,
          currentServerRevision: 1,
          serverNowUtc: tServerNow,
        ),
      );

      final coordinator = PublicationSyncCoordinator(
        store: store,
        gateway: fakeGateway,
        clockCalibrator: calibrator,
      );
      final summary = await coordinator.drainOutbox();

      // El borrador offline de 25d NO expira y se aplica; la despachada de 20d pasa a reconcile_required.
      expect(summary.appliedCount, 1);
      expect(summary.reconcileRequiredCount, 1);
      expect(
        (await store.getPublicationById(pub1Uuid))?.syncStatus,
        PublicationSyncStatus.synced,
      );
      expect(
        (await store.getPublicationById(pub2Uuid))?.syncStatus,
        PublicationSyncStatus.reconcileRequired,
      );
    });

    test(
      '4C.3-10: Executes incremental pull with exact 60-second safety overlap',
      () async {
        final (:db, :store) = await openTestStore();
        addTearDown(() => db.close());

        final initialCursor = DateTime.utc(2026, 6, 10, 12, 10, 0);
        await store.saveUserSyncCursor(userAUuid, initialCursor);

        DateTime? capturedSinceUtc;
        final newerUpdated = DateTime.utc(2026, 6, 10, 12, 12, 0);
        final fakeGateway = _FakePublicationSyncGateway(
          activeUser: oauthUser(userAUuid),
          onIncrementalPage: (sinceUtc, limit, offset) async {
            capturedSinceUtc = sinceUtc;
            return [
              sampleRemoteRecord(
                id: pub1Uuid,
                ownerId: userBUuid,
                updatedAtUtc: newerUpdated,
                serverRevision: 2,
              ),
            ];
          },
        );

        final coordinator = PublicationSyncCoordinator(
          store: store,
          gateway: fakeGateway,
        );
        final res = await coordinator.pullIncrementalChanges();

        expect(capturedSinceUtc, DateTime.utc(2026, 6, 10, 12, 9, 0));
        expect(res.usedOverlapStartUtc, DateTime.utc(2026, 6, 10, 12, 9, 0));
        expect(res.appliedCount, 1);
        expect(await store.getUserSyncCursor(userAUuid), newerUpdated);
      },
    );

    test(
      '4C.3-11: Paginates incremental pull in pages of exactly 50 records',
      () async {
        final (:db, :store) = await openTestStore();
        addTearDown(() => db.close());

        final allRecords = List.generate(125, (idx) {
          final hex = (idx + 1).toRadixString(16).padLeft(12, '0');
          return sampleRemoteRecord(
            id: 'aaaaaaaa-bbbb-4ccc-8ddd-$hex',
            ownerId: userBUuid,
            name: 'Item #$idx',
            updatedAtUtc: DateTime.utc(
              2026,
              6,
              10,
              12,
            ).add(Duration(seconds: idx)),
          );
        });

        final pageCalls = <({int limit, int offset})>[];
        final fakeGateway = _FakePublicationSyncGateway(
          activeUser: oauthUser(userAUuid),
          onIncrementalPage: (_, limit, offset) async {
            pageCalls.add((limit: limit, offset: offset));
            if (offset >= allRecords.length) return const [];
            final end = (offset + limit < allRecords.length)
                ? offset + limit
                : allRecords.length;
            return allRecords.sublist(offset, end);
          },
        );

        final coordinator = PublicationSyncCoordinator(
          store: store,
          gateway: fakeGateway,
        );
        final summary = await coordinator.pullIncrementalChanges();

        expect(pageCalls, [
          (limit: 50, offset: 0),
          (limit: 50, offset: 50),
          (limit: 50, offset: 100),
        ]);
        expect(summary.pagesFetched, 3);
        expect(summary.recordsFetched, 125);
        expect(summary.appliedCount, 125);
        expect(await store.list(), hasLength(125));
      },
    );

    test('4C.3-12: Isolates incremental pull cursors and outbox draining across different user accounts', () async {
      final (:db, :store) = await openTestStore();
      addTearDown(() => db.close());

      final cursorA = DateTime.utc(2026, 6, 10, 10, 0, 0);
      final cursorB = DateTime.utc(2026, 6, 12, 18, 30, 0);

      // Operación en outbox perteneciente a Usuario A.
      final pubA = sampleLocalPub(id: pub1Uuid, ownerId: userAUuid);
      await store.save(pubA);
      await store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: pubA.toSyncPayloadMap(),
        localRevision: 1,
        baseServerRevision: 0,
      );

      final fakeGateway = _FakePublicationSyncGateway(
        activeUser: oauthUser(userAUuid),
        onIncrementalPage: (_, _, _) async => [
          sampleRemoteRecord(
            id: pub2Uuid,
            ownerId: userBUuid,
            updatedAtUtc: cursorA,
          ),
        ],
      );
      final coordinator = PublicationSyncCoordinator(
        store: store,
        gateway: fakeGateway,
      );

      await coordinator.pullIncrementalChanges();
      expect(await store.getUserSyncCursor(userAUuid), cursorA);
      expect(await store.getUserSyncCursor(userBUuid), isNull);

      // Cambiar sesión a Usuario B: cursor inicial es null y NO reclama el outbox de Usuario A.
      DateTime? userBFirstSince;
      fakeGateway.activeUser = oauthUser(userBUuid, name: 'Luis OAuth');
      fakeGateway.onIncrementalPage = (since, _, _) async {
        userBFirstSince = since;
        return [
          sampleRemoteRecord(
            id: pub3Uuid,
            ownerId: userAUuid,
            updatedAtUtc: cursorB,
          ),
        ];
      };

      final bDrain = await coordinator.drainOutbox();
      expect(bDrain.appliedCount, 0);
      expect(await store.getOutboxEntry(entityId: pub1Uuid), isNotNull);

      await coordinator.pullIncrementalChanges();
      expect(userBFirstSince, isNull);
      expect(await store.getUserSyncCursor(userBUuid), cursorB);
      expect(await store.getUserSyncCursor(userAUuid), cursorA);
    });

    test('4C.3-13: Protects pending local mutations, conflicted items, and dev-* items during pull', () async {
      final (:db, :store) = await openTestStore();
      addTearDown(() => db.close());

      // 1. Publicación local con cambio pendiente en sync_outbox.
      final localDirty = sampleLocalPub(
        id: pub1Uuid,
        ownerId: userAUuid,
        name: 'Edición local sin sincronizar',
        syncStatus: PublicationSyncStatus.pending,
        localRevision: 2,
        baseServerRevision: 1,
      );
      await store.save(localDirty);
      await store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: localDirty.toSyncPayloadMap(),
        localRevision: 2,
        baseServerRevision: 1,
      );

      // 2. Publicación local pausada en conflicto.
      final localConflict = sampleLocalPub(
        id: pub2Uuid,
        ownerId: userAUuid,
        name: 'Versión local en conflicto',
        syncStatus: PublicationSyncStatus.conflict,
        localRevision: 3,
        baseServerRevision: 2,
      );
      await store.save(localConflict);

      // 3. Publicación limpia sincronizada (sí debe actualizarse).
      final localClean = sampleLocalPub(
        id: pub3Uuid,
        ownerId: userBUuid,
        name: 'Versión antigua limpia',
        syncStatus: PublicationSyncStatus.synced,
        localRevision: 1,
        baseServerRevision: 1,
      );
      await store.save(localClean);

      final fakeGateway = _FakePublicationSyncGateway(
        activeUser: oauthUser(userAUuid),
        onIncrementalPage: (_, _, _) async => [
          sampleRemoteRecord(
            id: pub1Uuid,
            ownerId: userAUuid,
            name: 'Servidor intenta pisar dirty',
            serverRevision: 5,
          ),
          sampleRemoteRecord(
            id: pub2Uuid,
            ownerId: userAUuid,
            name: 'Servidor intenta pisar conflict',
            serverRevision: 5,
          ),
          sampleRemoteRecord(
            id: pub3Uuid,
            ownerId: userBUuid,
            name: 'Versión nueva limpia rev 2',
            serverRevision: 2,
          ),
        ],
      );

      final coordinator = PublicationSyncCoordinator(
        store: store,
        gateway: fakeGateway,
      );
      final res = await coordinator.pullIncrementalChanges();

      expect(res.appliedCount, 1);
      expect(res.skippedProtectedCount, 2);
      expect(
        (await store.getPublicationById(pub1Uuid))?.name,
        'Edición local sin sincronizar',
      );
      expect(
        (await store.getPublicationById(pub2Uuid))?.name,
        'Versión local en conflicto',
      );
      expect(
        (await store.getPublicationById(pub3Uuid))?.name,
        'Versión nueva limpia rev 2',
      );
    });

    test('4C.3-14: Runs full summary reconciliation (200/page, initial, appResumed, and every 15m) reconciling missing and purged items while protecting local pending/dev-*', () async {
      final (:db, :store) = await openTestStore();
      addTearDown(() => db.close());

      var nowUtc = DateTime.utc(2026, 6, 15, 10, 0, 0);
      var mono = Duration.zero;
      final calibrator = ServerClockCalibrator(
        store: store,
        wallClockUtc: () => nowUtc,
        monotonicElapsed: () => mono,
      );
      await calibrator.recordServerNow(userId: userAUuid, serverNowUtc: nowUtc);

      // Publicación sincronizada cuyo autor eliminó su cuenta en auth.users (ya no está en servidor).
      const vanishedUuid = 'cccccccc-dddd-4eee-8fff-000000000999';
      await store.save(
        sampleLocalPub(
          id: vanishedUuid,
          ownerId: userBUuid,
          name: 'Publicación de cuenta eliminada',
          syncStatus: PublicationSyncStatus.synced,
          baseServerRevision: 1,
        ),
      );
      // Publicación de perfil local_dev que NUNCA debe purgarse.
      await store.save(
        LostFoundItem(
          id: 'local-dev-item-1',
          ownerId: 'dev-ana',
          kind: PublicationKind.lost,
          name: 'Solo local dev',
          description: 'No tocar',
          category: 'Otros',
          location: 'Local',
          eventDate: nowUtc,
          createdAt: nowUtc,
          status: PublicationStatus.pending,
        ),
      );

      // 205 resúmenes remotos -> 2 páginas (200 + 5).
      final summaries = List.generate(205, (i) {
        final hex = (i + 1).toRadixString(16).padLeft(12, '0');
        return RemotePublicationSummary(
          id: 'bbbbbbbb-cccc-4ddd-8eee-$hex',
          ownerId: userBUuid,
          updatedAtUtc: nowUtc,
          serverRevision: 1,
        );
      });

      final fakeGateway = _FakePublicationSyncGateway(
        activeUser: oauthUser(userAUuid),
        onSummaryPage: (limit, offset) async {
          if (offset >= summaries.length) return const [];
          final end = (offset + limit < summaries.length)
              ? offset + limit
              : summaries.length;
          return summaries.sublist(offset, end);
        },
        onFetchByIds: (ids) async => ids
            .map(
              (id) => sampleRemoteRecord(
                id: id,
                ownerId: userBUuid,
                name: 'Hidratado $id',
                updatedAtUtc: nowUtc,
              ),
            )
            .toList(),
      );

      final coordinator = PublicationSyncCoordinator(
        store: store,
        gateway: fakeGateway,
        clockCalibrator: calibrator,
      );

      // 1. Ejecución inicial obligatoria (2 páginas de resumen: 200 + 5).
      final initialRes = await coordinator.runFullSummaryReconciliation(
        trigger: SyncTrigger.periodic,
      );
      expect(initialRes.executed, isTrue);
      expect(initialRes.summaryPagesFetched, 2);
      expect(initialRes.missingOrOutdatedApplied, 205);
      expect(initialRes.tombstonedOrPurgedApplied, 1);
      expect(await store.getPublicationById(vanishedUuid), isNull);
      expect(await store.getPublicationById('local-dev-item-1'), isNotNull);

      // 2. A los 5 minutos (<15m) en modo periódico NO vuelve a ejecutarse.
      nowUtc = nowUtc.add(const Duration(minutes: 5));
      mono += const Duration(minutes: 5);
      final skipRes = await coordinator.runFullSummaryReconciliation(
        trigger: SyncTrigger.periodic,
      );
      expect(skipRes.executed, isFalse);

      // 3. Al reanudar la aplicación (appResumed) SÍ se ejecuta inmediatamente.
      final resumeRes = await coordinator.runFullSummaryReconciliation(
        trigger: SyncTrigger.appResumed,
      );
      expect(resumeRes.executed, isTrue);

      // 4. Transcurridos 15 minutos desde la última ejecución, periodic vuelve a ejecutarse.
      nowUtc = nowUtc.add(const Duration(minutes: 15));
      mono += const Duration(minutes: 15);
      final periodicRes = await coordinator.runFullSummaryReconciliation(
        trigger: SyncTrigger.periodic,
      );
      expect(periodicRes.executed, isTrue);
    });

    test('4C.3-15: Cleans up Storage strictly AFTER remote confirmation (0 deletes on conflict_version; cleans after replacement and tombstone)', () async {
      final (:db, :store) = await openTestStore();
      addTearDown(() => db.close());

      final photoA = '$userAUuid/$pub1Uuid/foto_a.jpg';
      final photoB = '$userAUuid/$pub1Uuid/foto_b.webp';
      final deletedStorageObjects = <String>[];

      var nextOutcome = PublicationRpcOutcome.conflictVersion;
      String? nextPrevPhoto;

      final fakeGateway = _FakePublicationSyncGateway(
        activeUser: oauthUser(userAUuid),
        remoteById: {
          pub1Uuid: sampleRemoteRecord(
            id: pub1Uuid,
            ownerId: userAUuid,
            serverRevision: 2,
            photoPath: photoA,
          ),
        },
        onSyncMutation: (_) async => PublicationMutationRpcResponse(
          outcome: nextOutcome,
          appliedServerRevision:
              nextOutcome == PublicationRpcOutcome.conflictVersion ? null : 3,
          currentServerRevision:
              nextOutcome == PublicationRpcOutcome.conflictVersion ? 2 : 3,
          deletedAtUtc: nextOutcome == PublicationRpcOutcome.appliedTombstone
              ? DateTime.utc(2026, 6, 10, 13)
              : null,
          previousPhotoPath: nextPrevPhoto,
          serverNowUtc: DateTime.utc(2026, 6, 10, 13),
        ),
        onDeleteStorage: (_, objectPath) async {
          deletedStorageObjects.add(objectPath);
          return StorageDeleteOutcome.deleted;
        },
      );

      final pub = sampleLocalPub(
        id: pub1Uuid,
        ownerId: userAUuid,
        remotePhotoPath: photoA,
        baseServerRevision: 1,
      );
      await store.save(pub);

      // Paso 1: intento de delete falla con conflict_version -> 0 borrados en Storage.
      await store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.delete,
        payload: pub.toSyncPayloadMap(),
        localRevision: 2,
        baseServerRevision: 1,
      );

      final coordinator = PublicationSyncCoordinator(
        store: store,
        gateway: fakeGateway,
      );

      // En la 1a iteración conflict_version hace rebase #1; hacemos maxOperations=1 para inspeccionar tras el conflicto.
      await coordinator.drainOutbox(maxOperations: 1);
      await coordinator.drainStorageCleanupQueue();
      expect(await store.listStorageCleanupTasks(), isEmpty);
      expect(deletedStorageObjects, isEmpty);

      // Paso 2: reemplazo de foto_A -> foto_B confirmado con applied -> limpia foto_A y conserva foto_B.
      final pubWithB = pub.copyWith(
        remotePhotoPath: photoB,
        localRevision: 3,
        baseServerRevision: 2,
      );
      await store.save(pubWithB);
      await store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: pubWithB.toSyncPayloadMap(),
        localRevision: 3,
        baseServerRevision: 2,
      );
      nextOutcome = PublicationRpcOutcome.applied;
      nextPrevPhoto = photoA;

      await coordinator.drainOutbox();
      final cleanupReplace = await coordinator.drainStorageCleanupQueue();
      expect(cleanupReplace.completedCount, 1);
      expect(deletedStorageObjects, [photoA]);

      // Si alguien encolara por accidente foto_B mientras sigue activa en pub1, se difiere sin borrarla.
      await store.enqueueStorageCleanup(
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        publicationId: pub1Uuid,
        objectPath: photoB,
        reason: StorageCleanupReason.photoRemoved,
      );
      final deferredRes = await coordinator.drainStorageCleanupQueue();
      expect(deferredRes.deferredActiveReferenceCount, 1);
      expect(deletedStorageObjects, [photoA]);

      // Paso 3: tombstone confirmado para pub1 -> libera referencia activa y borra foto_B.
      await store.enqueueSyncOutbox(
        entityId: pub1Uuid,
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.delete,
        payload: pubWithB.toSyncPayloadMap(),
        localRevision: 4,
        baseServerRevision: 3,
      );
      nextOutcome = PublicationRpcOutcome.appliedTombstone;
      nextPrevPhoto = photoB;

      await coordinator.drainOutbox();
      // Avanzar reloj >30s para superar el diferimiento previo de foto_B.
      final coordinatorLater = PublicationSyncCoordinator(
        store: store,
        gateway: fakeGateway,
        clockCalibrator: ServerClockCalibrator(
          store: store,
          wallClockUtc: () => DateTime.utc(2026, 6, 10, 13, 5, 0),
        ),
      );
      final cleanupTomb = await coordinatorLater.drainStorageCleanupQueue();
      expect(cleanupTomb.completedCount, 1);
      expect(deletedStorageObjects, [photoA, photoB]);
      expect(await store.listStorageCleanupTasks(), isEmpty);
    });

    test('4C.3-16: Recovers interrupted storage_cleanup_queue tasks, retries after transient failure, and treats 404 alreadyMissing as completed', () async {
      final (:db, :store) = await openTestStore();
      addTearDown(() => db.close());

      var nowUtc = DateTime.utc(2026, 6, 20, 9, 0, 0);
      var mono = Duration.zero;
      final calibrator = ServerClockCalibrator(
        store: store,
        wallClockUtc: () => nowUtc,
        monotonicElapsed: () => mono,
      );
      await calibrator.recordServerNow(userId: userAUuid, serverNowUtc: nowUtc);

      final objectPath = '$userAUuid/$pub1Uuid/orphan_photo.jpg';
      final task = await store.enqueueStorageCleanup(
        ownerId: userAUuid,
        ownerAuthSource: 'google_oauth',
        publicationId: pub1Uuid,
        objectPath: objectPath,
        reason: StorageCleanupReason.tombstone,
        nowUtc: nowUtc,
      );
      // Simular tarea interrumpida en estado in_flight antes de reiniciar el coordinador.
      await store.claimNextReadyStorageCleanupTaskCas(
        ownerId: userAUuid,
        nowUtc: nowUtc,
      );
      expect(
        (await store.getStorageCleanupTaskById(task.id))?.status,
        StorageCleanupStatus.inFlight,
      );

      // También verificar que objetos de otro propietario (userB) jamás son tocados por userA.
      final foreignObject = '$userBUuid/$pub2Uuid/foreign.jpg';
      await store.enqueueStorageCleanup(
        ownerId: userBUuid,
        ownerAuthSource: 'google_oauth',
        publicationId: pub2Uuid,
        objectPath: foreignObject,
        reason: StorageCleanupReason.tombstone,
        nowUtc: nowUtc,
      );

      var failNetworkOnce = true;
      final attemptedDeletes = <String>[];
      final fakeGateway = _FakePublicationSyncGateway(
        activeUser: oauthUser(userAUuid),
        onDeleteStorage: (_, path) async {
          attemptedDeletes.add(path);
          if (failNetworkOnce) {
            failNetworkOnce = false;
            throw TimeoutException('Storage timeout');
          }
          // En el reintento, el objeto ya había sido eliminado (404 -> alreadyMissing).
          return StorageDeleteOutcome.alreadyMissing;
        },
      );

      final coordinator = PublicationSyncCoordinator(
        store: store,
        gateway: fakeGateway,
        clockCalibrator: calibrator,
      );

      // 1er drenaje: recupera in_flight -> intenta borrar -> falla por red -> retry_wait.
      final firstDrain = await coordinator.drainStorageCleanupQueue();
      expect(firstDrain.retryScheduledCount, 1);
      expect(attemptedDeletes, [objectPath]);

      // Avanzar reloj más allá del backoff (5s) -> 2do drenaje recibe 404 alreadyMissing -> completado.
      nowUtc = nowUtc.add(const Duration(seconds: 10));
      mono += const Duration(seconds: 10);
      final secondDrain = await coordinator.drainStorageCleanupQueue();
      expect(secondDrain.completedCount, 1);
      expect(await store.getStorageCleanupTaskById(task.id), isNull);

      // El objeto de userB permanece intacto sin ninguna llamada de borrado desde la sesión de userA.
      expect(attemptedDeletes, [objectPath, objectPath]);
      expect(await store.listStorageCleanupTasks(), hasLength(1));
    });
  });
}

final class _FakePublicationSyncGateway implements PublicationSyncGateway {
  _FakePublicationSyncGateway({
    this.activeUser,
    Map<String, RemotePublicationRecord>? remoteById,
    this.onEnsureProfile,
    this.onSyncMutation,
    this.onFetchById,
    this.onFetchByIds,
    this.onIncrementalPage,
    this.onSummaryPage,
    this.onDeleteStorage,
  }) : remoteById = remoteById ?? <String, RemotePublicationRecord>{};

  UserProfile? activeUser;
  final Map<String, RemotePublicationRecord> remoteById;
  Future<void> Function(UserProfile profile)? onEnsureProfile;
  Future<PublicationMutationRpcResponse> Function(
    PublicationMutationRequest request,
  )?
  onSyncMutation;
  Future<RemotePublicationRecord?> Function(String id)? onFetchById;
  Future<List<RemotePublicationRecord>> Function(List<String> ids)?
  onFetchByIds;
  Future<List<RemotePublicationRecord>> Function(
    DateTime? sinceUtc,
    int limit,
    int offset,
  )?
  onIncrementalPage;
  Future<List<RemotePublicationSummary>> Function(int limit, int offset)?
  onSummaryPage;
  Future<StorageDeleteOutcome> Function(String bucketId, String objectPath)?
  onDeleteStorage;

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
    if (onEnsureProfile != null) {
      await onEnsureProfile!(profile);
    }
  }

  @override
  Future<PublicationMutationRpcResponse> syncPublicationMutation(
    PublicationMutationRequest request,
  ) async {
    if (onSyncMutation != null) {
      return onSyncMutation!(request);
    }
    return PublicationMutationRpcResponse(
      outcome: PublicationRpcOutcome.applied,
      appliedServerRevision: 1,
      currentServerRevision: 1,
      serverNowUtc: DateTime.utc(2026, 6, 10, 12),
    );
  }

  @override
  Future<RemotePublicationRecord?> fetchPublicationById(
    String publicationId,
  ) async {
    if (onFetchById != null) {
      return onFetchById!(publicationId);
    }
    return remoteById[publicationId.trim().toLowerCase()];
  }

  @override
  Future<List<RemotePublicationRecord>> fetchPublicationsByIds(
    List<String> publicationIds,
  ) async {
    if (onFetchByIds != null) {
      return onFetchByIds!(publicationIds);
    }
    return publicationIds
        .map((id) => remoteById[id.trim().toLowerCase()])
        .whereType<RemotePublicationRecord>()
        .toList();
  }

  @override
  Future<List<RemotePublicationRecord>> fetchIncrementalPublicationsPage({
    DateTime? updatedAtOnOrAfterUtc,
    required int limit,
    required int offset,
  }) async {
    if (onIncrementalPage != null) {
      return onIncrementalPage!(updatedAtOnOrAfterUtc, limit, offset);
    }
    return const [];
  }

  @override
  Future<List<RemotePublicationSummary>> fetchPublicationSummariesPage({
    required int limit,
    required int offset,
  }) async {
    if (onSummaryPage != null) {
      return onSummaryPage!(limit, offset);
    }
    return const [];
  }

  @override
  Future<StorageDeleteOutcome> deleteStorageObject({
    required String bucketId,
    required String objectPath,
  }) async {
    if (onDeleteStorage != null) {
      return onDeleteStorage!(bucketId, objectPath);
    }
    return StorageDeleteOutcome.deleted;
  }

  @override
  Future<StorageUploadOutcome> uploadStoragePhoto({
    required String bucketId,
    required String objectPath,
    required Uint8List bytes,
    required String contentType,
  }) async => StorageUploadOutcome.uploaded;

  @override
  Future<SignedPhotoUrlResult> createSignedPhotoUrl({
    required String bucketId,
    required String objectPath,
    int expiresInSeconds = 300,
  }) async => SignedPhotoUrlResult(
    signedUrl: 'https://example.invalid/signed/$objectPath',
    expiresAtUtc: DateTime.now().toUtc().add(
      Duration(seconds: expiresInSeconds),
    ),
  );

  @override
  Future<Uint8List> downloadStoragePhoto({
    required String bucketId,
    required String objectPath,
  }) async => Uint8List.fromList(const [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]);
}
