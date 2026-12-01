import 'dart:convert';

import 'package:equatable/equatable.dart';

/// Límite máximo permitido por el bucket privado `publication-photos` (5 MB).
const int kMaxPublicationPhotoBytes = 5 * 1024 * 1024; // 5,242,880 bytes

/// Identificador canónico del bucket privado en Supabase Storage.
const String kPublicationPhotosBucketId = 'publication-photos';

final RegExp _uuidRegExp = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);

final RegExp _safeStorageFileNameRegExp = RegExp(
  r'^[a-zA-Z0-9][a-zA-Z0-9_-]*\.(jpg|jpeg|png|webp)$',
  caseSensitive: false,
);

enum PublicationKind {
  lost('Objeto perdido'),
  found('Objeto encontrado');

  const PublicationKind(this.label);
  final String label;
}

enum PublicationStatus {
  pending('Pendiente'),
  recovered('Recuperado'),
  delivered('Entregado');

  const PublicationStatus(this.label);
  final String label;

  bool get isResolved => this != PublicationStatus.pending;
}

enum PublicationSyncStatus {
  pending('pending'),
  synced('synced'),
  conflict('conflict'),
  reconcileRequired('reconcile_required'),
  error('error');

  const PublicationSyncStatus(this.dbValue);
  final String dbValue;

  static PublicationSyncStatus fromDbValue(String? raw) {
    for (final value in PublicationSyncStatus.values) {
      if (value.dbValue == raw) return value;
    }
    return PublicationSyncStatus.pending;
  }
}

enum SyncOutboxOperation {
  upsert('upsert'),
  delete('delete');

  const SyncOutboxOperation(this.dbValue);
  final String dbValue;

  static SyncOutboxOperation fromDbValue(String raw) {
    for (final value in SyncOutboxOperation.values) {
      if (value.dbValue == raw) return value;
    }
    throw FormatException('Operación de sync_outbox inválida: $raw');
  }
}

enum SyncOutboxStatus {
  pending('pending'),
  retryWait('retry_wait'),
  conflictPaused('conflict_paused'),
  reconcileRequired('reconcile_required'),
  failedPermanent('failed_permanent');

  const SyncOutboxStatus(this.dbValue);
  final String dbValue;

  static SyncOutboxStatus fromDbValue(String? raw) {
    for (final value in SyncOutboxStatus.values) {
      if (value.dbValue == raw) return value;
    }
    return SyncOutboxStatus.pending;
  }
}

enum StorageCleanupReason {
  tombstone('tombstone'),
  photoReplaced('photo_replaced'),
  photoRemoved('photo_removed');

  const StorageCleanupReason(this.dbValue);
  final String dbValue;

  static StorageCleanupReason fromDbValue(String raw) {
    for (final value in StorageCleanupReason.values) {
      if (value.dbValue == raw) return value;
    }
    throw FormatException('Motivo de storage_cleanup_queue inválido: $raw');
  }
}

enum StorageCleanupStatus {
  pending('pending'),
  inFlight('in_flight'),
  retryWait('retry_wait'),
  failedPermanent('failed_permanent');

  const StorageCleanupStatus(this.dbValue);
  final String dbValue;

  static StorageCleanupStatus fromDbValue(String? raw) {
    for (final value in StorageCleanupStatus.values) {
      if (value.dbValue == raw) return value;
    }
    return StorageCleanupStatus.pending;
  }
}

enum PhotoMediaFormat {
  jpeg(
    mimeType: 'image/jpeg',
    canonicalExtension: 'jpg',
    allowedExtensions: {'jpg', 'jpeg'},
  ),
  png(
    mimeType: 'image/png',
    canonicalExtension: 'png',
    allowedExtensions: {'png'},
  ),
  webp(
    mimeType: 'image/webp',
    canonicalExtension: 'webp',
    allowedExtensions: {'webp'},
  );

  const PhotoMediaFormat({
    required this.mimeType,
    required this.canonicalExtension,
    required this.allowedExtensions,
  });

  final String mimeType;
  final String canonicalExtension;
  final Set<String> allowedExtensions;

  static PhotoMediaFormat? fromMimeType(String? mime) {
    if (mime == null) return null;
    final normalized = mime.trim().toLowerCase();
    for (final fmt in PhotoMediaFormat.values) {
      if (fmt.mimeType == normalized) return fmt;
    }
    if (normalized == 'image/jpg') return PhotoMediaFormat.jpeg;
    return null;
  }

  static PhotoMediaFormat? fromExtension(String? extOrFileName) {
    if (extOrFileName == null) return null;
    final trimmed = extOrFileName.trim().toLowerCase();
    if (trimmed.isEmpty) return null;
    final dotIdx = trimmed.lastIndexOf('.');
    final ext = dotIdx >= 0 ? trimmed.substring(dotIdx + 1) : trimmed;
    for (final fmt in PhotoMediaFormat.values) {
      if (fmt.allowedExtensions.contains(ext)) return fmt;
    }
    return null;
  }
}

enum PhotoValidationErrorCode {
  emptyFile,
  exceedsMaxSize,
  unsupportedFormat,
  extensionFormatMismatch,
}

class PhotoValidationResult extends Equatable {
  const PhotoValidationResult._({
    required this.isValid,
    required this.byteLength,
    this.format,
    this.errorCode,
    this.errorMessage,
  });

  const PhotoValidationResult.valid({
    required PhotoMediaFormat format,
    required int byteLength,
  }) : this._(isValid: true, format: format, byteLength: byteLength);

  const PhotoValidationResult.invalid({
    required PhotoValidationErrorCode errorCode,
    required String errorMessage,
    required int byteLength,
  }) : this._(
         isValid: false,
         byteLength: byteLength,
         errorCode: errorCode,
         errorMessage: errorMessage,
       );

  final bool isValid;
  final int byteLength;
  final PhotoMediaFormat? format;
  final PhotoValidationErrorCode? errorCode;
  final String? errorMessage;

  String? get mimeType => format?.mimeType;

  @override
  List<Object?> get props => [
    isValid,
    byteLength,
    format,
    errorCode,
    errorMessage,
  ];
}

/// Comprueba si [value] es un UUID canónico (8-4-4-4-12 hexadecimal)
/// rechazando identificadores vacíos o de desarrollo (`dev-*`).
bool isValidUuid(String? value) {
  if (value == null) return false;
  final trimmed = value.trim();
  if (trimmed.isEmpty || trimmed.toLowerCase().startsWith('dev-')) {
    return false;
  }
  return _uuidRegExp.hasMatch(trimmed);
}

/// Indica si los datos corresponden a un perfil local de desarrollo que
/// jamás debe sincronizarse con PostgreSQL ni Supabase Storage.
bool isLocalDevProfileOrId({String? userId, String? authSource}) {
  if (authSource != null && authSource.trim().toLowerCase() == 'local_dev') {
    return true;
  }
  if (userId == null) return true;
  final normalized = userId.trim().toLowerCase();
  return normalized.isEmpty || normalized.startsWith('dev-');
}

/// Valida si un [UserProfile] es elegible para operaciones remotas de
/// publicaciones y Supabase Storage (`google_oauth` + UUID válido, nunca `dev-*`).
bool isRemotePublicationSyncEligibleProfile(UserProfile? profile) {
  if (profile == null) return false;
  if (profile.authSource != 'google_oauth') return false;
  if (isLocalDevProfileOrId(
    userId: profile.id,
    authSource: profile.authSource,
  )) {
    return false;
  }
  return isValidUuid(profile.id);
}

/// Valida estrictamente un identificador de propietario para operaciones remotas.
void ensureRemoteEligibleOwnerId(String ownerId, {String? authSource}) {
  if (authSource != null && authSource != 'google_oauth') {
    throw ArgumentError.value(
      authSource,
      'authSource',
      'Los perfiles local_dev no están permitidos en operaciones remotas.',
    );
  }
  if (isLocalDevProfileOrId(userId: ownerId, authSource: authSource) ||
      !isValidUuid(ownerId)) {
    throw ArgumentError.value(
      ownerId,
      'ownerId',
      'Se requiere un UUID válido de usuario autenticado (no se permiten perfiles dev-*).',
    );
  }
}

/// Detecta el formato real de imagen inspeccionando su cabecera binaria (magic bytes).
PhotoMediaFormat? detectPhotoFormatFromBytes(List<int> bytes) {
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return PhotoMediaFormat.jpeg;
  }
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0D &&
      bytes[5] == 0x0A &&
      bytes[6] == 0x1A &&
      bytes[7] == 0x0A) {
    return PhotoMediaFormat.png;
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 && // 'R'
      bytes[1] == 0x49 && // 'I'
      bytes[2] == 0x46 && // 'F'
      bytes[3] == 0x46 && // 'F'
      bytes[8] == 0x57 && // 'W'
      bytes[9] == 0x45 && // 'E'
      bytes[10] == 0x42 && // 'B'
      bytes[11] == 0x50) {
    // 'P'
    return PhotoMediaFormat.webp;
  }
  return null;
}

/// Valida tamaño (<= 5 MB), firma binaria real (JPEG, PNG o WEBP) y coherencia
/// opcional de extensión/MIME para el bucket `publication-photos`.
PhotoValidationResult validatePublicationPhotoBytes(
  List<int> bytes, {
  String? fileName,
  String? declaredMimeType,
  int maxBytes = kMaxPublicationPhotoBytes,
}) {
  final length = bytes.length;
  if (length == 0) {
    return const PhotoValidationResult.invalid(
      errorCode: PhotoValidationErrorCode.emptyFile,
      errorMessage: 'El archivo de fotografía está vacío.',
      byteLength: 0,
    );
  }
  if (length > maxBytes) {
    return PhotoValidationResult.invalid(
      errorCode: PhotoValidationErrorCode.exceedsMaxSize,
      errorMessage:
          'La fotografía supera el límite máximo permitido de 5 MB ($maxBytes bytes).',
      byteLength: length,
    );
  }

  final detectedFormat = detectPhotoFormatFromBytes(bytes);
  if (detectedFormat == null) {
    return PhotoValidationResult.invalid(
      errorCode: PhotoValidationErrorCode.unsupportedFormat,
      errorMessage: 'Formato de imagen no permitido. Solo se aceptan JPEG, PNG y WEBP reales.',
      byteLength: length,
    );
  }

  if (fileName != null && fileName.trim().isNotEmpty) {
    final trimmed = fileName.trim();
    final dotIdx = trimmed.lastIndexOf('.');
    if (dotIdx >= 0 && dotIdx < trimmed.length - 1) {
      final extFormat = PhotoMediaFormat.fromExtension(trimmed);
      if (extFormat == null || extFormat != detectedFormat) {
        return PhotoValidationResult.invalid(
          errorCode: PhotoValidationErrorCode.extensionFormatMismatch,
          errorMessage:
              'La extensión del archivo no coincide con su contenido binario real (${detectedFormat.mimeType}).',
          byteLength: length,
        );
      }
    }
  }

  if (declaredMimeType != null && declaredMimeType.trim().isNotEmpty) {
    final mimeFormat = PhotoMediaFormat.fromMimeType(declaredMimeType);
    if (mimeFormat == null || mimeFormat != detectedFormat) {
      return PhotoValidationResult.invalid(
        errorCode: PhotoValidationErrorCode.extensionFormatMismatch,
        errorMessage:
            'El tipo MIME declarado ($declaredMimeType) no coincide con el formato real (${detectedFormat.mimeType}).',
        byteLength: length,
      );
    }
  }

  return PhotoValidationResult.valid(
    format: detectedFormat,
    byteLength: length,
  );
}

/// Detecta si una cadena parece una ruta del sistema de archivos local o URI.
bool looksLikeLocalFilesystemPath(String path) {
  final trimmed = path.trim();
  if (trimmed.isEmpty) return false;
  if (trimmed.startsWith('/') ||
      trimmed.startsWith(r'\') ||
      trimmed.contains(r'\') ||
      trimmed.contains('..') ||
      trimmed.contains('://') ||
      trimmed.contains(':') ||
      trimmed.contains('lost_found_photos')) {
    return true;
  }
  return false;
}

/// Verifica que [path] cumpla estrictamente la convención de Supabase Storage H-14:
/// `{owner_uuid}/{publication_uuid}/{filename.(jpg|jpeg|png|webp)}`.
bool isValidCanonicalStoragePhotoPath(
  String? path, {
  String? expectedOwnerId,
  String? expectedPublicationId,
}) {
  if (path == null) return false;
  if (path != path.trim() || path.isEmpty) return false;
  if (looksLikeLocalFilesystemPath(path)) return false;

  final segments = path.split('/');
  if (segments.length != 3) return false;

  final ownerSegment = segments[0];
  final pubSegment = segments[1];
  final fileSegment = segments[2];

  if (!isValidUuid(ownerSegment) || !isValidUuid(pubSegment)) {
    return false;
  }
  if (!_safeStorageFileNameRegExp.hasMatch(fileSegment)) {
    return false;
  }
  if (expectedOwnerId != null) {
    if (!isValidUuid(expectedOwnerId) ||
        ownerSegment.toLowerCase() != expectedOwnerId.trim().toLowerCase()) {
      return false;
    }
  }
  if (expectedPublicationId != null) {
    if (!isValidUuid(expectedPublicationId) ||
        pubSegment.toLowerCase() !=
            expectedPublicationId.trim().toLowerCase()) {
      return false;
    }
  }
  return true;
}

/// Construye la ruta remota canónica `{owner_id}/{publication_id}/{filename}`
/// a partir de identificadores validados y un nombre lógico o token seguro.
/// Rechaza explícitamente rutas absolutas o relativas del sistema de archivos.
String buildCanonicalStoragePhotoPath({
  required String ownerId,
  required String publicationId,
  required String fileName,
}) {
  ensureRemoteEligibleOwnerId(ownerId);
  if (!isValidUuid(publicationId)) {
    throw ArgumentError.value(
      publicationId,
      'publicationId',
      'publicationId debe ser un UUID válido.',
    );
  }
  final cleanFile = fileName.trim();
  if (cleanFile.isEmpty ||
      cleanFile.contains('/') ||
      cleanFile.contains(r'\') ||
      cleanFile.contains(':') ||
      cleanFile.contains('..') ||
      !_safeStorageFileNameRegExp.hasMatch(cleanFile)) {
    throw ArgumentError.value(
      fileName,
      'fileName',
      'fileName debe ser un nombre de archivo simple {token}.{jpg|jpeg|png|webp}, nunca una ruta del sistema de archivos.',
    );
  }
  final normalizedOwner = ownerId.trim().toLowerCase();
  final normalizedPub = publicationId.trim().toLowerCase();
  return '$normalizedOwner/$normalizedPub/$cleanFile';
}

/// Genera una ruta remota canónica usando un identificador de archivo (por ejemplo UUID)
/// y el [PhotoMediaFormat] verificado por bytes mágicos.
String generateCanonicalStoragePhotoPath({
  required String ownerId,
  required String publicationId,
  required String photoId,
  required PhotoMediaFormat format,
}) {
  final cleanId = photoId.trim().toLowerCase();
  if (cleanId.isEmpty ||
      cleanId.contains('/') ||
      cleanId.contains(r'\') ||
      cleanId.contains(':') ||
      cleanId.contains('.') ||
      !RegExp(r'^[a-z0-9][a-z0-9_-]*$').hasMatch(cleanId)) {
    throw ArgumentError.value(
      photoId,
      'photoId',
      'photoId debe ser un identificador alfanumérico/UUID sin separadores de ruta ni extensión.',
    );
  }
  return buildCanonicalStoragePhotoPath(
    ownerId: ownerId,
    publicationId: publicationId,
    fileName: '$cleanId.${format.canonicalExtension}',
  );
}

const List<String> kPublicationCategories = [
  'Electrónica',
  'Documentos e identificaciones',
  'Mochilas y bolsos',
  'Llaves',
  'Ropa y accesorios',
  'Mascotas',
  'Otros',
];

class UserProfile extends Equatable {
  const UserProfile({
    required this.id,
    required this.name,
    required this.email,
    this.photoUrl,
    required this.authSource,
    required this.createdAt,
  });

  final String id;
  final String name;
  final String email;
  final String? photoUrl;
  final String authSource; // 'google_oauth' | 'local_dev'
  final DateTime createdAt;

  Map<String, Object?> toMap() => {
    'id': id,
    'name': name,
    'email': email,
    'photo_url': photoUrl,
    'auth_source': authSource,
    'created_at': createdAt.toUtc().toIso8601String(),
  };

  factory UserProfile.fromMap(Map<String, Object?> map) => UserProfile(
    id: map['id']! as String,
    name: map['name']! as String,
    email: map['email']! as String,
    photoUrl: map['photo_url'] as String?,
    authSource: (map['auth_source'] as String?) ?? 'local_dev',
    createdAt: DateTime.parse(map['created_at']! as String).toLocal(),
  );

  @override
  List<Object?> get props => [id, name, email, photoUrl, authSource];
}

class LostFoundItem extends Equatable {
  LostFoundItem({
    required this.id,
    required this.ownerId,
    this.ownerName = 'Usuario registrado',
    this.ownerEmail = '',
    required this.kind,
    required this.name,
    required this.description,
    required this.category,
    required this.location,
    required this.eventDate,
    required this.createdAt,
    DateTime? updatedAt,
    required this.status,
    this.resolvedAt,
    this.deletedAt,
    String? localPhotoPath,
    String? photoPath,
    this.remotePhotoPath,
    this.pendingRemotePhotoPath,
    this.syncStatus = PublicationSyncStatus.pending,
    this.localRevision = 1,
    this.baseServerRevision = 0,
    this.remoteSyncedAt,
  }) : localPhotoPath = localPhotoPath ?? photoPath,
       updatedAt = updatedAt ?? createdAt {
    if (localRevision < 1) {
      throw ArgumentError.value(
        localRevision,
        'localRevision',
        'localRevision debe ser >= 1.',
      );
    }
    if (baseServerRevision < 0) {
      throw ArgumentError.value(
        baseServerRevision,
        'baseServerRevision',
        'baseServerRevision debe ser >= 0.',
      );
    }
    if (remotePhotoPath != null &&
        !isValidCanonicalStoragePhotoPath(
          remotePhotoPath,
          expectedOwnerId: ownerId,
          expectedPublicationId: id,
        )) {
      throw ArgumentError.value(
        remotePhotoPath,
        'remotePhotoPath',
        'remotePhotoPath debe cumplir {owner_id}/{publication_id}/{filename} y no puede ser una ruta local.',
      );
    }
    if (pendingRemotePhotoPath != null &&
        !isValidCanonicalStoragePhotoPath(
          pendingRemotePhotoPath,
          expectedOwnerId: ownerId,
          expectedPublicationId: id,
        )) {
      throw ArgumentError.value(
        pendingRemotePhotoPath,
        'pendingRemotePhotoPath',
        'pendingRemotePhotoPath debe cumplir {owner_id}/{publication_id}/{filename} y no puede ser una ruta local.',
      );
    }
  }

  final String id;
  final String ownerId;
  final String ownerName;
  final String ownerEmail;
  final PublicationKind kind;
  final String name;
  final String description;
  final String category;
  final String location;
  final DateTime eventDate;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? resolvedAt;
  final DateTime? deletedAt;
  final PublicationStatus status;

  /// Ruta en el almacenamiento local del dispositivo (`lost_found_photos/...`).
  final String? localPhotoPath;

  /// Ruta remota confirmada en Supabase Storage (`{owner_id}/{publication_id}/{filename}`).
  final String? remotePhotoPath;

  /// Ruta remota objetivo pendiente de subida/confirmación en Storage.
  final String? pendingRemotePhotoPath;

  final PublicationSyncStatus syncStatus;
  final int localRevision;
  final int baseServerRevision;
  final DateTime? remoteSyncedAt;

  /// Alias de compatibilidad hacia la ruta de fotografía local en el dispositivo.
  /// Nunca expone ni mezcla rutas remotas de Supabase Storage.
  String? get photoPath => localPhotoPath;

  bool get isDeleted => deletedAt != null;

  LostFoundItem copyWith({
    PublicationKind? kind,
    String? name,
    String? description,
    String? category,
    String? location,
    DateTime? eventDate,
    DateTime? updatedAt,
    PublicationStatus? status,
    DateTime? resolvedAt,
    bool clearResolvedAt = false,
    DateTime? deletedAt,
    bool clearDeletedAt = false,
    String? localPhotoPath,
    String? photoPath,
    bool clearPhotoPath = false,
    String? remotePhotoPath,
    bool clearRemotePhotoPath = false,
    String? pendingRemotePhotoPath,
    bool clearPendingRemotePhotoPath = false,
    PublicationSyncStatus? syncStatus,
    int? localRevision,
    int? baseServerRevision,
    DateTime? remoteSyncedAt,
    bool clearRemoteSyncedAt = false,
  }) {
    final nextLocalPhoto = clearPhotoPath
        ? null
        : (localPhotoPath ?? photoPath ?? this.localPhotoPath);
    final nextRemotePhoto = clearRemotePhotoPath
        ? null
        : (remotePhotoPath ?? this.remotePhotoPath);
    final nextPendingRemotePhoto = clearPendingRemotePhotoPath
        ? null
        : (pendingRemotePhotoPath ?? this.pendingRemotePhotoPath);

    return LostFoundItem(
      id: id,
      ownerId: ownerId,
      ownerName: ownerName,
      ownerEmail: ownerEmail,
      kind: kind ?? this.kind,
      name: name ?? this.name,
      description: description ?? this.description,
      category: category ?? this.category,
      location: location ?? this.location,
      eventDate: eventDate ?? this.eventDate,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      status: status ?? this.status,
      resolvedAt: clearResolvedAt ? null : (resolvedAt ?? this.resolvedAt),
      deletedAt: clearDeletedAt ? null : (deletedAt ?? this.deletedAt),
      localPhotoPath: nextLocalPhoto,
      remotePhotoPath: nextRemotePhoto,
      pendingRemotePhotoPath: nextPendingRemotePhoto,
      syncStatus: syncStatus ?? this.syncStatus,
      localRevision: localRevision ?? this.localRevision,
      baseServerRevision: baseServerRevision ?? this.baseServerRevision,
      remoteSyncedAt: clearRemoteSyncedAt
          ? null
          : (remoteSyncedAt ?? this.remoteSyncedAt),
    );
  }

  Map<String, Object?> toMap() => {
    'id': id,
    'owner_id': ownerId,
    'owner_name': ownerName,
    'owner_email': ownerEmail,
    'kind': kind.name,
    'name': name,
    'description': description,
    'category': category,
    'location': location,
    'event_date': eventDate.toUtc().toIso8601String(),
    'created_at': createdAt.toUtc().toIso8601String(),
    'updated_at': updatedAt.toUtc().toIso8601String(),
    'resolved_at': resolvedAt?.toUtc().toIso8601String(),
    'deleted_at': deletedAt?.toUtc().toIso8601String(),
    'status': status.name,
    'local_photo_path': localPhotoPath,
    'remote_photo_path': remotePhotoPath,
    'pending_remote_photo_path': pendingRemotePhotoPath,
    'sync_status': syncStatus.dbValue,
    'local_revision': localRevision,
    'base_server_revision': baseServerRevision,
    'remote_synced_at': remoteSyncedAt?.toUtc().toIso8601String(),
  };

  /// Serialización compacta de dominio para persistir en `sync_outbox.payload_json`.
  Map<String, Object?> toSyncPayloadMap() => {
    'id': id,
    'owner_id': ownerId,
    'owner_name': ownerName,
    'kind': kind.name,
    'name': name,
    'description': description,
    'category': category,
    'location': location,
    'event_date': eventDate.toUtc().toIso8601String(),
    'created_at': createdAt.toUtc().toIso8601String(),
    'updated_at': updatedAt.toUtc().toIso8601String(),
    'resolved_at': resolvedAt?.toUtc().toIso8601String(),
    'deleted_at': deletedAt?.toUtc().toIso8601String(),
    'status': status.name,
    'local_photo_path': localPhotoPath,
    'remote_photo_path': remotePhotoPath,
    'pending_remote_photo_path': pendingRemotePhotoPath,
    'local_revision': localRevision,
    'base_server_revision': baseServerRevision,
  };

  factory LostFoundItem.fromMap(Map<String, Object?> m) {
    final id = m['id']! as String;
    final ownerId = m['owner_id']! as String;
    final createdAt = DateTime.parse(m['created_at']! as String).toLocal();
    final rawUpdatedAt = m['updated_at'] as String?;
    final rawResolvedAt = m['resolved_at'] as String?;
    final rawDeletedAt = m['deleted_at'] as String?;
    final rawRemoteSyncedAt = m['remote_synced_at'] as String?;

    // Compatibilidad con registros v2 que usaban la clave `photo_path` como ruta local.
    final rawLocalPhoto = m.containsKey('local_photo_path')
        ? m['local_photo_path'] as String?
        : m['photo_path'] as String?;

    final candidateRemote = m['remote_photo_path'] as String?;
    final sanitizedRemote =
        isValidCanonicalStoragePhotoPath(
          candidateRemote,
          expectedOwnerId: ownerId,
          expectedPublicationId: id,
        )
        ? candidateRemote
        : null;

    final candidatePendingRemote = m['pending_remote_photo_path'] as String?;
    final sanitizedPendingRemote =
        isValidCanonicalStoragePhotoPath(
          candidatePendingRemote,
          expectedOwnerId: ownerId,
          expectedPublicationId: id,
        )
        ? candidatePendingRemote
        : null;

    return LostFoundItem(
      id: id,
      ownerId: ownerId,
      ownerName: (m['owner_name'] as String?) ?? 'Usuario registrado',
      ownerEmail: (m['owner_email'] as String?) ?? '',
      kind: PublicationKind.values.byName(m['kind']! as String),
      name: m['name']! as String,
      description: m['description']! as String,
      category: m['category']! as String,
      location: m['location']! as String,
      eventDate: DateTime.parse(m['event_date']! as String).toLocal(),
      createdAt: createdAt,
      updatedAt: rawUpdatedAt == null
          ? createdAt
          : (DateTime.tryParse(rawUpdatedAt)?.toLocal() ?? createdAt),
      resolvedAt: rawResolvedAt == null
          ? null
          : DateTime.tryParse(rawResolvedAt)?.toLocal(),
      deletedAt: rawDeletedAt == null
          ? null
          : DateTime.tryParse(rawDeletedAt)?.toLocal(),
      status: PublicationStatus.values.byName(m['status']! as String),
      localPhotoPath: rawLocalPhoto,
      remotePhotoPath: sanitizedRemote,
      pendingRemotePhotoPath: sanitizedPendingRemote,
      syncStatus: PublicationSyncStatus.fromDbValue(
        m['sync_status'] as String?,
      ),
      localRevision: (m['local_revision'] as num?)?.toInt() ?? 1,
      baseServerRevision: (m['base_server_revision'] as num?)?.toInt() ?? 0,
      remoteSyncedAt: rawRemoteSyncedAt == null
          ? null
          : DateTime.tryParse(rawRemoteSyncedAt)?.toLocal(),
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
    eventDate.toUtc(),
    status,
    resolvedAt?.toUtc(),
    deletedAt?.toUtc(),
    localPhotoPath,
    remotePhotoPath,
    pendingRemotePhotoPath,
    syncStatus,
    localRevision,
    baseServerRevision,
    remoteSyncedAt?.toUtc(),
  ];
}

class SyncOutboxEntry extends Equatable {
  const SyncOutboxEntry({
    required this.id,
    this.entityType = 'publication',
    required this.entityId,
    required this.desiredOperation,
    required this.mutationId,
    required this.payloadJson,
    required this.localRevision,
    required this.baseServerRevision,
    this.status = SyncOutboxStatus.pending,
    this.attempts = 0,
    this.nextRetryAt,
    this.lastError,
    this.firstDispatchedAt,
    this.initialCreateMutationId,
    this.conflictRebaseCount = 0,
    this.inFlightOpId,
    this.inFlightRevision,
    this.inFlightOperation,
    this.inFlightMutationId,
    this.remoteEffectPossible = false,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String entityType;
  final String entityId;
  final SyncOutboxOperation desiredOperation;
  final String mutationId;
  final String payloadJson;
  final int localRevision;
  final int baseServerRevision;
  final SyncOutboxStatus status;
  final int attempts;
  final DateTime? nextRetryAt;
  final String? lastError;
  final DateTime? firstDispatchedAt;
  final String? initialCreateMutationId;
  final int conflictRebaseCount;
  final String? inFlightOpId;
  final int? inFlightRevision;
  final SyncOutboxOperation? inFlightOperation;
  final String? inFlightMutationId;
  final bool remoteEffectPossible;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool get isClaimed => inFlightOpId != null && inFlightOpId!.isNotEmpty;

  Map<String, Object?> get decodedPayload =>
      jsonDecode(payloadJson) as Map<String, Object?>;

  Map<String, Object?> toMap() => {
    'id': id,
    'entity_type': entityType,
    'entity_id': entityId,
    'desired_operation': desiredOperation.dbValue,
    'mutation_id': mutationId,
    'payload_json': payloadJson,
    'local_revision': localRevision,
    'base_server_revision': baseServerRevision,
    'status': status.dbValue,
    'attempts': attempts,
    'next_retry_at': nextRetryAt?.toUtc().toIso8601String(),
    'last_error': lastError,
    'first_dispatched_at': firstDispatchedAt?.toUtc().toIso8601String(),
    'initial_create_mutation_id': initialCreateMutationId,
    'conflict_rebase_count': conflictRebaseCount,
    'in_flight_op_id': inFlightOpId,
    'in_flight_revision': inFlightRevision,
    'in_flight_operation': inFlightOperation?.dbValue,
    'in_flight_mutation_id': inFlightMutationId,
    'remote_effect_possible': remoteEffectPossible ? 1 : 0,
    'created_at': createdAt.toUtc().toIso8601String(),
    'updated_at': updatedAt.toUtc().toIso8601String(),
  };

  factory SyncOutboxEntry.fromMap(Map<String, Object?> m) => SyncOutboxEntry(
    id: m['id']! as String,
    entityType: (m['entity_type'] as String?) ?? 'publication',
    entityId: m['entity_id']! as String,
    desiredOperation: SyncOutboxOperation.fromDbValue(
      m['desired_operation']! as String,
    ),
    mutationId: m['mutation_id']! as String,
    payloadJson: m['payload_json']! as String,
    localRevision: (m['local_revision']! as num).toInt(),
    baseServerRevision: (m['base_server_revision'] as num?)?.toInt() ?? 0,
    status: SyncOutboxStatus.fromDbValue(m['status'] as String?),
    attempts: (m['attempts'] as num?)?.toInt() ?? 0,
    nextRetryAt: m['next_retry_at'] == null
        ? null
        : DateTime.parse(m['next_retry_at']! as String).toUtc(),
    lastError: m['last_error'] as String?,
    firstDispatchedAt: m['first_dispatched_at'] == null
        ? null
        : DateTime.parse(m['first_dispatched_at']! as String).toUtc(),
    initialCreateMutationId: m['initial_create_mutation_id'] as String?,
    conflictRebaseCount: (m['conflict_rebase_count'] as num?)?.toInt() ?? 0,
    inFlightOpId: m['in_flight_op_id'] as String?,
    inFlightRevision: (m['in_flight_revision'] as num?)?.toInt(),
    inFlightOperation: m['in_flight_operation'] == null
        ? null
        : SyncOutboxOperation.fromDbValue(m['in_flight_operation']! as String),
    inFlightMutationId: m['in_flight_mutation_id'] as String?,
    remoteEffectPossible:
        ((m['remote_effect_possible'] as num?)?.toInt() ?? 0) == 1,
    createdAt: DateTime.parse(m['created_at']! as String).toUtc(),
    updatedAt: DateTime.parse(m['updated_at']! as String).toUtc(),
  );

  @override
  List<Object?> get props => [
    id,
    entityType,
    entityId,
    desiredOperation,
    mutationId,
    payloadJson,
    localRevision,
    baseServerRevision,
    status,
    attempts,
    nextRetryAt,
    lastError,
    firstDispatchedAt,
    initialCreateMutationId,
    conflictRebaseCount,
    inFlightOpId,
    inFlightRevision,
    inFlightOperation,
    inFlightMutationId,
    remoteEffectPossible,
    createdAt,
    updatedAt,
  ];
}

class StorageCleanupTask extends Equatable {
  StorageCleanupTask({
    required this.id,
    required this.ownerId,
    required this.publicationId,
    this.bucketId = kPublicationPhotosBucketId,
    required this.objectPath,
    required this.reason,
    this.status = StorageCleanupStatus.pending,
    this.attempts = 0,
    this.nextRetryAt,
    this.lastError,
    required this.createdAt,
    required this.updatedAt,
  }) {
    if (!isValidCanonicalStoragePhotoPath(
      objectPath,
      expectedOwnerId: ownerId,
      expectedPublicationId: publicationId,
    )) {
      throw ArgumentError.value(
        objectPath,
        'objectPath',
        'storage_cleanup_queue solo acepta rutas canónicas {owner_id}/{publication_id}/{filename}.',
      );
    }
  }

  final String id;
  final String ownerId;
  final String publicationId;
  final String bucketId;
  final String objectPath;
  final StorageCleanupReason reason;
  final StorageCleanupStatus status;
  final int attempts;
  final DateTime? nextRetryAt;
  final String? lastError;
  final DateTime createdAt;
  final DateTime updatedAt;

  Map<String, Object?> toMap() => {
    'id': id,
    'owner_id': ownerId,
    'publication_id': publicationId,
    'bucket_id': bucketId,
    'object_path': objectPath,
    'reason': reason.dbValue,
    'status': status.dbValue,
    'attempts': attempts,
    'next_retry_at': nextRetryAt?.toUtc().toIso8601String(),
    'last_error': lastError,
    'created_at': createdAt.toUtc().toIso8601String(),
    'updated_at': updatedAt.toUtc().toIso8601String(),
  };

  factory StorageCleanupTask.fromMap(Map<String, Object?> m) =>
      StorageCleanupTask(
        id: m['id']! as String,
        ownerId: m['owner_id']! as String,
        publicationId: m['publication_id']! as String,
        bucketId: (m['bucket_id'] as String?) ?? kPublicationPhotosBucketId,
        objectPath: m['object_path']! as String,
        reason: StorageCleanupReason.fromDbValue(m['reason']! as String),
        status: StorageCleanupStatus.fromDbValue(m['status'] as String?),
        attempts: (m['attempts'] as num?)?.toInt() ?? 0,
        nextRetryAt: m['next_retry_at'] == null
            ? null
            : DateTime.parse(m['next_retry_at']! as String).toUtc(),
        lastError: m['last_error'] as String?,
        createdAt: DateTime.parse(m['created_at']! as String).toUtc(),
        updatedAt: DateTime.parse(m['updated_at']! as String).toUtc(),
      );

  @override
  List<Object?> get props => [
    id,
    ownerId,
    publicationId,
    bucketId,
    objectPath,
    reason,
    status,
    attempts,
    nextRetryAt,
    lastError,
    createdAt,
    updatedAt,
  ];
}

class PublicationFilter extends Equatable {
  const PublicationFilter({
    this.query = '',
    this.kind,
    this.category,
    this.locationQuery = '',
    this.fromDate,
    this.toDate,
    this.onlyPending = true,
  });

  final String query;
  final PublicationKind? kind;
  final String? category;
  final String locationQuery;
  final DateTime? fromDate;
  final DateTime? toDate;
  final bool onlyPending;

  bool get hasActiveFilters =>
      query.trim().isNotEmpty ||
      kind != null ||
      (category != null && category!.isNotEmpty) ||
      locationQuery.trim().isNotEmpty ||
      fromDate != null ||
      toDate != null;

  PublicationFilter copyWith({
    String? query,
    PublicationKind? kind,
    bool clearKind = false,
    String? category,
    bool clearCategory = false,
    String? locationQuery,
    DateTime? fromDate,
    bool clearFromDate = false,
    DateTime? toDate,
    bool clearToDate = false,
    bool? onlyPending,
  }) {
    return PublicationFilter(
      query: query ?? this.query,
      kind: clearKind ? null : (kind ?? this.kind),
      category: clearCategory ? null : (category ?? this.category),
      locationQuery: locationQuery ?? this.locationQuery,
      fromDate: clearFromDate ? null : (fromDate ?? this.fromDate),
      toDate: clearToDate ? null : (toDate ?? this.toDate),
      onlyPending: onlyPending ?? this.onlyPending,
    );
  }

  @override
  List<Object?> get props => [
    query,
    kind,
    category,
    locationQuery,
    fromDate,
    toDate,
    onlyPending,
  ];
}

List<LostFoundItem> applyPublicationFilter(
  Iterable<LostFoundItem> items,
  PublicationFilter filter,
) {
  final q = filter.query.trim().toLowerCase();
  final loc = filter.locationQuery.trim().toLowerCase();
  final cat = filter.category?.trim().toLowerCase();

  return items
      .where((item) {
        if (item.isDeleted) return false;
        if (filter.onlyPending && item.status != PublicationStatus.pending) {
          return false;
        }
        if (filter.kind != null && item.kind != filter.kind) {
          return false;
        }
        if (cat != null &&
            cat.isNotEmpty &&
            item.category.toLowerCase() != cat) {
          return false;
        }
        if (loc.isNotEmpty && !item.location.toLowerCase().contains(loc)) {
          return false;
        }
        if (q.isNotEmpty) {
          final haystack = '${item.name} ${item.description}'.toLowerCase();
          if (!haystack.contains(q)) {
            return false;
          }
        }
        final dayOnly = DateTime(
          item.eventDate.year,
          item.eventDate.month,
          item.eventDate.day,
        );
        if (filter.fromDate != null) {
          final start = DateTime(
            filter.fromDate!.year,
            filter.fromDate!.month,
            filter.fromDate!.day,
          );
          if (dayOnly.isBefore(start)) return false;
        }
        if (filter.toDate != null) {
          final end = DateTime(
            filter.toDate!.year,
            filter.toDate!.month,
            filter.toDate!.day,
          );
          if (dayOnly.isAfter(end)) return false;
        }
        return true;
      })
      .toList(growable: false);
}

Set<String> _significantWords(String text) {
  return text
      .toLowerCase()
      .split(RegExp(r'[^\p{L}\p{N}]+', unicode: true))
      .where((w) => w.length > 3)
      .toSet();
}

int possibleMatchScore(LostFoundItem a, LostFoundItem b) {
  if (a.isDeleted ||
      b.isDeleted ||
      a.kind == b.kind ||
      a.ownerId == b.ownerId ||
      a.status != PublicationStatus.pending ||
      b.status != PublicationStatus.pending) {
    return 0;
  }
  var score = 0;
  if (a.category.toLowerCase().trim() == b.category.toLowerCase().trim()) {
    score += 3;
  }
  final wordsA = _significantWords('${a.name} ${a.description}');
  final wordsB = _significantWords('${b.name} ${b.description}');
  if (wordsA.intersection(wordsB).isNotEmpty) {
    score += 2;
  }
  final locA = a.location.toLowerCase().trim();
  final locB = b.location.toLowerCase().trim();
  if (locA.isNotEmpty &&
      locB.isNotEmpty &&
      (locA == locB || locA.contains(locB) || locB.contains(locA))) {
    score += 2;
  }
  if (a.eventDate.difference(b.eventDate).inDays.abs() <= 30) {
    score += 1;
  }
  return score;
}

class PotentialMatch extends Equatable {
  const PotentialMatch({
    required this.lostItem,
    required this.foundItem,
    required this.score,
    required this.reasons,
  });

  final LostFoundItem lostItem;
  final LostFoundItem foundItem;
  final int score;
  final List<String> reasons;

  String get pairKey => '${lostItem.id}:${foundItem.id}';

  @override
  List<Object?> get props => [lostItem.id, foundItem.id, score, reasons];
}

List<PotentialMatch> findPotentialMatches(
  Iterable<LostFoundItem> items, {
  int minScore = 4,
}) {
  final pending = items
      .where((i) => !i.isDeleted && i.status == PublicationStatus.pending)
      .toList(growable: false);
  final lostList = pending.where((i) => i.kind == PublicationKind.lost);
  final foundList = pending.where((i) => i.kind == PublicationKind.found);

  final results = <PotentialMatch>[];
  for (final lost in lostList) {
    for (final found in foundList) {
      final score = possibleMatchScore(lost, found);
      if (score < minScore) continue;
      final reasons = <String>[];
      if (lost.category.toLowerCase().trim() ==
          found.category.toLowerCase().trim()) {
        reasons.add('Misma categoría (${lost.category})');
      }
      final commonWords = _significantWords(
        '${lost.name} ${lost.description}',
      ).intersection(_significantWords('${found.name} ${found.description}'));
      if (commonWords.isNotEmpty) {
        reasons.add('Descripción similar (${commonWords.take(3).join(", ")})');
      }
      final locA = lost.location.toLowerCase().trim();
      final locB = found.location.toLowerCase().trim();
      if (locA == locB || locA.contains(locB) || locB.contains(locA)) {
        reasons.add('Ubicación compatible (${found.location})');
      }
      if (lost.eventDate.difference(found.eventDate).inDays.abs() <= 30) {
        reasons.add('Fechas cercanas');
      }
      results.add(
        PotentialMatch(
          lostItem: lost,
          foundItem: found,
          score: score,
          reasons: reasons,
        ),
      );
    }
  }
  results.sort((a, b) => b.score.compareTo(a.score));
  return List.unmodifiable(results);
}

class DirectThread extends Equatable {
  const DirectThread({
    required this.id,
    required this.publicationId,
    required this.publicationName,
    required this.ownerId,
    required this.ownerName,
    required this.requesterId,
    required this.requesterName,
    required this.updatedAt,
    this.lastMessagePreview = '',
  });

  final String id;
  final String publicationId;
  final String publicationName;
  final String ownerId;
  final String ownerName;
  final String requesterId;
  final String requesterName;
  final DateTime updatedAt;
  final String lastMessagePreview;

  bool involves(String userId) => ownerId == userId || requesterId == userId;

  String peerNameFor(String userId) =>
      ownerId == userId ? requesterName : ownerName;

  String peerIdFor(String userId) => ownerId == userId ? requesterId : ownerId;

  Map<String, Object?> toMap() => {
    'id': id,
    'publication_id': publicationId,
    'publication_name': publicationName,
    'owner_id': ownerId,
    'owner_name': ownerName,
    'requester_id': requesterId,
    'requester_name': requesterName,
    'updated_at': updatedAt.toUtc().toIso8601String(),
    'last_message_preview': lastMessagePreview,
  };

  factory DirectThread.fromMap(Map<String, Object?> m) => DirectThread(
    id: m['id']! as String,
    publicationId: m['publication_id']! as String,
    publicationName: m['publication_name']! as String,
    ownerId: m['owner_id']! as String,
    ownerName: m['owner_name']! as String,
    requesterId: m['requester_id']! as String,
    requesterName: m['requester_name']! as String,
    updatedAt: DateTime.parse(m['updated_at']! as String).toLocal(),
    lastMessagePreview: (m['last_message_preview'] as String?) ?? '',
  );

  @override
  List<Object?> get props => [
    id,
    publicationId,
    ownerId,
    requesterId,
    updatedAt,
    lastMessagePreview,
  ];
}

class ThreadMessage extends Equatable {
  const ThreadMessage({
    required this.id,
    required this.threadId,
    required this.senderId,
    required this.senderName,
    required this.content,
    required this.createdAt,
  });

  final String id;
  final String threadId;
  final String senderId;
  final String senderName;
  final String content;
  final DateTime createdAt;

  Map<String, Object?> toMap() => {
    'id': id,
    'thread_id': threadId,
    'sender_id': senderId,
    'sender_name': senderName,
    'content': content,
    'created_at': createdAt.toUtc().toIso8601String(),
  };

  factory ThreadMessage.fromMap(Map<String, Object?> m) => ThreadMessage(
    id: m['id']! as String,
    threadId: m['thread_id']! as String,
    senderId: m['sender_id']! as String,
    senderName: m['sender_name']! as String,
    content: m['content']! as String,
    createdAt: DateTime.parse(m['created_at']! as String).toLocal(),
  );

  @override
  List<Object?> get props => [id, threadId, senderId, content, createdAt];
}

class AppNotificationEvent extends Equatable {
  const AppNotificationEvent({
    required this.id,
    required this.recipientId,
    required this.kind,
    required this.title,
    required this.body,
    required this.targetRoute,
    required this.dedupKey,
    required this.createdAt,
    this.read = false,
  });

  final String id;
  final String recipientId;
  final String kind; // 'match' | 'message' | 'status'
  final String title;
  final String body;
  final String targetRoute;
  final String dedupKey;
  final DateTime createdAt;
  final bool read;

  Map<String, Object?> toMap() => {
    'id': id,
    'recipient_id': recipientId,
    'kind': kind,
    'title': title,
    'body': body,
    'target_route': targetRoute,
    'dedup_key': dedupKey,
    'created_at': createdAt.toUtc().toIso8601String(),
    'read': read ? 1 : 0,
  };

  factory AppNotificationEvent.fromMap(Map<String, Object?> m) =>
      AppNotificationEvent(
        id: m['id']! as String,
        recipientId: m['recipient_id']! as String,
        kind: m['kind']! as String,
        title: m['title']! as String,
        body: m['body']! as String,
        targetRoute: m['target_route']! as String,
        dedupKey: m['dedup_key']! as String,
        createdAt: DateTime.parse(m['created_at']! as String).toLocal(),
        read: (m['read'] as num?)?.toInt() == 1,
      );

  @override
  List<Object?> get props => [
    id,
    recipientId,
    kind,
    targetRoute,
    dedupKey,
    read,
  ];
}
