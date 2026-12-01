import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:equatable/equatable.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import 'lost_found_domain.dart';
import 'lost_found_store.dart';

/// Límite máximo de rebases automáticos permitidos ante `conflict_version`.
const int kMaxConflictRebases = 2;

/// Ventana cooperativa del cliente para reintentar una mutación ya despachada.
const Duration kCooperativeRetryWindow = Duration(days: 14);

/// Ventana de retención histórica garantizada en `public.publication_mutation_log`.
const Duration kServerMutationRetentionWindow = Duration(days: 30);

/// Solapamiento de seguridad aplicado al cursor de pull incremental.
const Duration kIncrementalPullOverlap = Duration(seconds: 60);

/// Tamaño de página para pull incremental de publicaciones completas.
const int kIncrementalPullPageSize = 50;

/// Tamaño de página para consulta de resumen `(id, updated_at, server_revision)`.
const int kSummaryPageSize = 200;

/// Intervalo periódico para ejecutar reconciliación por resumen completo.
const Duration kPeriodicFullSummaryInterval = Duration(minutes: 15);

/// Límite máximo de intentos antes de marcar permanente una tarea de limpieza repetidamente fallida.
const int kMaxStorageCleanupAttempts = 8;

enum SyncTrigger { initial, manual, appResumed, periodic }

enum PublicationRpcOutcome {
  applied('applied'),
  alreadyApplied('already_applied'),
  appliedTombstone('applied_tombstone'),
  alreadyDeleted('already_deleted'),
  conflictVersion('conflict_version'),
  conflictDeleted('conflict_deleted'),
  conflictMissing('conflict_missing'),
  clockSkewRejected('clock_skew_rejected'),
  expiredMutation('expired_mutation');

  const PublicationRpcOutcome(this.wireValue);
  final String wireValue;

  static PublicationRpcOutcome fromWireValue(String raw) {
    final trimmed = raw.trim();
    for (final value in PublicationRpcOutcome.values) {
      if (value.wireValue == trimmed) return value;
    }
    throw PublicationSyncException(
      kind: PublicationSyncErrorKind.unknownPermanent,
      message: 'Resultado desconocido en sync_publication_mutation: $trimmed',
    );
  }
}

enum StorageDeleteOutcome { deleted, alreadyMissing }

enum StorageUploadOutcome { uploaded, alreadyExists }

class SignedPhotoUrlResult extends Equatable {
  const SignedPhotoUrlResult({
    required this.signedUrl,
    required this.expiresAtUtc,
  });

  final String signedUrl;
  final DateTime expiresAtUtc;

  bool isValidAt(
    DateTime nowUtc, {
    Duration refreshMargin = const Duration(seconds: 45),
  }) {
    return expiresAtUtc.toUtc().isAfter(nowUtc.toUtc().add(refreshMargin));
  }

  @override
  List<Object?> get props => [signedUrl, expiresAtUtc.toUtc()];
}

enum PublicationSyncErrorKind {
  unauthenticated,
  profileRequired,
  forbidden,
  invalidPayload,
  transientNetwork,
  unknownPermanent,
}

enum ExpiredReconciliationStrategy {
  /// Cierra automáticamente si la mutación ya se aplicó en el servidor o si no
  /// hubo mutaciones remotas concurrentes; ante un `M2` intermedio o tombstone
  /// incompatible, pausa en `conflict_paused` sin sobrescribir silenciosamente.
  autoSafe,

  /// Descarta la mutación local vencida y adopta el estado actual del servidor.
  adoptServerState,

  /// Reancla explícitamente la intención local sobre la `server_revision` actual
  /// verificada del servidor emitiendo un `mutation_id` completamente nuevo.
  reissueLocalOnRemoteBase,
}

enum ExpiredReconciliationOutcome {
  alreadyAppliedOnServer,
  adoptedServerState,
  reissuedWithNewMutationId,
  pausedOnConflict,
}

class PublicationSyncException implements Exception {
  const PublicationSyncException({
    required this.kind,
    required this.message,
    this.sqlStateOrStatus,
  });

  final PublicationSyncErrorKind kind;
  final String message;
  final String? sqlStateOrStatus;

  bool get isTransient => kind == PublicationSyncErrorKind.transientNetwork;

  /// Sanitiza cualquier cadena de error para evitar filtrar JWTs, claves o URLs firmadas.
  static String sanitizeMessage(String raw) {
    var cleaned = raw
        .replaceAll(
          RegExp(r'eyJ[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+'),
          '[REDACTED_JWT]',
        )
        .replaceAll(
          RegExp(r'Bearer\s+[A-Za-z0-9._~+/-]+=*', caseSensitive: false),
          'Bearer [REDACTED]',
        )
        .replaceAll(
          RegExp(r'token=[^&\s]+', caseSensitive: false),
          'token=[REDACTED]',
        )
        .replaceAll(
          RegExp(r'apikey=[^&\s]+', caseSensitive: false),
          'apikey=[REDACTED]',
        )
        .replaceAll(
          RegExp(r'X-Amz-Signature=[^&\s]+', caseSensitive: false),
          'X-Amz-Signature=[REDACTED]',
        )
        .replaceAll(
          RegExp(r'Signature=[^&\s]+', caseSensitive: false),
          'Signature=[REDACTED]',
        );
    if (cleaned.length > 280) {
      cleaned = '${cleaned.substring(0, 280)}...';
    }
    return cleaned;
  }

  factory PublicationSyncException.fromError(Object error) {
    if (error is PublicationSyncException) return error;

    if (error is SocketException || error is TimeoutException) {
      return PublicationSyncException(
        kind: PublicationSyncErrorKind.transientNetwork,
        message: sanitizeMessage(
          'Error de red transitorio (${error.runtimeType}).',
        ),
      );
    }

    if (error is AuthException) {
      final status = error.statusCode;
      final isNetwork =
          status == null &&
          (error.message.toLowerCase().contains('socket') ||
              error.message.toLowerCase().contains('network') ||
              error.message.toLowerCase().contains('timed out'));
      return PublicationSyncException(
        kind: isNetwork
            ? PublicationSyncErrorKind.transientNetwork
            : PublicationSyncErrorKind.unauthenticated,
        message: sanitizeMessage(error.message),
        sqlStateOrStatus: status,
      );
    }

    if (error is PostgrestException) {
      final code = (error.code ?? '').trim();
      final msg = sanitizeMessage(error.message);
      if (code == '23503' || msg.contains('PROFILE_REQUIRED')) {
        return PublicationSyncException(
          kind: PublicationSyncErrorKind.profileRequired,
          message: msg,
          sqlStateOrStatus: code,
        );
      }
      if (code == '28000' || msg.contains('UNAUTHENTICATED')) {
        return PublicationSyncException(
          kind: PublicationSyncErrorKind.unauthenticated,
          message: msg,
          sqlStateOrStatus: code,
        );
      }
      if (code == '42501' || msg.contains('FORBIDDEN_PUBLICATION_OWNER')) {
        return PublicationSyncException(
          kind: PublicationSyncErrorKind.forbidden,
          message: msg,
          sqlStateOrStatus: code,
        );
      }
      if (code == '22023' ||
          code.startsWith('22') ||
          code == '23514' ||
          msg.contains('INVALID_') ||
          msg.contains('MUTATION_ID_REUSED_ACROSS_ENTITIES')) {
        return PublicationSyncException(
          kind: PublicationSyncErrorKind.invalidPayload,
          message: msg,
          sqlStateOrStatus: code,
        );
      }
      if (code == '40001' ||
          code == '40P01' ||
          code.startsWith('08') ||
          code == '53300' ||
          code == '57014' ||
          code == 'PGRST000' ||
          code == '502' ||
          code == '503' ||
          code == '504' ||
          code == '429') {
        return PublicationSyncException(
          kind: PublicationSyncErrorKind.transientNetwork,
          message: msg,
          sqlStateOrStatus: code,
        );
      }
      return PublicationSyncException(
        kind: PublicationSyncErrorKind.unknownPermanent,
        message: msg,
        sqlStateOrStatus: code,
      );
    }

    if (error is StorageException) {
      final status = (error.statusCode ?? '').trim();
      final msg = sanitizeMessage(error.message);
      if (status == '401') {
        return PublicationSyncException(
          kind: PublicationSyncErrorKind.unauthenticated,
          message: msg,
          sqlStateOrStatus: status,
        );
      }
      if (status == '403') {
        return PublicationSyncException(
          kind: PublicationSyncErrorKind.forbidden,
          message: msg,
          sqlStateOrStatus: status,
        );
      }
      if (status == '404' || msg.toLowerCase().contains('not found')) {
        return PublicationSyncException(
          kind: PublicationSyncErrorKind.invalidPayload,
          message: msg,
          sqlStateOrStatus: '404',
        );
      }
      if (status == '413' || status == '415' || status == '400') {
        return PublicationSyncException(
          kind: PublicationSyncErrorKind.invalidPayload,
          message: msg,
          sqlStateOrStatus: status,
        );
      }
      if (status.isEmpty ||
          status == '408' ||
          status == '429' ||
          status.startsWith('5')) {
        return PublicationSyncException(
          kind: PublicationSyncErrorKind.transientNetwork,
          message: msg,
          sqlStateOrStatus: status,
        );
      }
      return PublicationSyncException(
        kind: PublicationSyncErrorKind.unknownPermanent,
        message: msg,
        sqlStateOrStatus: status,
      );
    }

    final text = sanitizeMessage(error.toString());
    final lower = text.toLowerCase();
    if (lower.contains('socketexception') ||
        lower.contains('timed out') ||
        lower.contains('network') ||
        lower.contains('connection closed')) {
      return PublicationSyncException(
        kind: PublicationSyncErrorKind.transientNetwork,
        message: text,
      );
    }
    return PublicationSyncException(
      kind: PublicationSyncErrorKind.unknownPermanent,
      message: text,
    );
  }

  @override
  String toString() =>
      'PublicationSyncException(${kind.name}, code=${sqlStateOrStatus ?? "-"}): $message';
}

class PublicationMutationRequest extends Equatable {
  PublicationMutationRequest({
    required this.id,
    required this.ownerId,
    required this.operation,
    required this.expectedServerRevision,
    required this.mutationId,
    required this.mutationIssuedAtUtc,
    this.supersededMutationId,
    this.ownerName,
    this.kind,
    this.name,
    this.description,
    this.category,
    this.location,
    this.eventDateUtc,
    this.resolvedAtUtc,
    this.status,
    this.photoPath,
  }) {
    ensureRemoteEligibleOwnerId(ownerId);
    if (!isValidUuid(id)) {
      throw ArgumentError.value(id, 'id', 'p_id debe ser un UUID válido.');
    }
    if (!isValidUuid(mutationId)) {
      throw ArgumentError.value(
        mutationId,
        'mutationId',
        'p_mutation_id debe ser un UUID válido.',
      );
    }
    if (expectedServerRevision < 0) {
      throw ArgumentError.value(
        expectedServerRevision,
        'expectedServerRevision',
        'p_expected_server_revision debe ser >= 0.',
      );
    }
    if (supersededMutationId != null && !isValidUuid(supersededMutationId)) {
      throw ArgumentError.value(
        supersededMutationId,
        'supersededMutationId',
        'p_superseded_mutation_id debe ser un UUID válido.',
      );
    }
    if (photoPath != null &&
        !isValidCanonicalStoragePhotoPath(
          photoPath,
          expectedOwnerId: ownerId,
          expectedPublicationId: id,
        )) {
      throw ArgumentError.value(
        photoPath,
        'photoPath',
        'p_photo_path debe cumplir {owner_id}/{publication_id}/{filename}.',
      );
    }
  }

  final String id;
  final String ownerId;
  final SyncOutboxOperation operation;
  final int expectedServerRevision;
  final String mutationId;
  final DateTime mutationIssuedAtUtc;
  final String? supersededMutationId;
  final String? ownerName;
  final PublicationKind? kind;
  final String? name;
  final String? description;
  final String? category;
  final String? location;
  final DateTime? eventDateUtc;
  final DateTime? resolvedAtUtc;
  final PublicationStatus? status;
  final String? photoPath;

  Map<String, dynamic> toRpcParams() => <String, dynamic>{
    'p_id': id.trim().toLowerCase(),
    'p_operation': operation.dbValue,
    'p_expected_server_revision': expectedServerRevision,
    'p_mutation_id': mutationId.trim().toLowerCase(),
    'p_mutation_issued_at': mutationIssuedAtUtc.toUtc().toIso8601String(),
    'p_superseded_mutation_id': supersededMutationId?.trim().toLowerCase(),
    'p_owner_name': ownerName,
    'p_kind': kind?.name,
    'p_name': name,
    'p_description': description,
    'p_category': category,
    'p_location': location,
    'p_event_date': eventDateUtc?.toUtc().toIso8601String(),
    'p_resolved_at': resolvedAtUtc?.toUtc().toIso8601String(),
    'p_status': status?.name,
    'p_photo_path': photoPath,
  };

  @override
  List<Object?> get props => [
    id,
    ownerId,
    operation,
    expectedServerRevision,
    mutationId,
    mutationIssuedAtUtc.toUtc(),
    supersededMutationId,
    ownerName,
    kind,
    name,
    description,
    category,
    location,
    eventDateUtc?.toUtc(),
    resolvedAtUtc?.toUtc(),
    status,
    photoPath,
  ];
}

int? _parseNullableInt(Object? raw) {
  if (raw == null) return null;
  if (raw is int) return raw;
  if (raw is num) return raw.toInt();
  if (raw is String && raw.trim().isNotEmpty) {
    return int.parse(raw.trim());
  }
  return null;
}

class PublicationMutationRpcResponse extends Equatable {
  const PublicationMutationRpcResponse({
    required this.outcome,
    this.appliedServerRevision,
    this.currentServerRevision,
    this.deletedAtUtc,
    this.previousPhotoPath,
    required this.serverNowUtc,
  });

  final PublicationRpcOutcome outcome;
  final int? appliedServerRevision;
  final int? currentServerRevision;
  final DateTime? deletedAtUtc;
  final String? previousPhotoPath;
  final DateTime serverNowUtc;

  factory PublicationMutationRpcResponse.fromRpcPayload(Object? rawPayload) {
    Map<String, dynamic>? row;
    if (rawPayload is List) {
      if (rawPayload.isEmpty) {
        throw const PublicationSyncException(
          kind: PublicationSyncErrorKind.unknownPermanent,
          message: 'sync_publication_mutation devolvió 0 filas.',
        );
      }
      row = Map<String, dynamic>.from(rawPayload.first as Map);
    } else if (rawPayload is Map) {
      row = Map<String, dynamic>.from(rawPayload);
    }

    if (row == null) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.unknownPermanent,
        message: 'Formato de respuesta inválido en sync_publication_mutation.',
      );
    }

    final rawOutcome = row['outcome'] as String?;
    final rawServerNow = row['server_now'] as String?;
    if (rawOutcome == null || rawServerNow == null) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.unknownPermanent,
        message: 'Respuesta incompleta de sync_publication_mutation (outcome/server_now).',
      );
    }

    final rawDeletedAt = row['deleted_at'] as String?;
    final rawPrevPhoto = row['previous_photo_path'] as String?;

    return PublicationMutationRpcResponse(
      outcome: PublicationRpcOutcome.fromWireValue(rawOutcome),
      appliedServerRevision: _parseNullableInt(row['applied_server_revision']),
      currentServerRevision: _parseNullableInt(row['current_server_revision']),
      deletedAtUtc: rawDeletedAt == null
          ? null
          : DateTime.parse(rawDeletedAt).toUtc(),
      previousPhotoPath: (rawPrevPhoto == null || rawPrevPhoto.trim().isEmpty)
          ? null
          : rawPrevPhoto.trim(),
      serverNowUtc: DateTime.parse(rawServerNow).toUtc(),
    );
  }

  @override
  List<Object?> get props => [
    outcome,
    appliedServerRevision,
    currentServerRevision,
    deletedAtUtc,
    previousPhotoPath,
    serverNowUtc,
  ];
}

class RemotePublicationRecord extends Equatable {
  const RemotePublicationRecord({
    required this.id,
    required this.ownerId,
    required this.ownerName,
    required this.kind,
    required this.name,
    required this.description,
    required this.category,
    required this.location,
    required this.eventDateUtc,
    required this.createdAtUtc,
    required this.updatedAtUtc,
    this.resolvedAtUtc,
    required this.status,
    this.photoPath,
    this.deletedAtUtc,
    required this.serverRevision,
    this.lastMutationId,
  });

  final String id;
  final String ownerId;
  final String ownerName;
  final PublicationKind kind;
  final String name;
  final String description;
  final String category;
  final String location;
  final DateTime eventDateUtc;
  final DateTime createdAtUtc;
  final DateTime updatedAtUtc;
  final DateTime? resolvedAtUtc;
  final PublicationStatus status;
  final String? photoPath;
  final DateTime? deletedAtUtc;
  final int serverRevision;
  final String? lastMutationId;

  bool get isDeleted => deletedAtUtc != null;

  LostFoundItem toDomainItem() {
    final validRemotePhoto =
        isValidCanonicalStoragePhotoPath(
          photoPath,
          expectedOwnerId: ownerId,
          expectedPublicationId: id,
        )
        ? photoPath
        : null;

    return LostFoundItem(
      id: id,
      ownerId: ownerId,
      ownerName: ownerName,
      kind: kind,
      name: name,
      description: description,
      category: category,
      location: location,
      eventDate: eventDateUtc.toLocal(),
      createdAt: createdAtUtc.toLocal(),
      updatedAt: updatedAtUtc.toLocal(),
      resolvedAt: resolvedAtUtc?.toLocal(),
      deletedAt: deletedAtUtc?.toLocal(),
      status: status,
      remotePhotoPath: validRemotePhoto,
      syncStatus: PublicationSyncStatus.synced,
      localRevision: 1,
      baseServerRevision: serverRevision,
    );
  }

  factory RemotePublicationRecord.fromMap(Map<String, dynamic> m) {
    final resolvedRaw = m['resolved_at'] as String?;
    final deletedRaw = m['deleted_at'] as String?;
    return RemotePublicationRecord(
      id: (m['id']! as String).trim().toLowerCase(),
      ownerId: (m['owner_id']! as String).trim().toLowerCase(),
      ownerName: (m['owner_name'] as String?) ?? 'Usuario registrado',
      kind: PublicationKind.values.byName(m['kind']! as String),
      name: m['name']! as String,
      description: m['description']! as String,
      category: m['category']! as String,
      location: m['location']! as String,
      eventDateUtc: DateTime.parse(m['event_date']! as String).toUtc(),
      createdAtUtc: DateTime.parse(m['created_at']! as String).toUtc(),
      updatedAtUtc: DateTime.parse(m['updated_at']! as String).toUtc(),
      resolvedAtUtc: resolvedRaw == null
          ? null
          : DateTime.parse(resolvedRaw).toUtc(),
      status: PublicationStatus.values.byName(m['status']! as String),
      photoPath: m['photo_path'] as String?,
      deletedAtUtc: deletedRaw == null
          ? null
          : DateTime.parse(deletedRaw).toUtc(),
      serverRevision: _parseNullableInt(m['server_revision']) ?? 1,
      lastMutationId: (m['last_mutation_id'] as String?)?.trim().toLowerCase(),
    );
  }

  @override
  List<Object?> get props => [
    id,
    ownerId,
    ownerName,
    kind,
    name,
    description,
    category,
    location,
    eventDateUtc,
    createdAtUtc,
    updatedAtUtc,
    resolvedAtUtc,
    status,
    photoPath,
    deletedAtUtc,
    serverRevision,
    lastMutationId,
  ];
}

class RemotePublicationSummary extends Equatable {
  const RemotePublicationSummary({
    required this.id,
    required this.ownerId,
    required this.updatedAtUtc,
    this.deletedAtUtc,
    required this.serverRevision,
  });

  final String id;
  final String ownerId;
  final DateTime updatedAtUtc;
  final DateTime? deletedAtUtc;
  final int serverRevision;

  bool get isDeleted => deletedAtUtc != null;

  factory RemotePublicationSummary.fromMap(Map<String, dynamic> m) {
    final deletedRaw = m['deleted_at'] as String?;
    return RemotePublicationSummary(
      id: (m['id']! as String).trim().toLowerCase(),
      ownerId: (m['owner_id']! as String).trim().toLowerCase(),
      updatedAtUtc: DateTime.parse(m['updated_at']! as String).toUtc(),
      deletedAtUtc: deletedRaw == null
          ? null
          : DateTime.parse(deletedRaw).toUtc(),
      serverRevision: _parseNullableInt(m['server_revision']) ?? 1,
    );
  }

  @override
  List<Object?> get props => [
    id,
    ownerId,
    updatedAtUtc,
    deletedAtUtc,
    serverRevision,
  ];
}

abstract interface class PublicationSyncGateway {
  bool get hasActiveSession;
  UserProfile? get authenticatedUser;

  Future<void> ensureRemoteProfile(UserProfile profile);

  Future<PublicationMutationRpcResponse> syncPublicationMutation(
    PublicationMutationRequest request,
  );

  Future<RemotePublicationRecord?> fetchPublicationById(String publicationId);

  Future<List<RemotePublicationRecord>> fetchPublicationsByIds(
    List<String> publicationIds,
  );

  Future<List<RemotePublicationRecord>> fetchIncrementalPublicationsPage({
    DateTime? updatedAtOnOrAfterUtc,
    required int limit,
    required int offset,
  });

  Future<List<RemotePublicationSummary>> fetchPublicationSummariesPage({
    required int limit,
    required int offset,
  });

  Future<StorageDeleteOutcome> deleteStorageObject({
    required String bucketId,
    required String objectPath,
  });

  Future<StorageUploadOutcome> uploadStoragePhoto({
    required String bucketId,
    required String objectPath,
    required Uint8List bytes,
    required String contentType,
  });

  Future<SignedPhotoUrlResult> createSignedPhotoUrl({
    required String bucketId,
    required String objectPath,
    int expiresInSeconds = 300,
  });

  Future<Uint8List> downloadStoragePhoto({
    required String bucketId,
    required String objectPath,
  });
}

/// Adaptador oficial de Supabase para operaciones remotas de publicaciones y
/// limpieza diferida de Storage bajo RLS y sesión autenticada ordinaria.
final class SupabasePublicationSyncGateway implements PublicationSyncGateway {
  SupabasePublicationSyncGateway({
    SupabaseClient Function()? clientProvider,
    bool Function()? isReadyProvider,
  }) : _clientProvider = clientProvider ?? (() => Supabase.instance.client),
       _isReadyProvider = isReadyProvider ?? (() => true);

  static const String _publicationSelectColumns =
      'id,owner_id,owner_name,kind,name,description,category,location,event_date,created_at,updated_at,resolved_at,status,photo_path,deleted_at,server_revision,last_mutation_id';

  static const String _summarySelectColumns =
      'id,owner_id,updated_at,deleted_at,server_revision';

  final SupabaseClient Function() _clientProvider;
  final bool Function() _isReadyProvider;

  SupabaseClient _requireClientWithSession() {
    if (!_isReadyProvider()) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.unauthenticated,
        message: 'Supabase no está inicializado.',
      );
    }
    final client = _clientProvider();
    final session = client.auth.currentSession;
    final user = client.auth.currentUser ?? session?.user;
    if (session == null || user == null) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.unauthenticated,
        message: 'Se requiere sesión autenticada activa en Supabase.',
      );
    }
    if (!isValidUuid(user.id)) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.forbidden,
        message: 'El identificador de sesión autenticado no es un UUID válido.',
      );
    }
    return client;
  }

  @override
  bool get hasActiveSession {
    if (!_isReadyProvider()) return false;
    try {
      final client = _clientProvider();
      final session = client.auth.currentSession;
      final user = client.auth.currentUser ?? session?.user;
      return session != null && user != null && isValidUuid(user.id);
    } catch (_) {
      return false;
    }
  }

  @override
  UserProfile? get authenticatedUser {
    if (!hasActiveSession) return null;
    final client = _clientProvider();
    final supaUser =
        client.auth.currentUser ?? client.auth.currentSession?.user;
    if (supaUser == null || !isValidUuid(supaUser.id)) return null;
    final meta = supaUser.userMetadata ?? const <String, dynamic>{};
    return UserProfile(
      id: supaUser.id.trim().toLowerCase(),
      name: (meta['full_name'] ?? meta['name'] ?? supaUser.email ?? 'Usuario')
          .toString(),
      email: supaUser.email ?? '',
      photoUrl: meta['avatar_url']?.toString(),
      authSource: 'google_oauth',
      createdAt: DateTime.now(),
    );
  }

  @override
  Future<void> ensureRemoteProfile(UserProfile profile) async {
    if (!isRemotePublicationSyncEligibleProfile(profile)) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.forbidden,
        message: 'El perfil no es elegible para sincronización remota (se rechazan dev-* y local_dev).',
      );
    }
    final client = _requireClientWithSession();
    final sessionUid =
        (client.auth.currentUser?.id ?? client.auth.currentSession!.user.id)
            .trim()
            .toLowerCase();
    if (profile.id.trim().toLowerCase() != sessionUid) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.forbidden,
        message: 'El perfil local no coincide con el usuario autenticado en la sesión actual.',
      );
    }
    final safeName = profile.name.trim().isNotEmpty
        ? profile.name.trim()
        : (profile.email.trim().isNotEmpty
              ? profile.email.trim()
              : 'Usuario Google');

    try {
      await client.from('profiles').upsert({
        'id': sessionUid,
        'name': safeName,
        'email': profile.email.trim(),
        'photo_url': profile.photoUrl,
        'auth_source': 'google_oauth',
      }, onConflict: 'id');
    } catch (e) {
      throw PublicationSyncException.fromError(e);
    }
  }

  @override
  Future<PublicationMutationRpcResponse> syncPublicationMutation(
    PublicationMutationRequest request,
  ) async {
    final client = _requireClientWithSession();
    final sessionUid =
        (client.auth.currentUser?.id ?? client.auth.currentSession!.user.id)
            .trim()
            .toLowerCase();
    if (request.ownerId.trim().toLowerCase() != sessionUid) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.forbidden,
        message:
            'FORBIDDEN_PUBLICATION_OWNER: owner_id no coincide con auth.uid().',
        sqlStateOrStatus: '42501',
      );
    }

    try {
      final raw = await client.rpc(
        'sync_publication_mutation',
        params: request.toRpcParams(),
      );
      return PublicationMutationRpcResponse.fromRpcPayload(raw);
    } catch (e) {
      throw PublicationSyncException.fromError(e);
    }
  }

  @override
  Future<RemotePublicationRecord?> fetchPublicationById(
    String publicationId,
  ) async {
    if (!isValidUuid(publicationId)) {
      throw ArgumentError.value(
        publicationId,
        'publicationId',
        'publicationId debe ser un UUID válido.',
      );
    }
    final client = _requireClientWithSession();
    try {
      final row = await client
          .from('publications')
          .select(_publicationSelectColumns)
          .eq('id', publicationId.trim().toLowerCase())
          .maybeSingle();
      if (row == null) return null;
      return RemotePublicationRecord.fromMap(Map<String, dynamic>.from(row));
    } catch (e) {
      throw PublicationSyncException.fromError(e);
    }
  }

  @override
  Future<List<RemotePublicationRecord>> fetchPublicationsByIds(
    List<String> publicationIds,
  ) async {
    if (publicationIds.isEmpty) return const [];
    final normalizedIds = publicationIds
        .where(isValidUuid)
        .map((e) => e.trim().toLowerCase())
        .toSet()
        .toList(growable: false);
    if (normalizedIds.isEmpty) return const [];

    final client = _requireClientWithSession();
    try {
      final rows = await client
          .from('publications')
          .select(_publicationSelectColumns)
          .inFilter('id', normalizedIds);
      return (rows as List)
          .map(
            (e) =>
                RemotePublicationRecord.fromMap(Map<String, dynamic>.from(e)),
          )
          .toList(growable: false);
    } catch (e) {
      throw PublicationSyncException.fromError(e);
    }
  }

  @override
  Future<List<RemotePublicationRecord>> fetchIncrementalPublicationsPage({
    DateTime? updatedAtOnOrAfterUtc,
    required int limit,
    required int offset,
  }) async {
    if (limit <= 0 || offset < 0) {
      throw ArgumentError('Paginación inválida: limit=$limit, offset=$offset.');
    }
    final client = _requireClientWithSession();
    try {
      var filterQuery = client
          .from('publications')
          .select(_publicationSelectColumns);
      if (updatedAtOnOrAfterUtc != null) {
        filterQuery = filterQuery.gte(
          'updated_at',
          updatedAtOnOrAfterUtc.toUtc().toIso8601String(),
        );
      }
      final rows = await filterQuery
          .order('updated_at', ascending: true)
          .order('id', ascending: true)
          .range(offset, offset + limit - 1);
      return (rows as List)
          .map(
            (e) =>
                RemotePublicationRecord.fromMap(Map<String, dynamic>.from(e)),
          )
          .toList(growable: false);
    } catch (e) {
      throw PublicationSyncException.fromError(e);
    }
  }

  @override
  Future<List<RemotePublicationSummary>> fetchPublicationSummariesPage({
    required int limit,
    required int offset,
  }) async {
    if (limit <= 0 || offset < 0) {
      throw ArgumentError('Paginación inválida: limit=$limit, offset=$offset.');
    }
    final client = _requireClientWithSession();
    try {
      final rows = await client
          .from('publications')
          .select(_summarySelectColumns)
          .order('id', ascending: true)
          .range(offset, offset + limit - 1);
      return (rows as List)
          .map(
            (e) =>
                RemotePublicationSummary.fromMap(Map<String, dynamic>.from(e)),
          )
          .toList(growable: false);
    } catch (e) {
      throw PublicationSyncException.fromError(e);
    }
  }

  @override
  Future<StorageDeleteOutcome> deleteStorageObject({
    required String bucketId,
    required String objectPath,
  }) async {
    final client = _requireClientWithSession();
    final sessionUid =
        (client.auth.currentUser?.id ?? client.auth.currentSession!.user.id)
            .trim()
            .toLowerCase();
    if (!isValidCanonicalStoragePhotoPath(
      objectPath,
      expectedOwnerId: sessionUid,
    )) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.forbidden,
        message: 'Prohibido eliminar objetos fuera del prefijo del propietario autenticado.',
        sqlStateOrStatus: '403',
      );
    }

    try {
      await client.storage.from(bucketId).remove([objectPath]);
      return StorageDeleteOutcome.deleted;
    } on StorageException catch (e) {
      final status = (e.statusCode ?? '').trim();
      final lowerMsg = e.message.toLowerCase();
      if (status == '404' ||
          lowerMsg.contains('not found') ||
          lowerMsg.contains('nosuchkey')) {
        return StorageDeleteOutcome.alreadyMissing;
      }
      throw PublicationSyncException.fromError(e);
    } catch (e) {
      throw PublicationSyncException.fromError(e);
    }
  }

  @override
  Future<StorageUploadOutcome> uploadStoragePhoto({
    required String bucketId,
    required String objectPath,
    required Uint8List bytes,
    required String contentType,
  }) async {
    final client = _requireClientWithSession();
    final sessionUid =
        (client.auth.currentUser?.id ?? client.auth.currentSession!.user.id)
            .trim()
            .toLowerCase();
    if (!isValidCanonicalStoragePhotoPath(
      objectPath,
      expectedOwnerId: sessionUid,
    )) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.forbidden,
        message: 'La ruta de fotografía debe respetar {owner_id}/{publication_id}/{filename}.',
        sqlStateOrStatus: '403',
      );
    }

    final photoValidation = validatePublicationPhotoBytes(
      bytes,
      declaredMimeType: contentType.trim().isEmpty ? null : contentType,
    );
    if (!photoValidation.isValid || photoValidation.format == null) {
      throw PublicationSyncException(
        kind: PublicationSyncErrorKind.invalidPayload,
        message:
            photoValidation.errorMessage ??
            'Formato o tamaño de fotografía inválido.',
        sqlStateOrStatus:
            photoValidation.errorCode == PhotoValidationErrorCode.exceedsMaxSize
            ? '413'
            : '415',
      );
    }

    try {
      await client.storage
          .from(bucketId)
          .uploadBinary(
            objectPath,
            bytes,
            fileOptions: FileOptions(
              contentType: photoValidation.format!.mimeType,
              upsert: false,
            ),
          );
      return StorageUploadOutcome.uploaded;
    } on StorageException catch (e) {
      final status = (e.statusCode ?? '').trim();
      final lowerMsg = e.message.toLowerCase();
      if (status == '409' ||
          lowerMsg.contains('already exists') ||
          lowerMsg.contains('duplicate')) {
        return StorageUploadOutcome.alreadyExists;
      }
      throw PublicationSyncException.fromError(e);
    } catch (e) {
      throw PublicationSyncException.fromError(e);
    }
  }

  @override
  Future<SignedPhotoUrlResult> createSignedPhotoUrl({
    required String bucketId,
    required String objectPath,
    int expiresInSeconds = 300,
  }) async {
    if (expiresInSeconds <= 0 || expiresInSeconds > 3600) {
      throw ArgumentError.value(
        expiresInSeconds,
        'expiresInSeconds',
        'expiresInSeconds debe estar entre 1 y 3600 segundos.',
      );
    }
    if (!isValidCanonicalStoragePhotoPath(objectPath)) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.invalidPayload,
        message: 'Ruta remota de fotografía inválida.',
        sqlStateOrStatus: '400',
      );
    }
    final client = _requireClientWithSession();
    try {
      final signedUrl = await client.storage
          .from(bucketId)
          .createSignedUrl(objectPath, expiresInSeconds);
      if (signedUrl.trim().isEmpty) {
        throw const PublicationSyncException(
          kind: PublicationSyncErrorKind.unknownPermanent,
          message: 'No se obtuvo URL firmada válida desde Storage.',
        );
      }
      return SignedPhotoUrlResult(
        signedUrl: signedUrl,
        expiresAtUtc: DateTime.now().toUtc().add(
          Duration(seconds: expiresInSeconds),
        ),
      );
    } catch (e) {
      throw PublicationSyncException.fromError(e);
    }
  }

  @override
  Future<Uint8List> downloadStoragePhoto({
    required String bucketId,
    required String objectPath,
  }) async {
    if (!isValidCanonicalStoragePhotoPath(objectPath)) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.invalidPayload,
        message: 'Ruta remota de fotografía inválida.',
        sqlStateOrStatus: '400',
      );
    }
    final client = _requireClientWithSession();
    try {
      final bytes = await client.storage.from(bucketId).download(objectPath);
      final photoValidation = validatePublicationPhotoBytes(bytes);
      if (!photoValidation.isValid) {
        throw PublicationSyncException(
          kind: PublicationSyncErrorKind.invalidPayload,
          message:
              'La imagen descargada no es un JPEG, PNG o WEBP válido: ${photoValidation.errorMessage ?? ""}',
          sqlStateOrStatus: '415',
        );
      }
      return bytes;
    } on StorageException catch (e) {
      final status = (e.statusCode ?? '').trim();
      final lowerMsg = e.message.toLowerCase();
      if (status == '404' ||
          lowerMsg.contains('not found') ||
          lowerMsg.contains('nosuchkey')) {
        throw const PublicationSyncException(
          kind: PublicationSyncErrorKind.invalidPayload,
          message: 'La fotografía solicitada no existe en Storage.',
          sqlStateOrStatus: '404',
        );
      }
      throw PublicationSyncException.fromError(e);
    } catch (e) {
      throw PublicationSyncException.fromError(e);
    }
  }
}

/// Calibrador del reloj del servidor basado en `server_now` (`pg_catalog.clock_timestamp()`)
/// emitido por `sync_publication_mutation`.
/// Combina un ancla monotónica en memoria (inmune a manipulaciones manuales del
/// reloj durante la sesión) con el desfase persistido por `<user_uuid>` en SQLite.
class ServerClockCalibrator {
  ServerClockCalibrator({
    required this._store,
    DateTime Function()? wallClockUtc,
    Duration Function()? monotonicElapsed,
  }) : _wallClockUtc = wallClockUtc ?? (() => DateTime.now().toUtc()),
       _monotonicElapsed = monotonicElapsed ?? _createDefaultMonotonic();

  static Duration Function() _createDefaultMonotonic() {
    final sw = Stopwatch()..start();
    return () => sw.elapsed;
  }

  final LostFoundStore _store;
  final DateTime Function() _wallClockUtc;
  final Duration Function() _monotonicElapsed;

  String? _boundUserId;
  DateTime? _serverNowAnchorUtc;
  Duration? _anchorElapsed;
  int? _persistedOffsetMs;

  String? get boundUserId => _boundUserId;
  bool get hasLiveAnchor =>
      _serverNowAnchorUtc != null && _anchorElapsed != null;
  bool get hasServerCalibration => hasLiveAnchor || _persistedOffsetMs != null;
  int? get currentOffsetMilliseconds => _persistedOffsetMs;

  /// Vincula o limpia la sesión activa aislando estrictamente la calibración entre cuentas.
  Future<void> bindSessionUser(String? userId) async {
    final normalized = (userId != null && isValidUuid(userId))
        ? userId.trim().toLowerCase()
        : null;
    if (_boundUserId == normalized &&
        (normalized == null || _persistedOffsetMs != null || hasLiveAnchor)) {
      return;
    }
    _boundUserId = normalized;
    _serverNowAnchorUtc = null;
    _anchorElapsed = null;
    _persistedOffsetMs = null;

    if (normalized != null) {
      _persistedOffsetMs = await _store.getPersistedClockOffsetMs(normalized);
    }
  }

  /// Registra una muestra autoritativa de `server_now` (`pg_catalog.clock_timestamp()`),
  /// actualiza el ancla monotónica y persiste el desfase para el usuario activo.
  Future<void> recordServerNow({
    required String userId,
    required DateTime serverNowUtc,
  }) async {
    ensureRemoteEligibleOwnerId(userId);
    final normUser = userId.trim().toLowerCase();
    final serverUtc = serverNowUtc.toUtc();
    final wallUtc = _wallClockUtc().toUtc();
    final elapsed = _monotonicElapsed();
    final offsetMs =
        serverUtc.millisecondsSinceEpoch - wallUtc.millisecondsSinceEpoch;

    _boundUserId = normUser;
    _serverNowAnchorUtc = serverUtc;
    _anchorElapsed = elapsed;
    _persistedOffsetMs = offsetMs;

    await _store.savePersistedClockOffsetMs(
      userId: normUser,
      offsetMilliseconds: offsetMs,
      serverNowUtc: serverUtc,
    );
  }

  /// Devuelve el instante UTC estimado del servidor.
  /// - Si existe ancla monotónica viva, avanza monotónicamente desde `server_now`.
  /// - Si solo existe desfase persistido en SQLite, aplica `wallClock + offset`.
  /// - En arranque en frío sin muestras previas, retorna `wallClock` como candidato
  ///   inicial sujeto a la validación `[-14d, +15m]` del servidor (`clock_timestamp()`).
  DateTime estimatedServerNowUtc() {
    if (_serverNowAnchorUtc != null && _anchorElapsed != null) {
      final delta = _monotonicElapsed() - _anchorElapsed!;
      return _serverNowAnchorUtc!.add(delta);
    }
    final wall = _wallClockUtc().toUtc();
    if (_persistedOffsetMs != null) {
      return wall.add(Duration(milliseconds: _persistedOffsetMs!));
    }
    return wall;
  }

  /// Evalúa si una mutación despachada ha superado una ventana temporal usando
  /// exclusivamente tiempo calibrado con el servidor (nunca el reloj local crudo).
  bool? hasExceededServerWindow({
    required DateTime firstDispatchedAtUtc,
    required Duration window,
  }) {
    if (!hasServerCalibration) return null;
    final age = estimatedServerNowUtc().difference(
      firstDispatchedAtUtc.toUtc(),
    );
    return age > window;
  }
}

class OutboxDrainSummary extends Equatable {
  const OutboxDrainSummary({
    this.appliedCount = 0,
    this.tombstonedCount = 0,
    this.rebasedCount = 0,
    this.conflictPausedCount = 0,
    this.reconcileRequiredCount = 0,
    this.retryScheduledCount = 0,
    this.failedPermanentCount = 0,
  });

  final int appliedCount;
  final int tombstonedCount;
  final int rebasedCount;
  final int conflictPausedCount;
  final int reconcileRequiredCount;
  final int retryScheduledCount;
  final int failedPermanentCount;

  @override
  List<Object?> get props => [
    appliedCount,
    tombstonedCount,
    rebasedCount,
    conflictPausedCount,
    reconcileRequiredCount,
    retryScheduledCount,
    failedPermanentCount,
  ];
}

class ExpiredReconciliationResult extends Equatable {
  const ExpiredReconciliationResult({
    required this.outcome,
    required this.withinServer30DayRetention,
    this.verifiedServerRevision,
    this.newMutationId,
  });

  final ExpiredReconciliationOutcome outcome;
  final bool withinServer30DayRetention;
  final int? verifiedServerRevision;
  final String? newMutationId;

  @override
  List<Object?> get props => [
    outcome,
    withinServer30DayRetention,
    verifiedServerRevision,
    newMutationId,
  ];
}

class IncrementalPullSummary extends Equatable {
  const IncrementalPullSummary({
    required this.pagesFetched,
    required this.recordsFetched,
    required this.appliedCount,
    required this.skippedProtectedCount,
    this.usedOverlapStartUtc,
    this.updatedCursorUtc,
  });

  final int pagesFetched;
  final int recordsFetched;
  final int appliedCount;
  final int skippedProtectedCount;
  final DateTime? usedOverlapStartUtc;
  final DateTime? updatedCursorUtc;

  @override
  List<Object?> get props => [
    pagesFetched,
    recordsFetched,
    appliedCount,
    skippedProtectedCount,
    usedOverlapStartUtc,
    updatedCursorUtc,
  ];
}

class FullSummaryReconciliationResult extends Equatable {
  const FullSummaryReconciliationResult({
    required this.executed,
    this.summaryPagesFetched = 0,
    this.remoteSummariesInspected = 0,
    this.missingOrOutdatedApplied = 0,
    this.tombstonedOrPurgedApplied = 0,
    this.protectedLocalSkipped = 0,
  });

  final bool executed;
  final int summaryPagesFetched;
  final int remoteSummariesInspected;
  final int missingOrOutdatedApplied;
  final int tombstonedOrPurgedApplied;
  final int protectedLocalSkipped;

  @override
  List<Object?> get props => [
    executed,
    summaryPagesFetched,
    remoteSummariesInspected,
    missingOrOutdatedApplied,
    tombstonedOrPurgedApplied,
    protectedLocalSkipped,
  ];
}

class StorageCleanupDrainSummary extends Equatable {
  const StorageCleanupDrainSummary({
    this.completedCount = 0,
    this.retryScheduledCount = 0,
    this.failedPermanentCount = 0,
    this.deferredActiveReferenceCount = 0,
  });

  final int completedCount;
  final int retryScheduledCount;
  final int failedPermanentCount;
  final int deferredActiveReferenceCount;

  @override
  List<Object?> get props => [
    completedCount,
    retryScheduledCount,
    failedPermanentCount,
    deferredActiveReferenceCount,
  ];
}

class SyncCycleSummary extends Equatable {
  const SyncCycleSummary({
    required this.outbox,
    required this.cleanup,
    required this.incrementalPull,
    required this.fullSummary,
  });

  final OutboxDrainSummary outbox;
  final StorageCleanupDrainSummary cleanup;
  final IncrementalPullSummary incrementalPull;
  final FullSummaryReconciliationResult fullSummary;

  @override
  List<Object?> get props => [outbox, cleanup, incrementalPull, fullSummary];
}

/// Coordinador Offline-First de sincronización remota para publicaciones (Fase 4C.3).
/// Encapsula drenaje CAS de `sync_outbox`, calibración de `server_now`,
/// reconciliación de expiración (`14d`/`30d`), pull incremental (`60s`, pág. `50`),
/// resumen completo (`200`, inicial/reanudación/`15 min`) y limpieza diferida de Storage.
class PublicationSyncCoordinator {
  PublicationSyncCoordinator({
    required LostFoundStore store,
    required this._gateway,
    ServerClockCalibrator? clockCalibrator,
  }) : _store = store,
       _clockCalibrator =
           clockCalibrator ?? ServerClockCalibrator(store: store);

  static const Uuid _uuid = Uuid();

  final LostFoundStore _store;
  final PublicationSyncGateway _gateway;
  final ServerClockCalibrator _clockCalibrator;

  String? _ensuredProfileSignature;
  bool _drainingOutbox = false;
  bool _drainingCleanup = false;
  bool _recoveredStartupWork = false;

  ServerClockCalibrator get clockCalibrator => _clockCalibrator;

  /// Gestiona cambios de sesión o cierre de cuenta aislando relojes y estado de perfil.
  Future<void> handleSessionChanged(UserProfile? activeProfile) async {
    if (!isRemotePublicationSyncEligibleProfile(activeProfile)) {
      _ensuredProfileSignature = null;
      await _clockCalibrator.bindSessionUser(null);
      return;
    }
    final uid = activeProfile!.id.trim().toLowerCase();
    if (_clockCalibrator.boundUserId != uid) {
      _ensuredProfileSignature = null;
    }
    await _clockCalibrator.bindSessionUser(uid);
  }

  /// Recupera operaciones `in_flight` huérfanas de sesiones previas interrumpidas.
  Future<void> recoverInterruptedWork() async {
    if (_drainingOutbox || _drainingCleanup) return;
    final now = _clockCalibrator.estimatedServerNowUtc();
    await _store.recoverStaleInFlightOutboxOperations(nowUtc: now);
    await _store.recoverInterruptedStorageCleanupTasks(nowUtc: now);
    _recoveredStartupWork = true;
  }

  UserProfile? _resolveEligibleAuthenticatedProfile([UserProfile? candidate]) {
    if (!_gateway.hasActiveSession) return null;
    final authUser = _gateway.authenticatedUser;
    if (authUser == null || !isRemotePublicationSyncEligibleProfile(authUser)) {
      return null;
    }
    if (candidate != null &&
        isRemotePublicationSyncEligibleProfile(candidate) &&
        candidate.id.trim().toLowerCase() == authUser.id.trim().toLowerCase()) {
      return candidate;
    }
    return authUser;
  }

  Future<void> _ensureRemoteProfileIfNeeded(
    UserProfile profile, {
    bool force = false,
  }) async {
    final sig =
        '${profile.id.trim().toLowerCase()}|${profile.name.trim()}|${profile.email.trim()}|${profile.photoUrl ?? ""}';
    if (!force && _ensuredProfileSignature == sig) {
      return;
    }
    await _gateway.ensureRemoteProfile(profile);
    _ensuredProfileSignature = sig;
  }

  static Duration _computeBackoff(int attempts) {
    final shift = attempts <= 1 ? 0 : (attempts >= 6 ? 5 : attempts - 1);
    return Duration(seconds: 5 * (1 << shift));
  }

  PublicationMutationRequest _buildMutationRequestFromClaimedEntry({
    required SyncOutboxEntry entry,
    required String ownerId,
    required DateTime issuedAtUtc,
    String? photoPathOverride,
    bool overridePhotoPath = false,
  }) {
    final op = entry.inFlightOperation ?? entry.desiredOperation;
    final mutId = entry.inFlightMutationId ?? entry.mutationId;
    final payload = entry.decodedPayload;

    final superseded =
        (op == SyncOutboxOperation.delete &&
            entry.baseServerRevision == 0 &&
            entry.initialCreateMutationId != null &&
            entry.initialCreateMutationId != mutId)
        ? entry.initialCreateMutationId
        : null;

    if (op == SyncOutboxOperation.delete) {
      final rawKind = payload['kind'] as String?;
      final rawStatus = payload['status'] as String?;
      final rawEventDate = payload['event_date'] as String?;
      final rawResolvedAt = payload['resolved_at'] as String?;
      return PublicationMutationRequest(
        id: entry.entityId,
        ownerId: ownerId,
        operation: SyncOutboxOperation.delete,
        expectedServerRevision: entry.baseServerRevision,
        mutationId: mutId,
        mutationIssuedAtUtc: issuedAtUtc,
        supersededMutationId: superseded,
        ownerName: payload['owner_name'] as String?,
        kind: rawKind == null ? null : PublicationKind.values.byName(rawKind),
        name: payload['name'] as String?,
        description: payload['description'] as String?,
        category: payload['category'] as String?,
        location: payload['location'] as String?,
        eventDateUtc: rawEventDate == null
            ? null
            : DateTime.parse(rawEventDate).toUtc(),
        resolvedAtUtc: rawResolvedAt == null
            ? null
            : DateTime.parse(rawResolvedAt).toUtc(),
        status: rawStatus == null
            ? null
            : PublicationStatus.values.byName(rawStatus),
      );
    }

    final remotePhoto = overridePhotoPath
        ? photoPathOverride
        : (payload['remote_photo_path'] as String?);
    final safePhoto =
        (remotePhoto != null &&
            isValidCanonicalStoragePhotoPath(
              remotePhoto,
              expectedOwnerId: ownerId,
              expectedPublicationId: entry.entityId,
            ))
        ? remotePhoto
        : null;

    final rawResolvedAt = payload['resolved_at'] as String?;
    return PublicationMutationRequest(
      id: entry.entityId,
      ownerId: ownerId,
      operation: SyncOutboxOperation.upsert,
      expectedServerRevision: entry.baseServerRevision,
      mutationId: mutId,
      mutationIssuedAtUtc: issuedAtUtc,
      ownerName: (payload['owner_name'] as String?) ?? 'Usuario registrado',
      kind: PublicationKind.values.byName(payload['kind']! as String),
      name: payload['name']! as String,
      description: payload['description']! as String,
      category: payload['category']! as String,
      location: payload['location']! as String,
      eventDateUtc: DateTime.parse(payload['event_date']! as String).toUtc(),
      resolvedAtUtc: rawResolvedAt == null
          ? null
          : DateTime.parse(rawResolvedAt).toUtc(),
      status: PublicationStatus.values.byName(payload['status']! as String),
      photoPath: safePhoto,
    );
  }

  /// Drena secuencialmente las operaciones listas en `sync_outbox` para el usuario
  /// autenticado usando CAS, calibración temporal, idempotencia, secuencia H-14 de
  /// fotografías en 2 pasos y hasta 2 rebases automáticos.
  Future<OutboxDrainSummary> drainOutbox({
    UserProfile? activeProfile,
    int maxOperations = 100,
  }) async {
    if (_drainingOutbox) return const OutboxDrainSummary();
    final profile = _resolveEligibleAuthenticatedProfile(activeProfile);
    if (profile == null) return const OutboxDrainSummary();

    _drainingOutbox = true;
    var appliedCount = 0;
    var tombstonedCount = 0;
    var rebasedCount = 0;
    var conflictPausedCount = 0;
    var reconcileRequiredCount = 0;
    var retryScheduledCount = 0;
    var failedPermanentCount = 0;

    try {
      await handleSessionChanged(profile);
      if (!_recoveredStartupWork) {
        _drainingOutbox = false;
        await recoverInterruptedWork();
        _drainingOutbox = true;
      }

      final ownerId = profile.id.trim().toLowerCase();

      for (var step = 0; step < maxOperations; step++) {
        final referenceNow = _clockCalibrator.estimatedServerNowUtc();
        final claimed = await _store.claimNextReadyOutboxOperationForOwnerCas(
          ownerId: ownerId,
          nowUtc: referenceNow,
        );
        if (claimed == null) break;
        final claimToken = claimed.inFlightOpId!;

        // Distinguir borrador offline (firstDispatchedAt == null && !remoteEffectPossible)
        // de operación previamente despachada: los borradores offline JAMÁS expiran antes
        // del primer envío; las operaciones ya despachadas respetan la ventana de 14 días
        // medida exclusivamente con reloj calibrado del servidor.
        final isPreviouslyDispatched =
            claimed.firstDispatchedAt != null || claimed.remoteEffectPossible;
        if (isPreviouslyDispatched && claimed.firstDispatchedAt != null) {
          final exceeded14d = _clockCalibrator.hasExceededServerWindow(
            firstDispatchedAtUtc: claimed.firstDispatchedAt!,
            window: kCooperativeRetryWindow,
          );
          if (exceeded14d == true) {
            await _store.recordOutboxFailureCas(
              outboxId: claimed.id,
              claimToken: claimToken,
              nextStatus: SyncOutboxStatus.reconcileRequired,
              errorMessage: 'EXPIRED_COOPERATIVE_WINDOW_14D: requiere reconcileExpiredPublication.',
              nowUtc: referenceNow,
            );
            reconcileRequiredCount++;
            continue;
          }
        }

        // Sellar first_dispatched_at de forma inmutable en el primer despacho real de RPC.
        final issuedAtUtc = claimed.firstDispatchedAt ?? referenceNow;
        var rpcDispatchedThisClaim = false;

        try {
          await _ensureRemoteProfileIfNeeded(profile);

          final claimedOp =
              claimed.inFlightOperation ?? claimed.desiredOperation;
          final payload = claimed.decodedPayload;
          final localPub = await _store.getPublicationById(
            claimed.entityId,
            includeDeleted: true,
          );

          final rawPendingPhoto =
              localPub?.pendingRemotePhotoPath ??
              (payload['pending_remote_photo_path'] as String?);
          final desiredPendingPhoto =
              (rawPendingPhoto != null &&
                  isValidCanonicalStoragePhotoPath(
                    rawPendingPhoto,
                    expectedOwnerId: ownerId,
                    expectedPublicationId: claimed.entityId,
                  ))
              ? rawPendingPhoto
              : null;
          final clearRemotePhoto = payload['clear_remote_photo'] == true;

          final isCreateStepOneWithPendingPhoto =
              claimedOp == SyncOutboxOperation.upsert &&
              claimed.baseServerRevision == 0 &&
              desiredPendingPhoto != null;

          String? effectivePhotoToSend;
          var overridePhotoParam = false;

          if (claimedOp == SyncOutboxOperation.upsert) {
            if (claimed.baseServerRevision == 0) {
              // H-14 obligatorio: en la creación remota inicial (expected_rev = 0),
              // p_photo_path SIEMPRE debe viajar null; la fotografía se sube después.
              effectivePhotoToSend = null;
              overridePhotoParam = true;
            } else if (desiredPendingPhoto != null) {
              // Paso 2 (creación con foto) o reemplazo sobre publicación ya existente:
              // subir primero al bucket privado si aún no se subió en un intento previo.
              final alreadyUploadedPath =
                  payload['photo_uploaded_path'] as String?;
              if (alreadyUploadedPath != desiredPendingPhoto) {
                final localPhotoFilePath =
                    localPub?.localPhotoPath ??
                    (payload['local_photo_path'] as String?);
                if (localPhotoFilePath == null ||
                    localPhotoFilePath.trim().isEmpty) {
                  throw const PublicationSyncException(
                    kind: PublicationSyncErrorKind.invalidPayload,
                    message: 'No se encontró la ruta local de la fotografía pendiente de subida.',
                  );
                }
                final file = File(localPhotoFilePath);
                if (!await file.exists()) {
                  throw const PublicationSyncException(
                    kind: PublicationSyncErrorKind.invalidPayload,
                    message: 'El archivo local de fotografía ya no existe en el dispositivo.',
                  );
                }
                final bytes = await file.readAsBytes();
                final photoValidation = validatePublicationPhotoBytes(bytes);
                if (!photoValidation.isValid ||
                    photoValidation.format == null) {
                  throw PublicationSyncException(
                    kind: PublicationSyncErrorKind.invalidPayload,
                    message:
                        photoValidation.errorMessage ??
                        'Formato o tamaño de fotografía inválido.',
                  );
                }

                await _gateway.uploadStoragePhoto(
                  bucketId: kPublicationPhotosBucketId,
                  objectPath: desiredPendingPhoto,
                  bytes: bytes,
                  contentType: photoValidation.format!.mimeType,
                );
                await _store.markOutboxPhotoUploadedCas(
                  outboxId: claimed.id,
                  claimToken: claimToken,
                  uploadedObjectPath: desiredPendingPhoto,
                  nowUtc: referenceNow,
                );
              }
              effectivePhotoToSend = desiredPendingPhoto;
              overridePhotoParam = true;
            } else if (clearRemotePhoto) {
              effectivePhotoToSend = null;
              overridePhotoParam = true;
            } else {
              final rawExistingRemote =
                  localPub?.remotePhotoPath ??
                  (payload['remote_photo_path'] as String?);
              effectivePhotoToSend =
                  (rawExistingRemote != null &&
                      isValidCanonicalStoragePhotoPath(
                        rawExistingRemote,
                        expectedOwnerId: ownerId,
                        expectedPublicationId: claimed.entityId,
                      ))
                  ? rawExistingRemote
                  : null;
              overridePhotoParam = true;
            }
          }

          await _store.markOutboxDispatchedCas(
            outboxId: claimed.id,
            claimToken: claimToken,
            dispatchedAtUtc: issuedAtUtc,
          );
          rpcDispatchedThisClaim = true;

          final request = _buildMutationRequestFromClaimedEntry(
            entry: claimed,
            ownerId: ownerId,
            issuedAtUtc: issuedAtUtc,
            photoPathOverride: effectivePhotoToSend,
            overridePhotoPath: overridePhotoParam,
          );

          PublicationMutationRpcResponse rpcResp;
          try {
            rpcResp = await _gateway.syncPublicationMutation(request);
          } on PublicationSyncException catch (e) {
            if (e.kind == PublicationSyncErrorKind.profileRequired) {
              await _ensureRemoteProfileIfNeeded(profile, force: true);
              rpcResp = await _gateway.syncPublicationMutation(request);
            } else {
              rethrow;
            }
          }

          await _clockCalibrator.recordServerNow(
            userId: ownerId,
            serverNowUtc: rpcResp.serverNowUtc,
          );

          switch (rpcResp.outcome) {
            case PublicationRpcOutcome.applied:
            case PublicationRpcOutcome.alreadyApplied:
              final appliedRev =
                  rpcResp.appliedServerRevision ??
                  rpcResp.currentServerRevision ??
                  1;
              final currentRev = rpcResp.currentServerRevision ?? appliedRev;

              // Si fue Paso 1 de una creación con foto (H-14), avanzar la misma entrada
              // de sync_outbox a base_server_revision = appliedRev y ejecutar Paso 2 en el ciclo.
              if (isCreateStepOneWithPendingPhoto) {
                await _store.advanceOutboxAfterCreationForPendingPhotoCas(
                  outboxId: claimed.id,
                  claimToken: claimToken,
                  appliedServerRevision: appliedRev,
                  nextMutationId: _uuid.v4(),
                  syncedAtUtc: rpcResp.serverNowUtc,
                );
                continue;
              }

              // Confirmar primero la mutación en SQLite (promoviendo remote_photo_path o
              // limpiándola si corresponde) para liberar referencias locales antes de encolar cleanup.
              await _store.completeOutboxOperationCas(
                outboxId: claimed.id,
                claimToken: claimToken,
                appliedServerRevision: appliedRev,
                syncedAtUtc: rpcResp.serverNowUtc,
                confirmedRemotePhotoPath: desiredPendingPhoto,
                clearRemotePhotoPath:
                    clearRemotePhoto && desiredPendingPhoto == null,
              );

              // Encolar limpieza de foto anterior SOLO después de confirmación remota.
              if (rpcResp.previousPhotoPath != null &&
                  rpcResp.previousPhotoPath != desiredPendingPhoto &&
                  isValidCanonicalStoragePhotoPath(
                    rpcResp.previousPhotoPath,
                    expectedOwnerId: ownerId,
                    expectedPublicationId: claimed.entityId,
                  )) {
                final reason = request.photoPath != null
                    ? StorageCleanupReason.photoReplaced
                    : StorageCleanupReason.photoRemoved;
                await _store.enqueueStorageCleanup(
                  ownerId: ownerId,
                  ownerAuthSource: 'google_oauth',
                  publicationId: claimed.entityId,
                  objectPath: rpcResp.previousPhotoPath!,
                  reason: reason,
                  nowUtc: rpcResp.serverNowUtc,
                );
              }

              // Si otra mutación remota M2 avanzó la fila más allá de appliedRev y
              // ya no quedan cambios locales pendientes, sincronizar la revisión actual.
              if (currentRev > appliedRev) {
                final stillPending = await _store.getOutboxEntry(
                  entityId: claimed.entityId,
                );
                if (stillPending == null) {
                  final remoteLatest = await _gateway.fetchPublicationById(
                    claimed.entityId,
                  );
                  if (remoteLatest != null) {
                    if (remoteLatest.isDeleted) {
                      await _store.applyRemoteTombstoneOrPurgeIfClean(
                        publicationId: claimed.entityId,
                        serverRevision: remoteLatest.serverRevision,
                        deletedAtUtc: remoteLatest.deletedAtUtc,
                        syncedAtUtc: rpcResp.serverNowUtc,
                      );
                    } else {
                      await _store.applyRemotePublicationIfClean(
                        remoteItem: remoteLatest.toDomainItem(),
                        serverRevision: remoteLatest.serverRevision,
                        syncedAtUtc: rpcResp.serverNowUtc,
                      );
                    }
                  }
                }
              }
              appliedCount++;

            case PublicationRpcOutcome.appliedTombstone:
            case PublicationRpcOutcome.alreadyDeleted:
              final localBeforeTombstone = await _store.getPublicationById(
                claimed.entityId,
                includeDeleted: true,
              );
              final photoToClean =
                  rpcResp.previousPhotoPath ??
                  localBeforeTombstone?.remotePhotoPath;

              final effectiveRev =
                  rpcResp.appliedServerRevision ??
                  rpcResp.currentServerRevision ??
                  (localBeforeTombstone != null &&
                          localBeforeTombstone.baseServerRevision > 0
                      ? localBeforeTombstone.baseServerRevision
                      : 1);

              await _store.completeOutboxTombstoneCas(
                outboxId: claimed.id,
                claimToken: claimToken,
                effectiveServerRevision: effectiveRev,
                deletedAtUtc: rpcResp.deletedAtUtc ?? rpcResp.serverNowUtc,
                syncedAtUtc: rpcResp.serverNowUtc,
              );

              if (photoToClean != null &&
                  isValidCanonicalStoragePhotoPath(
                    photoToClean,
                    expectedOwnerId: ownerId,
                    expectedPublicationId: claimed.entityId,
                  )) {
                await _store.enqueueStorageCleanup(
                  ownerId: ownerId,
                  ownerAuthSource: 'google_oauth',
                  publicationId: claimed.entityId,
                  objectPath: photoToClean,
                  reason: StorageCleanupReason.tombstone,
                  nowUtc: rpcResp.serverNowUtc,
                );
              }

              final orphanUploaded = payload['photo_uploaded_path'] as String?;
              if (orphanUploaded != null &&
                  orphanUploaded != photoToClean &&
                  isValidCanonicalStoragePhotoPath(
                    orphanUploaded,
                    expectedOwnerId: ownerId,
                    expectedPublicationId: claimed.entityId,
                  )) {
                await _store.enqueueStorageCleanup(
                  ownerId: ownerId,
                  ownerAuthSource: 'google_oauth',
                  publicationId: claimed.entityId,
                  objectPath: orphanUploaded,
                  reason: StorageCleanupReason.photoRemoved,
                  nowUtc: rpcResp.serverNowUtc,
                );
              }
              tombstonedCount++;

            case PublicationRpcOutcome.conflictVersion:
              // CERO borrados de Storage ante conflicto de versión (T-STG-01).
              final remoteRow = await _gateway.fetchPublicationById(
                claimed.entityId,
              );
              if (remoteRow != null && remoteRow.isDeleted) {
                await _store.recordOutboxFailureCas(
                  outboxId: claimed.id,
                  claimToken: claimToken,
                  nextStatus: SyncOutboxStatus.conflictPaused,
                  errorMessage: 'CONFLICT_DELETED_REMOTE: la publicación fue eliminada remotamente.',
                  nowUtc: rpcResp.serverNowUtc,
                );
                conflictPausedCount++;
                break;
              }

              final latestServerRev =
                  remoteRow?.serverRevision ?? rpcResp.currentServerRevision;
              if (latestServerRev != null &&
                  latestServerRev >= 1 &&
                  claimed.conflictRebaseCount < kMaxConflictRebases) {
                final rebased = await _store.rebaseOutboxAfterConflictCas(
                  outboxId: claimed.id,
                  claimToken: claimToken,
                  newBaseServerRevision: latestServerRev,
                  newMutationId: _uuid.v4(),
                  reasonMessage:
                      'Rebase automático #${claimed.conflictRebaseCount + 1} hacia rev=$latestServerRev',
                  nowUtc: rpcResp.serverNowUtc,
                );
                if (rebased) {
                  rebasedCount++;
                  break;
                }
              }

              await _store.recordOutboxFailureCas(
                outboxId: claimed.id,
                claimToken: claimToken,
                nextStatus: SyncOutboxStatus.conflictPaused,
                errorMessage:
                    'CONFLICT_MAX_REBASES_EXCEEDED: límite de $kMaxConflictRebases rebases alcanzado (rev=${latestServerRev ?? "?"}).',
                nowUtc: rpcResp.serverNowUtc,
              );
              conflictPausedCount++;

            case PublicationRpcOutcome.conflictDeleted:
            case PublicationRpcOutcome.conflictMissing:
              await _store.recordOutboxFailureCas(
                outboxId: claimed.id,
                claimToken: claimToken,
                nextStatus: SyncOutboxStatus.conflictPaused,
                errorMessage: '${rpcResp.outcome.wireValue}: conflicto remoto.',
                nowUtc: rpcResp.serverNowUtc,
              );
              conflictPausedCount++;

            case PublicationRpcOutcome.clockSkewRejected:
            case PublicationRpcOutcome.expiredMutation:
              await _store.recordOutboxFailureCas(
                outboxId: claimed.id,
                claimToken: claimToken,
                nextStatus: SyncOutboxStatus.reconcileRequired,
                errorMessage:
                    '${rpcResp.outcome.wireValue}: calibración actualizada; requiere reconcileExpiredPublication.',
                nowUtc: rpcResp.serverNowUtc,
              );
              reconcileRequiredCount++;
          }
        } catch (rawError) {
          final syncErr = PublicationSyncException.fromError(rawError);
          final nowErr = _clockCalibrator.estimatedServerNowUtc();

          if (syncErr.kind == PublicationSyncErrorKind.unauthenticated) {
            await _store.recordOutboxFailureCas(
              outboxId: claimed.id,
              claimToken: claimToken,
              nextStatus: SyncOutboxStatus.retryWait,
              errorMessage: syncErr.message,
              nextRetryAtUtc: nowErr.add(const Duration(seconds: 30)),
              incrementAttempts: !rpcDispatchedThisClaim,
              nowUtc: nowErr,
            );
            retryScheduledCount++;
            break;
          }

          if (syncErr.isTransient) {
            final currentEntry = await _store.getOutboxEntryById(claimed.id);
            final attempts = rpcDispatchedThisClaim
                ? (currentEntry?.attempts ?? (claimed.attempts + 1))
                : ((currentEntry?.attempts ?? claimed.attempts) + 1);
            await _store.recordOutboxFailureCas(
              outboxId: claimed.id,
              claimToken: claimToken,
              nextStatus: SyncOutboxStatus.retryWait,
              errorMessage: syncErr.message,
              nextRetryAtUtc: nowErr.add(_computeBackoff(attempts)),
              incrementAttempts: !rpcDispatchedThisClaim,
              nowUtc: nowErr,
            );
            retryScheduledCount++;
          } else {
            await _store.recordOutboxFailureCas(
              outboxId: claimed.id,
              claimToken: claimToken,
              nextStatus: SyncOutboxStatus.failedPermanent,
              errorMessage: syncErr.message,
              incrementAttempts: !rpcDispatchedThisClaim,
              nowUtc: nowErr,
            );
            failedPermanentCount++;
          }
        }
      }
    } finally {
      _drainingOutbox = false;
    }

    await _store.syncMatchNotifications();
    return OutboxDrainSummary(
      appliedCount: appliedCount,
      tombstonedCount: tombstonedCount,
      rebasedCount: rebasedCount,
      conflictPausedCount: conflictPausedCount,
      reconcileRequiredCount: reconcileRequiredCount,
      retryScheduledCount: retryScheduledCount,
      failedPermanentCount: failedPermanentCount,
    );
  }

  /// Reconcilia una publicación bloqueada en `reconcile_required` tras vencer
  /// la ventana cooperativa de 14 días o la retención de 30 días del servidor,
  /// sin mutar jamás `first_dispatched_at` de la mutación original.
  Future<ExpiredReconciliationResult> reconcileExpiredPublication(
    String publicationId, {
    ExpiredReconciliationStrategy strategy =
        ExpiredReconciliationStrategy.autoSafe,
    UserProfile? activeProfile,
  }) async {
    if (!isValidUuid(publicationId)) {
      throw ArgumentError.value(
        publicationId,
        'publicationId',
        'publicationId debe ser un UUID válido.',
      );
    }
    final profile = _resolveEligibleAuthenticatedProfile(activeProfile);
    if (profile == null) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.unauthenticated,
        message:
            'Se requiere sesión autenticada para reconciliar la publicación.',
      );
    }
    await handleSessionChanged(profile);

    final entry = await _store.getOutboxEntry(entityId: publicationId);
    if (entry == null) {
      throw StateError(
        'No existe operación pendiente en sync_outbox para $publicationId.',
      );
    }

    final referenceNow = _clockCalibrator.estimatedServerNowUtc();
    final within30Days = entry.firstDispatchedAt == null
        ? true
        : referenceNow.difference(entry.firstDispatchedAt!) <=
              kServerMutationRetentionWindow;

    final remote = await _gateway.fetchPublicationById(publicationId);

    // 1. Si el servidor conserva last_mutation_id == entry.mutationId, la mutación
    //    incierta SÍ se aplicó antes de la desconexión: cerrar sin reenviar.
    if (remote != null &&
        remote.lastMutationId != null &&
        remote.lastMutationId == entry.mutationId.trim().toLowerCase()) {
      await _store.applyExpiredReconciliationDecision(
        publicationId: publicationId,
        expectedOutboxId: entry.id,
        mode: 'adopt_remote',
        remoteActiveItem: remote.isDeleted ? null : remote.toDomainItem(),
        verifiedServerRevision: remote.serverRevision,
        remoteDeletedAtUtc: remote.deletedAtUtc,
        nowUtc: referenceNow,
      );
      await _store.syncMatchNotifications();
      return ExpiredReconciliationResult(
        outcome: ExpiredReconciliationOutcome.alreadyAppliedOnServer,
        withinServer30DayRetention: within30Days,
        verifiedServerRevision: remote.serverRevision,
      );
    }

    // 2. Estrategia explícita de adoptar el estado actual del servidor.
    if (strategy == ExpiredReconciliationStrategy.adoptServerState) {
      await _store.applyExpiredReconciliationDecision(
        publicationId: publicationId,
        expectedOutboxId: entry.id,
        mode: 'adopt_remote',
        remoteActiveItem: (remote != null && !remote.isDeleted)
            ? remote.toDomainItem()
            : null,
        verifiedServerRevision: remote?.serverRevision,
        remoteDeletedAtUtc: remote?.deletedAtUtc,
        nowUtc: referenceNow,
      );
      await _enqueueOrphanUploadIfUnused(
        entry: entry,
        ownerId: profile.id.trim().toLowerCase(),
        remotePhotoPath: remote?.photoPath,
        nowUtc: referenceNow,
      );
      await _store.syncMatchNotifications();
      return ExpiredReconciliationResult(
        outcome: ExpiredReconciliationOutcome.adoptedServerState,
        withinServer30DayRetention: within30Days,
        verifiedServerRevision: remote?.serverRevision,
      );
    }

    // 3. Si el servidor tiene un tombstone terminal:
    if (remote != null && remote.isDeleted) {
      if (entry.desiredOperation == SyncOutboxOperation.delete) {
        await _store.applyExpiredReconciliationDecision(
          publicationId: publicationId,
          expectedOutboxId: entry.id,
          mode: 'adopt_remote',
          verifiedServerRevision: remote.serverRevision,
          remoteDeletedAtUtc: remote.deletedAtUtc,
          nowUtc: referenceNow,
        );
        await _store.syncMatchNotifications();
        return ExpiredReconciliationResult(
          outcome: ExpiredReconciliationOutcome.adoptedServerState,
          withinServer30DayRetention: within30Days,
          verifiedServerRevision: remote.serverRevision,
        );
      }

      // Un upsert no puede reactivar un tombstone terminal (005 TOMBSTONE_TERMINAL).
      await _store.applyExpiredReconciliationDecision(
        publicationId: publicationId,
        expectedOutboxId: entry.id,
        mode: 'conflict_paused',
        verifiedServerRevision: remote.serverRevision,
        statusReason: 'TOMBSTONE_TERMINAL: la publicación ya fue eliminada en el servidor.',
        nowUtc: referenceNow,
      );
      return ExpiredReconciliationResult(
        outcome: ExpiredReconciliationOutcome.pausedOnConflict,
        withinServer30DayRetention: within30Days,
        verifiedServerRevision: remote.serverRevision,
      );
    }

    final remoteRev = remote?.serverRevision ?? 0;
    final remoteUnchangedSinceBase = remoteRev == entry.baseServerRevision;

    // 4. En modo autoSafe, si la revisión del servidor avanzó por otra mutación M2
    //    (especialmente tras >30d cuando el log pudo podarse), NO sobrescribir:
    //    pausar en conflict_paused conservando first_dispatched_at intacto.
    if (strategy == ExpiredReconciliationStrategy.autoSafe &&
        !remoteUnchangedSinceBase) {
      await _store.applyExpiredReconciliationDecision(
        publicationId: publicationId,
        expectedOutboxId: entry.id,
        mode: 'conflict_paused',
        verifiedServerRevision: remote?.serverRevision,
        statusReason:
            'RECONCILE_CONFLICT_DETECTED: el servidor avanzó a rev=$remoteRev durante la desconexión.',
        nowUtc: referenceNow,
      );
      return ExpiredReconciliationResult(
        outcome: ExpiredReconciliationOutcome.pausedOnConflict,
        withinServer30DayRetention: within30Days,
        verifiedServerRevision: remote?.serverRevision,
      );
    }

    // 5. Sin cambios remotos concurrentes (autoSafe) o por decisión explícita
    //    reissueLocalOnRemoteBase: emitir un NUEVO mutation_id sobre remoteRev.
    final freshMutationId = _uuid.v4();
    await _store.applyExpiredReconciliationDecision(
      publicationId: publicationId,
      expectedOutboxId: entry.id,
      mode: 'reissue_new',
      verifiedServerRevision: remoteRev,
      newMutationId: freshMutationId,
      nowUtc: referenceNow,
    );
    return ExpiredReconciliationResult(
      outcome: ExpiredReconciliationOutcome.reissuedWithNewMutationId,
      withinServer30DayRetention: within30Days,
      verifiedServerRevision: remoteRev,
      newMutationId: freshMutationId,
    );
  }

  Future<void> _enqueueOrphanUploadIfUnused({
    required SyncOutboxEntry entry,
    required String ownerId,
    required String? remotePhotoPath,
    required DateTime nowUtc,
  }) async {
    final orphan = entry.decodedPayload['photo_uploaded_path'] as String?;
    if (orphan != null &&
        orphan != remotePhotoPath &&
        isValidCanonicalStoragePhotoPath(
          orphan,
          expectedOwnerId: ownerId,
          expectedPublicationId: entry.entityId,
        )) {
      await _store.enqueueStorageCleanup(
        ownerId: ownerId,
        ownerAuthSource: 'google_oauth',
        publicationId: entry.entityId,
        objectPath: orphan,
        reason: StorageCleanupReason.photoRemoved,
        nowUtc: nowUtc,
      );
    }
  }

  /// Consulta el estado remoto autoritativo de una publicación en conflicto
  /// para mostrar contexto seguro al usuario antes de decidir.
  Future<RemotePublicationRecord?> fetchRemotePublicationForResolution(
    String publicationId, {
    UserProfile? activeProfile,
  }) async {
    if (!isValidUuid(publicationId)) return null;
    final profile = _resolveEligibleAuthenticatedProfile(activeProfile);
    if (profile == null) return null;
    await handleSessionChanged(profile);
    return _gateway.fetchPublicationById(publicationId);
  }

  /// Resuelve explícitamente una publicación pausada en `conflict_paused` (o en
  /// `reconcile_required`) respetando el contrato del servidor:
  /// - Permite adoptar el estado actual del servidor (activo, tombstone o ausente).
  /// - Permite reenviar cambios locales sobre la `server_revision` actual solo si
  ///   el registro no tiene un tombstone terminal remoto (`005 TOMBSTONE_TERMINAL`).
  Future<ExpiredReconciliationResult> resolveConflictPausedPublication(
    String publicationId, {
    required ExpiredReconciliationStrategy strategy,
    UserProfile? activeProfile,
  }) async {
    if (strategy == ExpiredReconciliationStrategy.autoSafe) {
      return reconcileExpiredPublication(
        publicationId,
        strategy: strategy,
        activeProfile: activeProfile,
      );
    }
    if (!isValidUuid(publicationId)) {
      throw ArgumentError.value(
        publicationId,
        'publicationId',
        'publicationId debe ser un UUID válido.',
      );
    }
    final profile = _resolveEligibleAuthenticatedProfile(activeProfile);
    if (profile == null) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.unauthenticated,
        message: 'Se requiere sesión autenticada para resolver el conflicto.',
      );
    }
    await handleSessionChanged(profile);

    final entry = await _store.getOutboxEntry(entityId: publicationId);
    if (entry == null) {
      throw StateError(
        'No existe operación en conflicto en sync_outbox para $publicationId.',
      );
    }

    final referenceNow = _clockCalibrator.estimatedServerNowUtc();
    final within30Days = entry.firstDispatchedAt == null
        ? true
        : referenceNow.difference(entry.firstDispatchedAt!) <=
              kServerMutationRetentionWindow;
    final remote = await _gateway.fetchPublicationById(publicationId);
    final ownerId = profile.id.trim().toLowerCase();

    if (strategy == ExpiredReconciliationStrategy.adoptServerState) {
      await _store.applyExpiredReconciliationDecision(
        publicationId: publicationId,
        expectedOutboxId: entry.id,
        mode: 'adopt_remote',
        remoteActiveItem: (remote != null && !remote.isDeleted)
            ? remote.toDomainItem()
            : null,
        verifiedServerRevision: remote?.serverRevision,
        remoteDeletedAtUtc: remote?.deletedAtUtc,
        nowUtc: referenceNow,
      );
      await _enqueueOrphanUploadIfUnused(
        entry: entry,
        ownerId: ownerId,
        remotePhotoPath: remote?.photoPath,
        nowUtc: referenceNow,
      );
      await _store.syncMatchNotifications();
      return ExpiredReconciliationResult(
        outcome: ExpiredReconciliationOutcome.adoptedServerState,
        withinServer30DayRetention: within30Days,
        verifiedServerRevision: remote?.serverRevision,
      );
    }

    // reissueLocalOnRemoteBase: jamás reactivar un tombstone terminal remoto.
    if (remote != null && remote.isDeleted) {
      if (entry.desiredOperation == SyncOutboxOperation.delete) {
        await _store.applyExpiredReconciliationDecision(
          publicationId: publicationId,
          expectedOutboxId: entry.id,
          mode: 'adopt_remote',
          verifiedServerRevision: remote.serverRevision,
          remoteDeletedAtUtc: remote.deletedAtUtc,
          nowUtc: referenceNow,
        );
        await _enqueueOrphanUploadIfUnused(
          entry: entry,
          ownerId: ownerId,
          remotePhotoPath: null,
          nowUtc: referenceNow,
        );
        await _store.syncMatchNotifications();
        return ExpiredReconciliationResult(
          outcome: ExpiredReconciliationOutcome.adoptedServerState,
          withinServer30DayRetention: within30Days,
          verifiedServerRevision: remote.serverRevision,
        );
      }
      await _store.applyExpiredReconciliationDecision(
        publicationId: publicationId,
        expectedOutboxId: entry.id,
        mode: 'conflict_paused',
        verifiedServerRevision: remote.serverRevision,
        statusReason: 'TOMBSTONE_TERMINAL: la publicación ya fue eliminada en el servidor.',
        nowUtc: referenceNow,
      );
      return ExpiredReconciliationResult(
        outcome: ExpiredReconciliationOutcome.pausedOnConflict,
        withinServer30DayRetention: within30Days,
        verifiedServerRevision: remote.serverRevision,
      );
    }

    if (remote == null &&
        entry.desiredOperation == SyncOutboxOperation.delete) {
      await _store.applyExpiredReconciliationDecision(
        publicationId: publicationId,
        expectedOutboxId: entry.id,
        mode: 'adopt_remote',
        nowUtc: referenceNow,
      );
      await _store.syncMatchNotifications();
      return ExpiredReconciliationResult(
        outcome: ExpiredReconciliationOutcome.adoptedServerState,
        withinServer30DayRetention: within30Days,
      );
    }

    final remoteRev = remote?.serverRevision ?? 0;
    final freshMutationId = _uuid.v4();
    await _store.applyExpiredReconciliationDecision(
      publicationId: publicationId,
      expectedOutboxId: entry.id,
      mode: 'reissue_new',
      verifiedServerRevision: remoteRev,
      newMutationId: freshMutationId,
      nowUtc: referenceNow,
    );
    return ExpiredReconciliationResult(
      outcome: ExpiredReconciliationOutcome.reissuedWithNewMutationId,
      withinServer30DayRetention: within30Days,
      verifiedServerRevision: remoteRev,
      newMutationId: freshMutationId,
    );
  }

  /// Ejecuta el pull incremental con cursor aislado por `<user_uuid>`,
  /// solapamiento de 60 segundos y paginación de 50 registros protegiendo
  /// cualquier cambio local pendiente o en conflicto.
  Future<IncrementalPullSummary> pullIncrementalChanges({
    UserProfile? activeProfile,
  }) async {
    final profile = _resolveEligibleAuthenticatedProfile(activeProfile);
    if (profile == null) {
      return const IncrementalPullSummary(
        pagesFetched: 0,
        recordsFetched: 0,
        appliedCount: 0,
        skippedProtectedCount: 0,
      );
    }
    await handleSessionChanged(profile);
    final userId = profile.id.trim().toLowerCase();

    final previousCursor = await _store.getUserSyncCursor(userId);
    final overlapStartUtc = previousCursor?.subtract(kIncrementalPullOverlap);
    final syncTimestamp = _clockCalibrator.estimatedServerNowUtc();

    var offset = 0;
    var pagesFetched = 0;
    var recordsFetched = 0;
    var appliedCount = 0;
    var skippedProtectedCount = 0;
    DateTime? maxUpdatedAtUtc = previousCursor;

    while (true) {
      final page = await _gateway.fetchIncrementalPublicationsPage(
        updatedAtOnOrAfterUtc: overlapStartUtc,
        limit: kIncrementalPullPageSize,
        offset: offset,
      );
      pagesFetched++;
      recordsFetched += page.length;

      for (final record in page) {
        if (maxUpdatedAtUtc == null ||
            record.updatedAtUtc.isAfter(maxUpdatedAtUtc)) {
          maxUpdatedAtUtc = record.updatedAtUtc;
        }

        bool applied;
        if (record.isDeleted) {
          final existingLocal = await _store.getPublicationById(
            record.id,
            includeDeleted: true,
          );
          if (existingLocal == null) {
            continue;
          }
          applied = await _store.applyRemoteTombstoneOrPurgeIfClean(
            publicationId: record.id,
            serverRevision: record.serverRevision,
            deletedAtUtc: record.deletedAtUtc,
            syncedAtUtc: syncTimestamp,
          );
        } else {
          applied = await _store.applyRemotePublicationIfClean(
            remoteItem: record.toDomainItem(),
            serverRevision: record.serverRevision,
            syncedAtUtc: syncTimestamp,
          );
        }

        if (applied) {
          appliedCount++;
        } else {
          skippedProtectedCount++;
        }
      }

      if (page.length < kIncrementalPullPageSize) {
        break;
      }
      offset += kIncrementalPullPageSize;
    }

    if (maxUpdatedAtUtc != null) {
      await _store.saveUserSyncCursor(userId, maxUpdatedAtUtc);
    }
    if (appliedCount > 0) {
      await _store.syncMatchNotifications();
    }

    return IncrementalPullSummary(
      pagesFetched: pagesFetched,
      recordsFetched: recordsFetched,
      appliedCount: appliedCount,
      skippedProtectedCount: skippedProtectedCount,
      usedOverlapStartUtc: overlapStartUtc,
      updatedCursorUtc: maxUpdatedAtUtc,
    );
  }

  /// Determina si corresponde ejecutar el resumen completo para [userId]:
  /// - Inicial (`lastFullSummaryAt == null`),
  /// - Al reanudar la aplicación (`trigger == SyncTrigger.appResumed`),
  /// - Cada 15 minutos (`>= kPeriodicFullSummaryInterval`).
  Future<bool> shouldRunFullSummary(
    String userId, {
    SyncTrigger trigger = SyncTrigger.manual,
  }) async {
    ensureRemoteEligibleOwnerId(userId);
    if (trigger == SyncTrigger.initial || trigger == SyncTrigger.appResumed) {
      return true;
    }
    final lastRun = await _store.getLastFullSummaryAt(userId);
    if (lastRun == null) return true;
    final elapsed = _clockCalibrator.estimatedServerNowUtc().difference(
      lastRun,
    );
    return elapsed >= kPeriodicFullSummaryInterval;
  }

  /// Ejecuta la reconciliación de resumen completo paginando de 200 en 200
  /// `(id, updated_at, deleted_at, server_revision)` y protegiendo filas con
  /// cambios locales pendientes (`sync_outbox` / `sync_status != synced`) o `dev-*`.
  Future<FullSummaryReconciliationResult> runFullSummaryReconciliation({
    UserProfile? activeProfile,
    SyncTrigger trigger = SyncTrigger.manual,
    bool force = false,
  }) async {
    final profile = _resolveEligibleAuthenticatedProfile(activeProfile);
    if (profile == null) {
      return const FullSummaryReconciliationResult(executed: false);
    }
    await handleSessionChanged(profile);
    final userId = profile.id.trim().toLowerCase();

    if (!force && !(await shouldRunFullSummary(userId, trigger: trigger))) {
      return const FullSummaryReconciliationResult(executed: false);
    }

    final syncTimestamp = _clockCalibrator.estimatedServerNowUtc();
    final remoteSummaries = <String, RemotePublicationSummary>{};
    var offset = 0;
    var summaryPagesFetched = 0;

    while (true) {
      final page = await _gateway.fetchPublicationSummariesPage(
        limit: kSummaryPageSize,
        offset: offset,
      );
      summaryPagesFetched++;
      for (final summary in page) {
        remoteSummaries[summary.id] = summary;
      }
      if (page.length < kSummaryPageSize) {
        break;
      }
      offset += kSummaryPageSize;
    }

    final localItems = await _store.listPublications(includeDeleted: true);
    final localById = <String, LostFoundItem>{
      for (final item in localItems) item.id.trim().toLowerCase(): item,
    };
    final outboxEntries = await _store.listOutboxEntries();
    final protectedIds = outboxEntries
        .where((e) => e.entityType == 'publication')
        .map((e) => e.entityId.trim().toLowerCase())
        .toSet();

    var missingOrOutdatedApplied = 0;
    var tombstonedOrPurgedApplied = 0;
    var protectedLocalSkipped = 0;
    final idsToFetch = <String>[];

    for (final entry in remoteSummaries.entries) {
      final id = entry.key;
      final summary = entry.value;
      final local = localById[id];

      if (protectedIds.contains(id) ||
          (local != null &&
              !isLocalDevProfileOrId(userId: local.ownerId) &&
              local.syncStatus != PublicationSyncStatus.synced)) {
        protectedLocalSkipped++;
        continue;
      }

      if (summary.isDeleted) {
        if (local != null && !local.isDeleted) {
          final tombstoned = await _store.applyRemoteTombstoneOrPurgeIfClean(
            publicationId: id,
            serverRevision: summary.serverRevision,
            deletedAtUtc: summary.deletedAtUtc,
            syncedAtUtc: syncTimestamp,
          );
          if (tombstoned) tombstonedOrPurgedApplied++;
        }
        continue;
      }

      if (local == null ||
          local.isDeleted ||
          summary.serverRevision > local.baseServerRevision ||
          summary.updatedAtUtc.isAfter(local.updatedAt.toUtc())) {
        idsToFetch.add(id);
      }
    }

    for (var i = 0; i < idsToFetch.length; i += kIncrementalPullPageSize) {
      final end = (i + kIncrementalPullPageSize < idsToFetch.length)
          ? i + kIncrementalPullPageSize
          : idsToFetch.length;
      final batchIds = idsToFetch.sublist(i, end);
      final fetchedRecords = await _gateway.fetchPublicationsByIds(batchIds);
      for (final record in fetchedRecords) {
        if (record.isDeleted) continue;
        final ok = await _store.applyRemotePublicationIfClean(
          remoteItem: record.toDomainItem(),
          serverRevision: record.serverRevision,
          syncedAtUtc: syncTimestamp,
        );
        if (ok) {
          missingOrOutdatedApplied++;
        } else {
          protectedLocalSkipped++;
        }
      }
    }

    // Purgar publicaciones locales sincronizadas que desaparecieron por completo
    // en el servidor (por ejemplo, baja de cuenta en auth.users con cascada),
    // respetando siempre perfiles dev-* y cambios locales no sincronizados.
    for (final local in localItems) {
      final normId = local.id.trim().toLowerCase();
      if (isLocalDevProfileOrId(userId: local.ownerId) ||
          !isValidUuid(normId)) {
        continue;
      }
      if (protectedIds.contains(normId) ||
          local.syncStatus != PublicationSyncStatus.synced) {
        continue;
      }
      if (!remoteSummaries.containsKey(normId)) {
        final purged = await _store.applyRemoteTombstoneOrPurgeIfClean(
          publicationId: local.id,
          purgeRow: true,
          syncedAtUtc: syncTimestamp,
        );
        if (purged) tombstonedOrPurgedApplied++;
      }
    }

    await _store.saveLastFullSummaryAt(
      userId,
      _clockCalibrator.estimatedServerNowUtc(),
    );
    if (missingOrOutdatedApplied > 0 || tombstonedOrPurgedApplied > 0) {
      await _store.syncMatchNotifications();
    }

    return FullSummaryReconciliationResult(
      executed: true,
      summaryPagesFetched: summaryPagesFetched,
      remoteSummariesInspected: remoteSummaries.length,
      missingOrOutdatedApplied: missingOrOutdatedApplied,
      tombstonedOrPurgedApplied: tombstonedOrPurgedApplied,
      protectedLocalSkipped: protectedLocalSkipped,
    );
  }

  /// Drena de forma idempotente `storage_cleanup_queue` para el propietario
  /// autenticado únicamente cuando ninguna publicación activa ni mutación pendiente
  /// referencia ya el objeto remoto (`200` y `404` se tratan como completados).
  Future<StorageCleanupDrainSummary> drainStorageCleanupQueue({
    UserProfile? activeProfile,
    int maxTasks = 50,
  }) async {
    if (_drainingCleanup) return const StorageCleanupDrainSummary();
    final profile = _resolveEligibleAuthenticatedProfile(activeProfile);
    if (profile == null) return const StorageCleanupDrainSummary();

    _drainingCleanup = true;
    var completedCount = 0;
    var retryScheduledCount = 0;
    var failedPermanentCount = 0;
    var deferredActiveReferenceCount = 0;

    try {
      await handleSessionChanged(profile);
      if (!_recoveredStartupWork) {
        _drainingCleanup = false;
        await recoverInterruptedWork();
        _drainingCleanup = true;
      }

      final ownerId = profile.id.trim().toLowerCase();

      for (var step = 0; step < maxTasks; step++) {
        final now = _clockCalibrator.estimatedServerNowUtc();
        final task = await _store.claimNextReadyStorageCleanupTaskCas(
          ownerId: ownerId,
          nowUtc: now,
        );
        if (task == null) break;

        // Defensa extra: jamás eliminar objetos de otro propietario.
        if (task.ownerId.trim().toLowerCase() != ownerId) {
          await _store.recordStorageCleanupFailure(
            id: task.id,
            nextStatus: StorageCleanupStatus.failedPermanent,
            errorMessage: 'FORBIDDEN_FOREIGN_STORAGE_OBJECT',
            nowUtc: now,
          );
          failedPermanentCount++;
          continue;
        }

        // Nunca eliminar un archivo que aún sea referenciado por una publicación
        // local activa o por un upsert pendiente sin confirmar.
        if (await _store.isStorageObjectReferencedLocally(task.objectPath)) {
          await _store.recordStorageCleanupFailure(
            id: task.id,
            nextStatus: StorageCleanupStatus.retryWait,
            errorMessage: 'DEFERRED_ACTIVE_REFERENCE: el objeto aún está referenciado localmente.',
            nextRetryAtUtc: now.add(const Duration(seconds: 30)),
            nowUtc: now,
          );
          deferredActiveReferenceCount++;
          continue;
        }

        try {
          final outcome = await _gateway.deleteStorageObject(
            bucketId: task.bucketId,
            objectPath: task.objectPath,
          );
          if (outcome == StorageDeleteOutcome.deleted ||
              outcome == StorageDeleteOutcome.alreadyMissing) {
            await _store.completeStorageCleanupTask(task.id);
            completedCount++;
          }
        } catch (rawError) {
          final syncErr = PublicationSyncException.fromError(rawError);
          final nextAttempt = task.attempts + 1;

          if (syncErr.isTransient && nextAttempt < kMaxStorageCleanupAttempts) {
            await _store.recordStorageCleanupFailure(
              id: task.id,
              nextStatus: StorageCleanupStatus.retryWait,
              errorMessage: syncErr.message,
              nextRetryAtUtc: now.add(_computeBackoff(nextAttempt)),
              nowUtc: now,
            );
            retryScheduledCount++;
          } else if (syncErr.kind == PublicationSyncErrorKind.unauthenticated) {
            await _store.recordStorageCleanupFailure(
              id: task.id,
              nextStatus: StorageCleanupStatus.retryWait,
              errorMessage: syncErr.message,
              nextRetryAtUtc: now.add(const Duration(seconds: 30)),
              nowUtc: now,
            );
            retryScheduledCount++;
            break;
          } else {
            await _store.recordStorageCleanupFailure(
              id: task.id,
              nextStatus: StorageCleanupStatus.failedPermanent,
              errorMessage: syncErr.message,
              nowUtc: now,
            );
            failedPermanentCount++;
          }
        }
      }
    } finally {
      _drainingCleanup = false;
    }

    return StorageCleanupDrainSummary(
      completedCount: completedCount,
      retryScheduledCount: retryScheduledCount,
      failedPermanentCount: failedPermanentCount,
      deferredActiveReferenceCount: deferredActiveReferenceCount,
    );
  }

  /// Ejecuta un ciclo coordinado completo: drenaje de `sync_outbox`, limpieza
  /// diferida de Storage, pull incremental y resumen completo según programación.
  Future<SyncCycleSummary> runSyncCycle({
    UserProfile? activeProfile,
    SyncTrigger trigger = SyncTrigger.manual,
  }) async {
    final outboxRes = await drainOutbox(activeProfile: activeProfile);
    final cleanupRes = await drainStorageCleanupQueue(
      activeProfile: activeProfile,
    );
    final pullRes = await pullIncrementalChanges(activeProfile: activeProfile);
    final summaryRes = await runFullSummaryReconciliation(
      activeProfile: activeProfile,
      trigger: trigger,
    );
    return SyncCycleSummary(
      outbox: outboxRes,
      cleanup: cleanupRes,
      incrementalPull: pullRes,
      fullSummary: summaryRes,
    );
  }
}

enum ResolvedPhotoStatus {
  localFile,
  cachedFile,
  none,
  offlineUnavailable,
  missingRemote,
  forbidden,
  error,
}

class ResolvedPhotoResult extends Equatable {
  const ResolvedPhotoResult({
    required this.status,
    this.file,
    this.remoteObjectPath,
    this.message,
  });

  final ResolvedPhotoStatus status;
  final File? file;
  final String? remoteObjectPath;
  final String? message;

  bool get hasRenderableFile =>
      file != null &&
      (status == ResolvedPhotoStatus.localFile ||
          status == ResolvedPhotoStatus.cachedFile);

  @override
  List<Object?> get props => [status, file?.path, remoteObjectPath, message];
}

/// Servicio Offline-First para visualización de fotografías del bucket privado
/// `publication-photos`:
/// - Prioriza `local_photo_path` cuando el archivo local existe.
/// - Mantiene caché persistente en disco por `remote_photo_path` para lectura offline.
/// - Descarga bajo sesión autenticada verificando magic bytes y escritura atómica.
/// - Administra caché en memoria de URLs firmadas con renovación automática por
///   expiración e invalidación estricta al cambiar o cerrar sesión.
class PublicationPhotoService {
  PublicationPhotoService({
    required this.gateway,
    this.cacheDirectoryProvider,
    DateTime Function()? clockUtc,
    this.signedUrlTtlSeconds = 300,
    this.signedUrlRefreshMargin = const Duration(seconds: 45),
  }) : _clockUtc = clockUtc ?? (() => DateTime.now().toUtc());

  final PublicationSyncGateway gateway;
  final Future<Directory> Function()? cacheDirectoryProvider;
  final DateTime Function() _clockUtc;
  final int signedUrlTtlSeconds;
  final Duration signedUrlRefreshMargin;

  final Map<String, SignedPhotoUrlResult> _signedUrlCache =
      <String, SignedPhotoUrlResult>{};
  String? _sessionUserId;
  Future<Directory>? _resolvedCacheDirFuture;

  void clearForSessionChange(String? userId) {
    final normalized = (userId == null || userId.trim().isEmpty)
        ? null
        : userId.trim().toLowerCase();
    if (_sessionUserId == normalized && normalized != null) {
      return;
    }
    _sessionUserId = normalized;
    _signedUrlCache.clear();
  }

  /// Limpia la caché en memoria de URLs firmadas (útil al forzar renovación o cerrar sesión).
  void clearSignedUrlCache() => _signedUrlCache.clear();

  /// Elimina los archivos cacheados en disco dentro de `publication_photo_cache/`
  /// e invalida las URLs firmadas en memoria (cierre o cambio de cuenta).
  Future<int> clearDiskCache() async {
    _signedUrlCache.clear();
    try {
      final dir = await _ensureCacheDirectory();
      if (!await dir.exists()) return 0;
      var deleted = 0;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File) {
          try {
            await entity.delete();
            deleted++;
          } catch (_) {}
        }
      }
      return deleted;
    } catch (_) {
      return 0;
    }
  }

  /// Obtiene una URL firmada vigente para [objectPath], reutilizándola mientras
  /// no esté vencida ni dentro de [signedUrlRefreshMargin], y renovándola
  /// automáticamente en caso contrario o cuando [forceRefresh] es verdadero.
  Future<SignedPhotoUrlResult> getSignedUrlForObject(
    String objectPath, {
    bool forceRefresh = false,
  }) async {
    if (!isValidCanonicalStoragePhotoPath(objectPath)) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.invalidPayload,
        message: 'Ruta remota de fotografía inválida.',
        sqlStateOrStatus: '400',
      );
    }
    if (!gateway.hasActiveSession) {
      throw const PublicationSyncException(
        kind: PublicationSyncErrorKind.unauthenticated,
        message:
            'Se requiere sesión autenticada activa para obtener URL firmada.',
      );
    }
    final activeUid = gateway.authenticatedUser?.id.trim().toLowerCase();
    if (_sessionUserId != activeUid) {
      clearForSessionChange(activeUid);
    }

    final nowUtc = _clockUtc().toUtc();
    final cached = _signedUrlCache[objectPath];
    if (!forceRefresh &&
        cached != null &&
        cached.isValidAt(nowUtc, refreshMargin: signedUrlRefreshMargin)) {
      return cached;
    }

    final fresh = await gateway.createSignedPhotoUrl(
      bucketId: kPublicationPhotosBucketId,
      objectPath: objectPath,
      expiresInSeconds: signedUrlTtlSeconds,
    );
    _signedUrlCache[objectPath] = fresh;
    return fresh;
  }

  Future<Directory> _ensureCacheDirectory() {
    return _resolvedCacheDirFuture ??= () async {
      final base = cacheDirectoryProvider != null
          ? await cacheDirectoryProvider!()
          : await getApplicationSupportDirectory();
      final dir = Directory(p.join(base.path, 'publication_photo_cache'));
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    }();
  }

  static String _compactCacheKey(String objectPath) {
    final bytes = utf8.encode(objectPath);
    var h1 = 0x811c9dc5;
    var h2 = 0x9e3779b9;
    for (final b in bytes) {
      h1 ^= b;
      h1 = (h1 * 0x01000193) & 0xFFFFFFFF;
      h2 = ((h2 << 5) ^ (h2 >> 3) ^ b) & 0xFFFFFFFF;
    }
    var h3 = 0x517cc1b7;
    for (var i = bytes.length - 1; i >= 0; i--) {
      h3 ^= bytes[i];
      h3 = (h3 * 0x85ebca6b) & 0xFFFFFFFF;
    }
    final rawExt = p.extension(objectPath).toLowerCase();
    final ext =
        (rawExt == '.jpg' ||
            rawExt == '.jpeg' ||
            rawExt == '.png' ||
            rawExt == '.webp')
        ? rawExt
        : '.img';
    return '${h1.toRadixString(16).padLeft(8, '0')}'
        '${h2.toRadixString(16).padLeft(8, '0')}'
        '${h3.toRadixString(16).padLeft(8, '0')}_'
        '${bytes.length}$ext';
  }

  Future<File?> getCachedFileIfValid(String objectPath) async {
    if (!isValidCanonicalStoragePhotoPath(objectPath)) return null;
    final dir = await _ensureCacheDirectory();
    final candidate = File(p.join(dir.path, _compactCacheKey(objectPath)));
    if (!await candidate.exists()) return null;
    try {
      final bytes = await candidate.readAsBytes();
      final validation = validatePublicationPhotoBytes(bytes);
      if (!validation.isValid) {
        try {
          await candidate.delete();
        } catch (_) {}
        return null;
      }
      return candidate;
    } catch (_) {
      try {
        await candidate.delete();
      } catch (_) {}
      return null;
    }
  }

  Future<File> _writeValidatedBytesToCache(
    String objectPath,
    Uint8List bytes,
  ) async {
    final validation = validatePublicationPhotoBytes(bytes);
    if (!validation.isValid) {
      throw PublicationSyncException(
        kind: PublicationSyncErrorKind.invalidPayload,
        message: validation.errorMessage ?? 'Archivo de fotografía corrupto.',
      );
    }
    final dir = await _ensureCacheDirectory();
    final target = File(p.join(dir.path, _compactCacheKey(objectPath)));
    final tmp = File(
      '${target.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    await tmp.writeAsBytes(bytes, flush: true);
    if (await target.exists()) {
      await target.delete();
    }
    return tmp.rename(target.path);
  }

  /// Resuelve la fuente visual óptima de fotografía para [item]:
  /// 1. Archivo local vigente (`localPhotoPath`).
  /// 2. Archivo validado en caché local persistente para `remotePhotoPath` (offline).
  /// 3. Descarga autenticada desde el bucket privado `publication-photos` y guardado
  ///    atómico en caché local, manejando `404`, `403`, sin conexión o datos corruptos.
  Future<ResolvedPhotoResult> resolvePhoto(
    LostFoundItem item, {
    bool allowRemoteFetch = true,
  }) async {
    final localPath = item.localPhotoPath;
    if (localPath != null && localPath.trim().isNotEmpty) {
      final localFile = File(localPath);
      if (await localFile.exists()) {
        return ResolvedPhotoResult(
          status: ResolvedPhotoStatus.localFile,
          file: localFile,
          remoteObjectPath: item.remotePhotoPath,
        );
      }
    }

    final remotePath = item.remotePhotoPath;
    if (remotePath == null || !isValidCanonicalStoragePhotoPath(remotePath)) {
      return const ResolvedPhotoResult(status: ResolvedPhotoStatus.none);
    }

    final cachedFile = await getCachedFileIfValid(remotePath);
    if (cachedFile != null) {
      return ResolvedPhotoResult(
        status: ResolvedPhotoStatus.cachedFile,
        file: cachedFile,
        remoteObjectPath: remotePath,
      );
    }

    if (!allowRemoteFetch || !gateway.hasActiveSession) {
      return ResolvedPhotoResult(
        status: ResolvedPhotoStatus.offlineUnavailable,
        remoteObjectPath: remotePath,
        message:
            'Fotografía disponible al recuperar conexión e iniciar sesión.',
      );
    }

    try {
      final bytes = await gateway.downloadStoragePhoto(
        bucketId: kPublicationPhotosBucketId,
        objectPath: remotePath,
      );
      final cached = await _writeValidatedBytesToCache(remotePath, bytes);
      return ResolvedPhotoResult(
        status: ResolvedPhotoStatus.cachedFile,
        file: cached,
        remoteObjectPath: remotePath,
      );
    } catch (rawError) {
      final syncErr = PublicationSyncException.fromError(rawError);
      if (syncErr.sqlStateOrStatus == '404') {
        return ResolvedPhotoResult(
          status: ResolvedPhotoStatus.missingRemote,
          remoteObjectPath: remotePath,
          message: 'Fotografía no disponible en el servidor.',
        );
      }
      if (syncErr.kind == PublicationSyncErrorKind.forbidden) {
        return ResolvedPhotoResult(
          status: ResolvedPhotoStatus.forbidden,
          remoteObjectPath: remotePath,
          message: 'No tienes permisos para acceder a esta fotografía.',
        );
      }
      if (syncErr.isTransient ||
          syncErr.kind == PublicationSyncErrorKind.unauthenticated) {
        return ResolvedPhotoResult(
          status: ResolvedPhotoStatus.offlineUnavailable,
          remoteObjectPath: remotePath,
          message:
              'No fue posible descargar la fotografía sin conexión estable.',
        );
      }
      return ResolvedPhotoResult(
        status: ResolvedPhotoStatus.error,
        remoteObjectPath: remotePath,
        message: 'No se pudo cargar la fotografía en este momento.',
      );
    }
  }
}
