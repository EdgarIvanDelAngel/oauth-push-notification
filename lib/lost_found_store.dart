import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'lost_found_domain.dart';

class LostFoundStore {
  LostFoundStore({Database? customDatabase, this.documentsDirectoryProvider})
    : _database = customDatabase;

  static const int schemaVersion = 3;
  static final LostFoundStore instance = LostFoundStore();
  static const Uuid _uuid = Uuid();

  final Future<Directory> Function()? documentsDirectoryProvider;
  Database? _database;

  static Future<void> createSchema(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS profiles(
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        email TEXT NOT NULL,
        photo_url TEXT,
        auth_source TEXT NOT NULL DEFAULT 'local_dev',
        created_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS session_meta(
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS publications(
        id TEXT PRIMARY KEY,
        owner_id TEXT NOT NULL,
        owner_name TEXT NOT NULL DEFAULT 'Usuario registrado',
        owner_email TEXT NOT NULL DEFAULT '',
        kind TEXT NOT NULL,
        name TEXT NOT NULL,
        description TEXT NOT NULL,
        category TEXT NOT NULL,
        location TEXT NOT NULL,
        event_date TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        resolved_at TEXT,
        deleted_at TEXT,
        status TEXT NOT NULL,
        local_photo_path TEXT,
        remote_photo_path TEXT,
        pending_remote_photo_path TEXT,
        sync_status TEXT NOT NULL DEFAULT 'pending',
        local_revision INTEGER NOT NULL DEFAULT 1,
        base_server_revision INTEGER NOT NULL DEFAULT 0,
        remote_synced_at TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS threads(
        id TEXT PRIMARY KEY,
        publication_id TEXT NOT NULL,
        publication_name TEXT NOT NULL,
        owner_id TEXT NOT NULL,
        owner_name TEXT NOT NULL,
        requester_id TEXT NOT NULL,
        requester_name TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        last_message_preview TEXT NOT NULL DEFAULT '',
        UNIQUE(publication_id, requester_id)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS thread_messages(
        id TEXT PRIMARY KEY,
        thread_id TEXT NOT NULL,
        sender_id TEXT NOT NULL,
        sender_name TEXT NOT NULL,
        content TEXT NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS notification_events(
        id TEXT PRIMARY KEY,
        recipient_id TEXT NOT NULL,
        kind TEXT NOT NULL,
        title TEXT NOT NULL,
        body TEXT NOT NULL,
        target_route TEXT NOT NULL,
        dedup_key TEXT NOT NULL UNIQUE,
        created_at TEXT NOT NULL,
        read INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS fcm_tokens(
        user_id TEXT PRIMARY KEY,
        token TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_outbox(
        id TEXT PRIMARY KEY,
        entity_type TEXT NOT NULL,
        entity_id TEXT NOT NULL,
        desired_operation TEXT NOT NULL,
        mutation_id TEXT NOT NULL,
        payload_json TEXT NOT NULL,
        local_revision INTEGER NOT NULL,
        base_server_revision INTEGER NOT NULL DEFAULT 0,
        status TEXT NOT NULL DEFAULT 'pending',
        attempts INTEGER NOT NULL DEFAULT 0,
        next_retry_at TEXT,
        last_error TEXT,
        first_dispatched_at TEXT,
        initial_create_mutation_id TEXT,
        conflict_rebase_count INTEGER NOT NULL DEFAULT 0,
        in_flight_op_id TEXT,
        in_flight_revision INTEGER,
        in_flight_operation TEXT,
        in_flight_mutation_id TEXT,
        remote_effect_possible INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        CONSTRAINT uq_sync_outbox_entity UNIQUE (entity_type, entity_id)
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_sync_outbox_status_retry
      ON sync_outbox(status, next_retry_at, created_at)
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS storage_cleanup_queue(
        id TEXT PRIMARY KEY,
        owner_id TEXT NOT NULL,
        publication_id TEXT NOT NULL,
        bucket_id TEXT NOT NULL DEFAULT 'publication-photos',
        object_path TEXT NOT NULL,
        reason TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending',
        attempts INTEGER NOT NULL DEFAULT 0,
        next_retry_at TEXT,
        last_error TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        CONSTRAINT uq_storage_cleanup_object UNIQUE (bucket_id, object_path)
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_storage_cleanup_status_retry
      ON storage_cleanup_queue(status, next_retry_at, created_at)
    ''');
  }

  /// Ejecuta la migración incremental e idempotente hasta SQLite v3
  /// preservando todos los registros y rutas locales existentes.
  static Future<void> migrateSchema(
    Database db,
    int oldVersion,
    int newVersion,
  ) async {
    await db.transaction((txn) async {
      await createSchema(txn);

      var cols = await txn.rawQuery('PRAGMA table_info(publications)');
      var names = cols.map((r) => r['name'] as String? ?? '').toSet();

      if (oldVersion < 2 || !names.contains('owner_name')) {
        if (!names.contains('owner_name')) {
          await txn.execute(
            "ALTER TABLE publications ADD COLUMN owner_name TEXT NOT NULL DEFAULT 'Usuario registrado'",
          );
        }
        if (!names.contains('owner_email')) {
          await txn.execute(
            "ALTER TABLE publications ADD COLUMN owner_email TEXT NOT NULL DEFAULT ''",
          );
        }
        if (!names.contains('resolved_at')) {
          await txn.execute(
            'ALTER TABLE publications ADD COLUMN resolved_at TEXT',
          );
        }
        cols = await txn.rawQuery('PRAGMA table_info(publications)');
        names = cols.map((r) => r['name'] as String? ?? '').toSet();
      }

      // Estrategia de migración de fotografía local v2 -> v3:
      // En SQLite v2 la columna `photo_path` almacenaba únicamente rutas locales
      // del dispositivo (`lost_found_photos/...`). Se renombra atómicamente a
      // `local_photo_path` para evitar duplicar columnas o perder rutas locales,
      // manteniendo `remote_photo_path` y `pending_remote_photo_path` en NULL.
      if (names.contains('photo_path') && !names.contains('local_photo_path')) {
        await txn.execute(
          'ALTER TABLE publications RENAME COLUMN photo_path TO local_photo_path',
        );
        names
          ..remove('photo_path')
          ..add('local_photo_path');
      } else if (!names.contains('local_photo_path')) {
        await txn.execute(
          'ALTER TABLE publications ADD COLUMN local_photo_path TEXT',
        );
        names.add('local_photo_path');
      } else if (names.contains('photo_path') &&
          names.contains('local_photo_path')) {
        await txn.execute('''
          UPDATE publications
          SET local_photo_path = COALESCE(local_photo_path, photo_path)
          WHERE local_photo_path IS NULL AND photo_path IS NOT NULL
        ''');
      }

      if (!names.contains('updated_at')) {
        await txn.execute(
          'ALTER TABLE publications ADD COLUMN updated_at TEXT',
        );
        names.add('updated_at');
      }
      await txn.execute('''
        UPDATE publications
        SET updated_at = COALESCE(resolved_at, created_at)
        WHERE updated_at IS NULL OR TRIM(updated_at) = ''
      ''');

      if (!names.contains('deleted_at')) {
        await txn.execute(
          'ALTER TABLE publications ADD COLUMN deleted_at TEXT',
        );
      }
      if (!names.contains('remote_photo_path')) {
        await txn.execute(
          'ALTER TABLE publications ADD COLUMN remote_photo_path TEXT',
        );
      }
      if (!names.contains('pending_remote_photo_path')) {
        await txn.execute(
          'ALTER TABLE publications ADD COLUMN pending_remote_photo_path TEXT',
        );
      }
      if (!names.contains('sync_status')) {
        await txn.execute(
          "ALTER TABLE publications ADD COLUMN sync_status TEXT NOT NULL DEFAULT 'pending'",
        );
      }
      if (!names.contains('local_revision')) {
        await txn.execute(
          'ALTER TABLE publications ADD COLUMN local_revision INTEGER NOT NULL DEFAULT 1',
        );
      }
      if (!names.contains('base_server_revision')) {
        await txn.execute(
          'ALTER TABLE publications ADD COLUMN base_server_revision INTEGER NOT NULL DEFAULT 0',
        );
      }
      if (!names.contains('remote_synced_at')) {
        await txn.execute(
          'ALTER TABLE publications ADD COLUMN remote_synced_at TEXT',
        );
      }
    });
  }

  Future<Database> get db async {
    if (_database != null) return _database!;
    final dir = await getApplicationDocumentsDirectory();
    _database = await openDatabase(
      p.join(dir.path, 'lost_found.sqlite'),
      version: schemaVersion,
      onCreate: (database, _) => createSchema(database),
      onUpgrade: migrateSchema,
    );
    return _database!;
  }

  /// Valida en disco tamaño (<= 5 MB) y firma binaria real (JPEG, PNG, WEBP)
  /// leyendo únicamente la cabecera sin cargar archivos excesivos en memoria.
  Future<PhotoValidationResult> validatePhotoFile(
    String filePath, {
    int maxBytes = kMaxPublicationPhotoBytes,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      return const PhotoValidationResult.invalid(
        errorCode: PhotoValidationErrorCode.emptyFile,
        errorMessage: 'El archivo de fotografía no existe en el dispositivo.',
        byteLength: 0,
      );
    }

    final length = await file.length();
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

    final headerBuilder = BytesBuilder(copy: false);
    await for (final chunk in file.openRead(0, 16)) {
      headerBuilder.add(chunk);
    }
    final headerValidation = validatePublicationPhotoBytes(
      headerBuilder.takeBytes(),
      fileName: p.basename(filePath),
      maxBytes: maxBytes,
    );
    if (!headerValidation.isValid) {
      return PhotoValidationResult.invalid(
        errorCode: headerValidation.errorCode!,
        errorMessage: headerValidation.errorMessage!,
        byteLength: length,
      );
    }
    return PhotoValidationResult.valid(
      format: headerValidation.format!,
      byteLength: length,
    );
  }

  Future<String> persistPhotoFile(String sourcePath) async {
    final source = File(sourcePath);
    if (!await source.exists()) return sourcePath;
    final baseDir = documentsDirectoryProvider != null
        ? await documentsDirectoryProvider!()
        : await getApplicationDocumentsDirectory();
    final photosDir = Directory(p.join(baseDir.path, 'lost_found_photos'));
    if (!await photosDir.exists()) {
      await photosDir.create(recursive: true);
    }
    if (p.isWithin(photosDir.path, sourcePath)) {
      return sourcePath;
    }
    final headerBuilder = BytesBuilder(copy: false);
    await for (final chunk in source.openRead(0, 16)) {
      headerBuilder.add(chunk);
    }
    final detected = detectPhotoFormatFromBytes(headerBuilder.takeBytes());
    final ext = detected != null
        ? '.${detected.canonicalExtension}'
        : (p.extension(sourcePath).isNotEmpty
              ? p.extension(sourcePath)
              : '.jpg');
    final destPath = p.join(photosDir.path, '${_uuid.v4()}$ext');
    await source.copy(destPath);
    return destPath;
  }

  Future<UserProfile?> getActiveProfile() async {
    final database = await db;
    final meta = await database.query(
      'session_meta',
      where: 'key = ?',
      whereArgs: ['active_user_id'],
      limit: 1,
    );
    if (meta.isEmpty) return null;
    final uid = meta.first['value'] as String;
    final rows = await database.query(
      'profiles',
      where: 'id = ?',
      whereArgs: [uid],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return UserProfile.fromMap(rows.first);
  }

  Future<void> saveActiveProfile(UserProfile profile) async {
    final database = await db;
    final existing = await database.query(
      'profiles',
      columns: ['created_at'],
      where: 'id = ?',
      whereArgs: [profile.id],
      limit: 1,
    );
    final data = profile.toMap();
    if (existing.isNotEmpty && existing.first['created_at'] != null) {
      data['created_at'] = existing.first['created_at'];
    }
    await database.insert(
      'profiles',
      data,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await database.insert('session_meta', {
      'key': 'active_user_id',
      'value': profile.id,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> clearActiveSession() async {
    final database = await db;
    await database.delete(
      'session_meta',
      where: 'key = ?',
      whereArgs: ['active_user_id'],
    );
  }

  Future<String?> getPhotoCacheOwnerId() async {
    final rows = await (await db).query(
      'session_meta',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: ['photo_cache_owner_id'],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final raw = (rows.first['value'] as String?)?.trim().toLowerCase();
    return (raw == null || raw.isEmpty) ? null : raw;
  }

  Future<void> savePhotoCacheOwnerId(String userId) async {
    final norm = userId.trim().toLowerCase();
    if (norm.isEmpty) {
      await clearPhotoCacheOwnerId();
      return;
    }
    await (await db).insert('session_meta', {
      'key': 'photo_cache_owner_id',
      'value': norm,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> clearPhotoCacheOwnerId() async {
    await (await db).delete(
      'session_meta',
      where: 'key = ?',
      whereArgs: ['photo_cache_owner_id'],
    );
  }

  /// Desvincula y limpia copias locales en `lost_found_photos/` únicamente para
  /// publicaciones ya sincronizadas (`synced`) con respaldo remoto y sin
  /// mutaciones pendientes en `sync_outbox`.
  Future<int> pruneSyncedLocalPhotosForSessionChange() async {
    final database = await db;
    final pathsToDelete = await database.transaction((txn) async {
      final candidates = await txn.query(
        'publications',
        columns: ['id', 'local_photo_path'],
        where:
            "sync_status = ? AND remote_photo_path IS NOT NULL AND TRIM(remote_photo_path) != '' "
            "AND local_photo_path IS NOT NULL AND TRIM(local_photo_path) != '' "
            "AND id NOT IN (SELECT entity_id FROM sync_outbox WHERE entity_type = 'publication')",
        whereArgs: [PublicationSyncStatus.synced.dbValue],
      );
      if (candidates.isEmpty) return const <String>[];

      final candidatePaths = <String>{};
      for (final row in candidates) {
        final id = row['id'] as String;
        final path = (row['local_photo_path'] as String?)?.trim();
        if (path != null && path.isNotEmpty) {
          candidatePaths.add(path);
        }
        await txn.update(
          'publications',
          {'local_photo_path': null},
          where: 'id = ?',
          whereArgs: [id],
        );
      }

      final remainingRows = await txn.query(
        'publications',
        columns: ['local_photo_path'],
        where: "local_photo_path IS NOT NULL AND TRIM(local_photo_path) != ''",
      );
      final stillReferenced = <String>{
        for (final row in remainingRows)
          if (row['local_photo_path'] is String)
            (row['local_photo_path'] as String).trim(),
      };
      return candidatePaths
          .where((p) => !stillReferenced.contains(p))
          .toList(growable: false);
    });

    var deleted = 0;
    for (final path in pathsToDelete) {
      if (!path.contains('lost_found_photos')) continue;
      try {
        final file = File(path);
        if (await file.exists()) {
          await file.delete();
          deleted++;
        }
      } catch (_) {}
    }
    return deleted;
  }

  Future<DateTime?> getUserSyncCursor(String userId) async {
    ensureRemoteEligibleOwnerId(userId);
    final key = 'sync_cursor:${userId.trim().toLowerCase()}';
    final rows = await (await db).query(
      'session_meta',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return DateTime.tryParse(rows.first['value']! as String)?.toUtc();
  }

  Future<void> saveUserSyncCursor(String userId, DateTime cursorUtc) async {
    ensureRemoteEligibleOwnerId(userId);
    final key = 'sync_cursor:${userId.trim().toLowerCase()}';
    await (await db).insert('session_meta', {
      'key': key,
      'value': cursorUtc.toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<int?> getPersistedClockOffsetMs(String userId) async {
    ensureRemoteEligibleOwnerId(userId);
    final key = 'clock_offset_ms:${userId.trim().toLowerCase()}';
    final rows = await (await db).query(
      'session_meta',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return int.tryParse(rows.first['value']! as String);
  }

  Future<void> savePersistedClockOffsetMs({
    required String userId,
    required int offsetMilliseconds,
    required DateTime serverNowUtc,
  }) async {
    ensureRemoteEligibleOwnerId(userId);
    final normUser = userId.trim().toLowerCase();
    final database = await db;
    await database.transaction((txn) async {
      await txn.insert('session_meta', {
        'key': 'clock_offset_ms:$normUser',
        'value': '$offsetMilliseconds',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await txn.insert('session_meta', {
        'key': 'clock_calibrated_at:$normUser',
        'value': serverNowUtc.toUtc().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  Future<DateTime?> getLastFullSummaryAt(String userId) async {
    ensureRemoteEligibleOwnerId(userId);
    final key = 'last_full_summary_at:${userId.trim().toLowerCase()}';
    final rows = await (await db).query(
      'session_meta',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return DateTime.tryParse(rows.first['value']! as String)?.toUtc();
  }

  Future<void> saveLastFullSummaryAt(
    String userId,
    DateTime completedAtUtc,
  ) async {
    ensureRemoteEligibleOwnerId(userId);
    final key = 'last_full_summary_at:${userId.trim().toLowerCase()}';
    await (await db).insert('session_meta', {
      'key': key,
      'value': completedAtUtc.toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<String?> getFcmToken(String userId) async {
    final database = await db;
    final rows = await database.query(
      'fcm_tokens',
      columns: ['token'],
      where: 'user_id = ?',
      whereArgs: [userId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final token = rows.first['token'] as String?;
    return (token == null || token.isEmpty) ? null : token;
  }

  Future<void> saveFcmToken(String userId, String token) async {
    final database = await db;
    await database.insert('fcm_tokens', {
      'user_id': userId,
      'token': token,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> _ensureNotBlockedByReconciliation(
    DatabaseExecutor txn,
    String publicationId,
  ) async {
    final pubRows = await txn.query(
      'publications',
      columns: ['sync_status'],
      where: 'id = ?',
      whereArgs: [publicationId],
      limit: 1,
    );
    if (pubRows.isNotEmpty &&
        pubRows.first['sync_status'] ==
            PublicationSyncStatus.reconcileRequired.dbValue) {
      throw StateError(
        'La publicación requiere reconciliación remota antes de aplicar nuevas mutaciones.',
      );
    }
    final outboxRows = await txn.query(
      'sync_outbox',
      columns: ['status'],
      where: 'entity_type = ? AND entity_id = ?',
      whereArgs: ['publication', publicationId],
      limit: 1,
    );
    if (outboxRows.isNotEmpty &&
        outboxRows.first['status'] ==
            SyncOutboxStatus.reconcileRequired.dbValue) {
      throw StateError(
        'La operación pendiente requiere reconciliación remota antes de aplicar nuevas mutaciones.',
      );
    }
  }

  Future<List<LostFoundItem>> list() async {
    return listPublications();
  }

  Future<List<LostFoundItem>> listPublications({
    bool includeDeleted = false,
  }) async {
    final rows = await (await db).query(
      'publications',
      where: includeDeleted ? null : 'deleted_at IS NULL',
      orderBy: 'created_at DESC',
    );
    return rows.map(LostFoundItem.fromMap).toList(growable: false);
  }

  Future<LostFoundItem?> getPublicationById(
    String id, {
    bool includeDeleted = false,
  }) async {
    final rows = await (await db).query(
      'publications',
      where: includeDeleted ? 'id = ?' : 'id = ? AND deleted_at IS NULL',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return LostFoundItem.fromMap(rows.first);
  }

  Future<void> save(LostFoundItem item) async {
    final database = await db;
    await database.transaction((txn) async {
      await _ensureNotBlockedByReconciliation(txn, item.id);
      await txn.insert(
        'publications',
        item.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
    await syncMatchNotifications();
  }

  Future<void> updateOwnedPublication({
    required LostFoundItem updated,
    required String actorUserId,
  }) async {
    final database = await db;
    await database.transaction((txn) async {
      final rows = await txn.query(
        'publications',
        where: 'id = ?',
        whereArgs: [updated.id],
        limit: 1,
      );
      if (rows.isEmpty) {
        throw StateError('La publicación no existe.');
      }
      final current = LostFoundItem.fromMap(rows.first);
      if (current.ownerId != actorUserId) {
        throw StateError('Solo el responsable puede editar su publicación.');
      }
      await _ensureNotBlockedByReconciliation(txn, updated.id);

      final nextLocalRevision = updated.localRevision > current.localRevision
          ? updated.localRevision
          : current.localRevision + 1;
      final itemToPersist = updated.copyWith(
        updatedAt: DateTime.now().toUtc(),
        localRevision: nextLocalRevision,
        syncStatus: current.syncStatus == PublicationSyncStatus.synced
            ? PublicationSyncStatus.pending
            : updated.syncStatus,
      );
      await txn.update(
        'publications',
        itemToPersist.toMap(),
        where: 'id = ? AND owner_id = ?',
        whereArgs: [updated.id, actorUserId],
      );
    });
    await syncMatchNotifications();
  }

  Future<void> updateStatus({
    required String id,
    required PublicationStatus status,
    required String actorUserId,
  }) async {
    final database = await db;
    LostFoundItem? currentItem;
    await database.transaction((txn) async {
      final rows = await txn.query(
        'publications',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final current = LostFoundItem.fromMap(rows.first);
      if (current.ownerId != actorUserId) {
        throw StateError('Solo el responsable puede actualizar el estado.');
      }
      await _ensureNotBlockedByReconciliation(txn, id);
      currentItem = current;

      final nowIso = DateTime.now().toUtc().toIso8601String();
      final resolvedAt = status.isResolved ? nowIso : null;
      await txn.update(
        'publications',
        {
          'status': status.name,
          'resolved_at': resolvedAt,
          'updated_at': nowIso,
          'local_revision': current.localRevision + 1,
          if (current.syncStatus == PublicationSyncStatus.synced)
            'sync_status': PublicationSyncStatus.pending.dbValue,
        },
        where: 'id = ? AND owner_id = ?',
        whereArgs: [id, actorUserId],
      );
    });

    if (currentItem != null && status.isResolved) {
      final relatedThreads = await database.query(
        'threads',
        where: 'publication_id = ?',
        whereArgs: [id],
      );
      for (final t in relatedThreads) {
        final reqId = t['requester_id'] as String;
        await recordNotificationEvent(
          AppNotificationEvent(
            id: _uuid.v4(),
            recipientId: reqId,
            kind: 'status',
            title: 'Publicación marcada como ${status.label.toLowerCase()}',
            body:
                'El objeto "${currentItem!.name}" cambió a estado ${status.label}.',
            targetRoute: '/publication/$id',
            dedupKey: 'status:$id:${status.name}:$reqId',
            createdAt: DateTime.now(),
          ),
        );
      }
    }
  }

  Future<void> deleteOwned({
    required String id,
    required String actorUserId,
  }) async {
    final database = await db;
    String? photoToDelete;
    await database.transaction((txn) async {
      final rows = await txn.query(
        'publications',
        columns: ['local_photo_path'],
        where: 'id = ? AND owner_id = ?',
        whereArgs: [id, actorUserId],
        limit: 1,
      );
      if (rows.isEmpty) {
        throw StateError('Solo el autor puede eliminar esta publicación.');
      }
      await _ensureNotBlockedByReconciliation(txn, id);
      photoToDelete = rows.first['local_photo_path'] as String?;
      final relatedThreads = await txn.query(
        'threads',
        columns: ['id'],
        where: 'publication_id = ?',
        whereArgs: [id],
      );
      for (final t in relatedThreads) {
        await txn.delete(
          'thread_messages',
          where: 'thread_id = ?',
          whereArgs: [t['id']],
        );
      }
      await txn.delete('threads', where: 'publication_id = ?', whereArgs: [id]);
      await txn.delete(
        'notification_events',
        where: 'target_route = ?',
        whereArgs: ['/publication/$id'],
      );
      await txn.delete(
        'publications',
        where: 'id = ? AND owner_id = ?',
        whereArgs: [id, actorUserId],
      );
    });
    if (photoToDelete != null && photoToDelete!.isNotEmpty) {
      try {
        final f = File(photoToDelete!);
        if (await f.exists() && f.path.contains('lost_found_photos')) {
          await f.delete();
        }
      } catch (_) {}
    }
  }

  /// Elimina una publicación de forma compatible con sincronización remota (4C.4):
  /// - Si es un borrador puramente local nunca despachado (`base_server_revision == 0`
  ///   y sin posible efecto remoto), descarta la fila y su entrada en `sync_outbox`
  ///   y retorna `false` (no requiere tombstone remoto).
  /// - Si ya existe o pudo existir remotamente, marca un tombstone local
  ///   (`deleted_at`), limpia relaciones locales y encola/consolida `delete` en
  ///   `sync_outbox` sin borrar objetos de Storage antes de la confirmación remota,
  ///   retornando `true`.
  Future<bool> deleteOwnedForRemoteSync({
    required String id,
    required String actorUserId,
    required String ownerAuthSource,
    DateTime? nowUtc,
  }) async {
    ensureRemoteEligibleOwnerId(actorUserId, authSource: ownerAuthSource);
    if (!isValidUuid(id)) {
      throw ArgumentError.value(id, 'id', 'id debe ser un UUID válido.');
    }
    final database = await db;
    final timestamp = (nowUtc ?? DateTime.now()).toUtc();
    final nowIso = timestamp.toIso8601String();
    String? localPhotoToDelete;
    var enqueuedRemoteDelete = false;

    await database.transaction((txn) async {
      final rows = await txn.query(
        'publications',
        where: 'id = ? AND owner_id = ?',
        whereArgs: [id, actorUserId],
        limit: 1,
      );
      if (rows.isEmpty) {
        throw StateError('Solo el autor puede eliminar esta publicación.');
      }
      final current = LostFoundItem.fromMap(rows.first);
      await _ensureNotBlockedByReconciliation(txn, id);
      localPhotoToDelete = current.localPhotoPath;

      final outboxRows = await txn.query(
        'sync_outbox',
        where: 'entity_type = ? AND entity_id = ?',
        whereArgs: ['publication', id],
        limit: 1,
      );
      final currentOutbox = outboxRows.isEmpty
          ? null
          : SyncOutboxEntry.fromMap(outboxRows.first);

      final hasPossibleRemoteEffect =
          current.baseServerRevision >= 1 ||
          (currentOutbox != null &&
              (currentOutbox.remoteEffectPossible ||
                  currentOutbox.firstDispatchedAt != null ||
                  currentOutbox.isClaimed));

      if (!hasPossibleRemoteEffect) {
        if (currentOutbox != null) {
          await txn.delete(
            'sync_outbox',
            where: 'id = ?',
            whereArgs: [currentOutbox.id],
          );
        }
        await _deletePublicationLocalRelations(txn, id);
        await txn.delete(
          'publications',
          where: 'id = ? AND owner_id = ?',
          whereArgs: [id, actorUserId],
        );
        enqueuedRemoteDelete = false;
        return;
      }

      // Preservar tombstone local y encolar/consolidar delete en sync_outbox.
      final nextLocalRev = current.localRevision + 1;
      await txn.update(
        'publications',
        {
          'deleted_at': nowIso,
          'updated_at': nowIso,
          'local_photo_path': null,
          'pending_remote_photo_path': null,
          'local_revision': nextLocalRev,
          'sync_status': PublicationSyncStatus.pending.dbValue,
        },
        where: 'id = ? AND owner_id = ?',
        whereArgs: [id, actorUserId],
      );
      await _deletePublicationLocalRelations(txn, id);

      final orphanUploaded =
          currentOutbox?.decodedPayload['photo_uploaded_path'];
      final deletePayload = <String, Object?>{
        'owner_id': current.ownerId,
        'owner_name': current.ownerName,
        'kind': current.kind.name,
        'name': current.name,
        'description': current.description,
        'category': current.category,
        'location': current.location,
        'event_date': current.eventDate.toUtc().toIso8601String(),
        'resolved_at': ?current.resolvedAt?.toUtc().toIso8601String(),
        'status': current.status.name,
        'remote_photo_path': ?current.remotePhotoPath,
        'photo_uploaded_path': ?(orphanUploaded is String
            ? orphanUploaded
            : null),
        'base_server_revision': current.baseServerRevision,
      };
      final encodedPayload = jsonEncode(deletePayload);
      final newMutationId = _uuid.v4();

      if (currentOutbox == null) {
        await txn.insert(
          'sync_outbox',
          SyncOutboxEntry(
            id: _uuid.v4(),
            entityType: 'publication',
            entityId: id,
            desiredOperation: SyncOutboxOperation.delete,
            mutationId: newMutationId,
            payloadJson: encodedPayload,
            localRevision: nextLocalRev,
            baseServerRevision: current.baseServerRevision,
            status: SyncOutboxStatus.pending,
            attempts: 0,
            firstDispatchedAt: null,
            initialCreateMutationId: null,
            conflictRebaseCount: 0,
            remoteEffectPossible: false,
            createdAt: timestamp,
            updatedAt: timestamp,
          ).toMap(),
        );
      } else {
        final preservedInitialCreate =
            currentOutbox.initialCreateMutationId ??
            (current.baseServerRevision == 0 ? currentOutbox.mutationId : null);
        await txn.update(
          'sync_outbox',
          {
            'desired_operation': SyncOutboxOperation.delete.dbValue,
            'mutation_id': newMutationId,
            'payload_json': encodedPayload,
            'local_revision': nextLocalRev,
            'base_server_revision': current.baseServerRevision,
            'status': SyncOutboxStatus.pending.dbValue,
            'next_retry_at': null,
            'last_error': null,
            'first_dispatched_at': null,
            'remote_effect_possible': 0,
            'initial_create_mutation_id': preservedInitialCreate,
            'updated_at': nowIso,
          },
          where: 'id = ?',
          whereArgs: [currentOutbox.id],
        );
      }
      enqueuedRemoteDelete = true;
    });

    if (localPhotoToDelete != null && localPhotoToDelete!.isNotEmpty) {
      try {
        final f = File(localPhotoToDelete!);
        if (await f.exists() && f.path.contains('lost_found_photos')) {
          await f.delete();
        }
      } catch (_) {}
    }
    await syncMatchNotifications();
    return enqueuedRemoteDelete;
  }

  // ===========================================================================
  // COLA PERSISTENTE DE SINCRONIZACIÓN (sync_outbox) + MECANISMO CAS (4C.2)
  // Sin llamadas de red ni envío remoto a Supabase en esta subetapa.
  // ===========================================================================

  /// Registra o consolida una operación pendiente en `sync_outbox` para una
  /// entidad elegible remotamente, respetando la barrera `reconcile_required`
  /// y preservando el estado `in_flight_*` si existe un intento activo.
  Future<SyncOutboxEntry> enqueueSyncOutbox({
    String entityType = 'publication',
    required String entityId,
    required String ownerId,
    String? ownerAuthSource,
    required SyncOutboxOperation operation,
    required Map<String, Object?> payload,
    required int localRevision,
    required int baseServerRevision,
    String? mutationId,
    DateTime? nowUtc,
  }) async {
    ensureRemoteEligibleOwnerId(ownerId, authSource: ownerAuthSource);
    if (!isValidUuid(entityId)) {
      throw ArgumentError.value(
        entityId,
        'entityId',
        'entityId debe ser un UUID válido para sincronización remota.',
      );
    }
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
    final resolvedMutationId = mutationId ?? _uuid.v4();
    if (!isValidUuid(resolvedMutationId)) {
      throw ArgumentError.value(
        resolvedMutationId,
        'mutationId',
        'mutationId debe ser un UUID válido.',
      );
    }

    final database = await db;
    final timestamp = (nowUtc ?? DateTime.now()).toUtc();
    final timestampIso = timestamp.toIso8601String();
    final encodedPayload = jsonEncode(payload);

    return database.transaction((txn) async {
      await _ensureNotBlockedByReconciliation(txn, entityId);

      final existingRows = await txn.query(
        'sync_outbox',
        where: 'entity_type = ? AND entity_id = ?',
        whereArgs: [entityType, entityId],
        limit: 1,
      );

      if (existingRows.isEmpty) {
        final initialCreateMutId =
            (operation == SyncOutboxOperation.upsert && baseServerRevision == 0)
            ? resolvedMutationId
            : null;
        final created = SyncOutboxEntry(
          id: _uuid.v4(),
          entityType: entityType,
          entityId: entityId,
          desiredOperation: operation,
          mutationId: resolvedMutationId,
          payloadJson: encodedPayload,
          localRevision: localRevision,
          baseServerRevision: baseServerRevision,
          status: SyncOutboxStatus.pending,
          attempts: 0,
          firstDispatchedAt: null,
          initialCreateMutationId: initialCreateMutId,
          conflictRebaseCount: 0,
          remoteEffectPossible: false,
          createdAt: timestamp,
          updatedAt: timestamp,
        );
        await txn.insert('sync_outbox', created.toMap());
        return created;
      }

      final current = SyncOutboxEntry.fromMap(existingRows.first);
      final isPureOfflineDraft =
          !current.remoteEffectPossible &&
          !current.isClaimed &&
          current.firstDispatchedAt == null;

      final nextMutationId = isPureOfflineDraft
          ? (mutationId ?? current.mutationId)
          : (mutationId ?? _uuid.v4());
      final preservedInitialCreate =
          current.initialCreateMutationId ??
          ((operation == SyncOutboxOperation.upsert &&
                  baseServerRevision == 0 &&
                  isPureOfflineDraft)
              ? nextMutationId
              : null);

      await txn.update(
        'sync_outbox',
        {
          'desired_operation': operation.dbValue,
          'mutation_id': nextMutationId,
          'payload_json': encodedPayload,
          'local_revision': localRevision,
          'base_server_revision': baseServerRevision,
          'status': SyncOutboxStatus.pending.dbValue,
          'next_retry_at': null,
          'last_error': null,
          'initial_create_mutation_id': preservedInitialCreate,
          'updated_at': timestampIso,
        },
        where: 'id = ?',
        whereArgs: [current.id],
      );

      final updatedRows = await txn.query(
        'sync_outbox',
        where: 'id = ?',
        whereArgs: [current.id],
        limit: 1,
      );
      return SyncOutboxEntry.fromMap(updatedRows.first);
    });
  }

  Future<SyncOutboxEntry?> getOutboxEntry({
    String entityType = 'publication',
    required String entityId,
  }) async {
    final rows = await (await db).query(
      'sync_outbox',
      where: 'entity_type = ? AND entity_id = ?',
      whereArgs: [entityType, entityId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return SyncOutboxEntry.fromMap(rows.first);
  }

  Future<SyncOutboxEntry?> getOutboxEntryById(String id) async {
    final rows = await (await db).query(
      'sync_outbox',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return SyncOutboxEntry.fromMap(rows.first);
  }

  Future<List<SyncOutboxEntry>> listOutboxEntries({
    SyncOutboxStatus? status,
  }) async {
    final rows = await (await db).query(
      'sync_outbox',
      where: status == null ? null : 'status = ?',
      whereArgs: status == null ? null : [status.dbValue],
      orderBy: 'created_at ASC',
    );
    return rows.map(SyncOutboxEntry.fromMap).toList(growable: false);
  }

  /// Reclama atómicamente mediante Compare-And-Set (CAS) una operación
  /// específica de `sync_outbox` solo si no está ya en vuelo (`in_flight_op_id IS NULL`)
  /// y su estado/ventana de reintento lo permiten.
  Future<SyncOutboxEntry?> claimOutboxOperationCas(
    String outboxId, {
    String? customClaimToken,
    DateTime? nowUtc,
  }) async {
    final claimToken = customClaimToken ?? _uuid.v4();
    if (claimToken.trim().isEmpty) {
      throw ArgumentError.value(
        claimToken,
        'customClaimToken',
        'El token de reclamación CAS no puede estar vacío.',
      );
    }
    final nowIso = (nowUtc ?? DateTime.now()).toUtc().toIso8601String();
    final database = await db;

    return database.transaction((txn) async {
      final affected = await txn.rawUpdate(
        '''
        UPDATE sync_outbox
        SET in_flight_op_id = ?,
            in_flight_revision = local_revision,
            in_flight_operation = desired_operation,
            in_flight_mutation_id = mutation_id,
            updated_at = ?
        WHERE id = ?
          AND in_flight_op_id IS NULL
          AND status IN ('pending', 'retry_wait')
          AND (next_retry_at IS NULL OR next_retry_at <= ?)
        ''',
        [claimToken, nowIso, outboxId, nowIso],
      );
      if (affected != 1) {
        return null;
      }
      final rows = await txn.query(
        'sync_outbox',
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [outboxId, claimToken],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      return SyncOutboxEntry.fromMap(rows.first);
    });
  }

  /// Reclama atómicamente la siguiente operación elegible de `sync_outbox`
  /// en orden FIFO usando CAS sobre `in_flight_op_id IS NULL`.
  Future<SyncOutboxEntry?> claimNextReadyOutboxOperationCas({
    DateTime? nowUtc,
  }) async {
    final claimToken = _uuid.v4();
    final nowIso = (nowUtc ?? DateTime.now()).toUtc().toIso8601String();
    final database = await db;

    return database.transaction((txn) async {
      final candidates = await txn.query(
        'sync_outbox',
        columns: ['id'],
        where: "in_flight_op_id IS NULL AND status IN ('pending', 'retry_wait') AND (next_retry_at IS NULL OR next_retry_at <= ?)",
        whereArgs: [nowIso],
        orderBy: 'created_at ASC',
        limit: 1,
      );
      if (candidates.isEmpty) return null;
      final targetId = candidates.first['id']! as String;

      final affected = await txn.rawUpdate(
        '''
        UPDATE sync_outbox
        SET in_flight_op_id = ?,
            in_flight_revision = local_revision,
            in_flight_operation = desired_operation,
            in_flight_mutation_id = mutation_id,
            updated_at = ?
        WHERE id = ?
          AND in_flight_op_id IS NULL
          AND status IN ('pending', 'retry_wait')
          AND (next_retry_at IS NULL OR next_retry_at <= ?)
        ''',
        [claimToken, nowIso, targetId, nowIso],
      );
      if (affected != 1) return null;

      final claimedRows = await txn.query(
        'sync_outbox',
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [targetId, claimToken],
        limit: 1,
      );
      if (claimedRows.isEmpty) return null;
      return SyncOutboxEntry.fromMap(claimedRows.first);
    });
  }

  /// Registra bajo CAS el inicio del despacho de red: fija `remote_effect_possible = 1`,
  /// sella `first_dispatched_at` de forma inmutable (`COALESCE`) e incrementa `attempts`.
  Future<bool> markOutboxDispatchedCas({
    required String outboxId,
    required String claimToken,
    DateTime? dispatchedAtUtc,
  }) async {
    final nowIso = (dispatchedAtUtc ?? DateTime.now())
        .toUtc()
        .toIso8601String();
    final affected = await (await db).rawUpdate(
      '''
      UPDATE sync_outbox
      SET remote_effect_possible = 1,
          first_dispatched_at = COALESCE(first_dispatched_at, ?),
          attempts = attempts + 1,
          updated_at = ?
      WHERE id = ? AND in_flight_op_id = ?
      ''',
      [nowIso, nowIso, outboxId, claimToken],
    );
    return affected == 1;
  }

  /// Registra bajo CAS un fallo o pausa (`retry_wait`, `conflict_paused`,
  /// `reconcile_required`, `failed_permanent`) liberando el lock `in_flight_*`
  /// y conservando `mutation_id`, `first_dispatched_at` y `remote_effect_possible`.
  Future<bool> recordOutboxFailureCas({
    required String outboxId,
    required String claimToken,
    required SyncOutboxStatus nextStatus,
    required String errorMessage,
    DateTime? nextRetryAtUtc,
    bool incrementConflictRebaseCount = false,
    bool incrementAttempts = false,
    DateTime? nowUtc,
  }) async {
    final nowIso = (nowUtc ?? DateTime.now()).toUtc().toIso8601String();
    final retryIso = nextRetryAtUtc?.toUtc().toIso8601String();
    final database = await db;

    return database.transaction((txn) async {
      final rows = await txn.query(
        'sync_outbox',
        columns: [
          'entity_type',
          'entity_id',
          'conflict_rebase_count',
          'attempts',
        ],
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [outboxId, claimToken],
        limit: 1,
      );
      if (rows.isEmpty) return false;

      final currentRebase =
          (rows.first['conflict_rebase_count'] as num?)?.toInt() ?? 0;
      final currentAttempts = (rows.first['attempts'] as num?)?.toInt() ?? 0;
      final affected = await txn.update(
        'sync_outbox',
        {
          'status': nextStatus.dbValue,
          'last_error': errorMessage,
          'next_retry_at': retryIso,
          'attempts': incrementAttempts ? currentAttempts + 1 : currentAttempts,
          'conflict_rebase_count': incrementConflictRebaseCount
              ? currentRebase + 1
              : currentRebase,
          'in_flight_op_id': null,
          'in_flight_revision': null,
          'in_flight_operation': null,
          'in_flight_mutation_id': null,
          'updated_at': nowIso,
        },
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [outboxId, claimToken],
      );
      if (affected != 1) return false;

      if (rows.first['entity_type'] == 'publication') {
        final pubSyncStatus = switch (nextStatus) {
          SyncOutboxStatus.reconcileRequired =>
            PublicationSyncStatus.reconcileRequired,
          SyncOutboxStatus.conflictPaused => PublicationSyncStatus.conflict,
          SyncOutboxStatus.failedPermanent => PublicationSyncStatus.error,
          _ => PublicationSyncStatus.pending,
        };
        await txn.update(
          'publications',
          {'sync_status': pubSyncStatus.dbValue},
          where: 'id = ?',
          whereArgs: [rows.first['entity_id']],
        );
      }
      return true;
    });
  }

  /// Registra bajo CAS que el binario de la fotografía pendiente ya fue subido
  /// al bucket privado, evitando re-subidas si falla posteriormente la llamada RPC.
  Future<bool> markOutboxPhotoUploadedCas({
    required String outboxId,
    required String claimToken,
    required String uploadedObjectPath,
    DateTime? nowUtc,
  }) async {
    final nowIso = (nowUtc ?? DateTime.now()).toUtc().toIso8601String();
    final database = await db;

    return database.transaction((txn) async {
      final rows = await txn.query(
        'sync_outbox',
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [outboxId, claimToken],
        limit: 1,
      );
      if (rows.isEmpty) return false;

      final current = SyncOutboxEntry.fromMap(rows.first);
      final updatedPayload = Map<String, Object?>.from(current.decodedPayload)
        ..['photo_uploaded_path'] = uploadedObjectPath;
      final affected = await txn.update(
        'sync_outbox',
        {'payload_json': jsonEncode(updatedPayload), 'updated_at': nowIso},
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [outboxId, claimToken],
      );
      return affected == 1;
    });
  }

  /// Tras crear la publicación remota en el Paso 1 (H-14 con `p_photo_path = null`),
  /// avanza la misma entrada de `sync_outbox` a `base_server_revision = appliedServerRevision`
  /// con un nuevo `mutation_id` para ejecutar la subida y asociación de `pending_remote_photo_path`.
  Future<bool> advanceOutboxAfterCreationForPendingPhotoCas({
    required String outboxId,
    required String claimToken,
    required int appliedServerRevision,
    required String nextMutationId,
    DateTime? syncedAtUtc,
  }) async {
    if (appliedServerRevision < 1) {
      throw ArgumentError.value(
        appliedServerRevision,
        'appliedServerRevision',
        'appliedServerRevision debe ser >= 1.',
      );
    }
    if (!isValidUuid(nextMutationId)) {
      throw ArgumentError.value(
        nextMutationId,
        'nextMutationId',
        'nextMutationId debe ser un UUID válido.',
      );
    }
    final nowIso = (syncedAtUtc ?? DateTime.now()).toUtc().toIso8601String();
    final database = await db;

    return database.transaction((txn) async {
      final rows = await txn.query(
        'sync_outbox',
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [outboxId, claimToken],
        limit: 1,
      );
      if (rows.isEmpty) return false;
      final entry = SyncOutboxEntry.fromMap(rows.first);
      final updatedPayload = Map<String, Object?>.from(entry.decodedPayload)
        ..['base_server_revision'] = appliedServerRevision;

      final updated = await txn.update(
        'sync_outbox',
        {
          'mutation_id': nextMutationId,
          'payload_json': jsonEncode(updatedPayload),
          'base_server_revision': appliedServerRevision,
          'status': SyncOutboxStatus.pending.dbValue,
          'attempts': 0,
          'next_retry_at': null,
          'last_error': null,
          'first_dispatched_at': null,
          'remote_effect_possible': 0,
          'in_flight_op_id': null,
          'in_flight_revision': null,
          'in_flight_operation': null,
          'in_flight_mutation_id': null,
          'updated_at': nowIso,
        },
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [outboxId, claimToken],
      );
      if (updated != 1) return false;

      if (entry.entityType == 'publication') {
        await txn.update(
          'publications',
          {
            'base_server_revision': appliedServerRevision,
            'sync_status': PublicationSyncStatus.pending.dbValue,
            'remote_synced_at': nowIso,
          },
          where: 'id = ?',
          whereArgs: [entry.entityId],
        );
      }
      return true;
    });
  }

  /// Permite reintentar manualmente una publicación en `retry_wait` o
  /// `failed_permanent` sin saltar nunca `conflict_paused` ni `reconcile_required`.
  Future<bool> resetOutboxEntryForManualRetry({
    required String publicationId,
    DateTime? nowUtc,
  }) async {
    final nowIso = (nowUtc ?? DateTime.now()).toUtc().toIso8601String();
    final database = await db;

    return database.transaction((txn) async {
      final rows = await txn.query(
        'sync_outbox',
        where: 'entity_type = ? AND entity_id = ?',
        whereArgs: ['publication', publicationId],
        limit: 1,
      );
      if (rows.isEmpty) return false;
      final current = SyncOutboxEntry.fromMap(rows.first);
      if (current.isClaimed) return false;
      if (current.status != SyncOutboxStatus.retryWait &&
          current.status != SyncOutboxStatus.failedPermanent) {
        return false;
      }

      final affected = await txn.update(
        'sync_outbox',
        {
          'status': SyncOutboxStatus.pending.dbValue,
          'next_retry_at': null,
          'last_error': null,
          'updated_at': nowIso,
        },
        where: 'id = ? AND in_flight_op_id IS NULL',
        whereArgs: [current.id],
      );
      if (affected != 1) return false;

      await txn.update(
        'publications',
        {'sync_status': PublicationSyncStatus.pending.dbValue},
        where: 'id = ?',
        whereArgs: [publicationId],
      );
      return true;
    });
  }

  /// Cierra o avanza bajo CAS una operación confirmada remotamente:
  /// - Si `local_revision == in_flight_revision`, elimina la fila de `sync_outbox`
  ///   y marca la publicación como `synced` con `base_server_revision`.
  /// - Si `local_revision > in_flight_revision` (hubo una edición local posterior
  ///   mientras estaba en vuelo), conserva `sync_outbox` en `pending` y actualiza
  ///   `base_server_revision = appliedServerRevision` sin perder el cambio nuevo.
  Future<bool> completeOutboxOperationCas({
    required String outboxId,
    required String claimToken,
    required int appliedServerRevision,
    DateTime? syncedAtUtc,
    String? confirmedRemotePhotoPath,
    bool clearRemotePhotoPath = false,
  }) async {
    if (appliedServerRevision < 1) {
      throw ArgumentError.value(
        appliedServerRevision,
        'appliedServerRevision',
        'appliedServerRevision debe ser >= 1.',
      );
    }
    final nowIso = (syncedAtUtc ?? DateTime.now()).toUtc().toIso8601String();
    final database = await db;

    return database.transaction((txn) async {
      final rows = await txn.query(
        'sync_outbox',
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [outboxId, claimToken],
        limit: 1,
      );
      if (rows.isEmpty) return false;

      final entry = SyncOutboxEntry.fromMap(rows.first);
      final inFlightRev = entry.inFlightRevision ?? entry.localRevision;

      String? currentPendingRemotePhoto;
      if (entry.entityType == 'publication') {
        final pubRows = await txn.query(
          'publications',
          columns: ['pending_remote_photo_path'],
          where: 'id = ?',
          whereArgs: [entry.entityId],
          limit: 1,
        );
        if (pubRows.isNotEmpty) {
          currentPendingRemotePhoto =
              pubRows.first['pending_remote_photo_path'] as String?;
        }
      }

      if (entry.localRevision <= inFlightRev) {
        final deleted = await txn.delete(
          'sync_outbox',
          where: 'id = ? AND in_flight_op_id = ?',
          whereArgs: [outboxId, claimToken],
        );
        if (deleted != 1) return false;

        if (entry.entityType == 'publication') {
          final pubUpdate = <String, Object?>{
            'base_server_revision': appliedServerRevision,
            'sync_status': PublicationSyncStatus.synced.dbValue,
            'remote_synced_at': nowIso,
          };
          if (confirmedRemotePhotoPath != null) {
            pubUpdate['remote_photo_path'] = confirmedRemotePhotoPath;
            if (currentPendingRemotePhoto == confirmedRemotePhotoPath) {
              pubUpdate['pending_remote_photo_path'] = null;
            }
          } else if (clearRemotePhotoPath) {
            pubUpdate['remote_photo_path'] = null;
          }
          await txn.update(
            'publications',
            pubUpdate,
            where: 'id = ?',
            whereArgs: [entry.entityId],
          );
        }
        return true;
      }

      // Edición local concurrente posterior al intento confirmado: avanzar base_server_revision
      // y liberar el intento en vuelo sin cerrar la nueva mutación deseada.
      final nextPayload = Map<String, Object?>.from(entry.decodedPayload)
        ..['base_server_revision'] = appliedServerRevision
        ..remove('photo_uploaded_path');
      if (confirmedRemotePhotoPath != null) {
        nextPayload['remote_photo_path'] = confirmedRemotePhotoPath;
      } else if (clearRemotePhotoPath) {
        nextPayload.remove('remote_photo_path');
      }

      final updated = await txn.update(
        'sync_outbox',
        {
          'payload_json': jsonEncode(nextPayload),
          'base_server_revision': appliedServerRevision,
          'status': SyncOutboxStatus.pending.dbValue,
          'attempts': 0,
          'next_retry_at': null,
          'last_error': null,
          'first_dispatched_at': null,
          'remote_effect_possible': 0,
          'in_flight_op_id': null,
          'in_flight_revision': null,
          'in_flight_operation': null,
          'in_flight_mutation_id': null,
          'updated_at': nowIso,
        },
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [outboxId, claimToken],
      );
      if (updated != 1) return false;

      if (entry.entityType == 'publication') {
        final pubUpdate = <String, Object?>{
          'base_server_revision': appliedServerRevision,
          'sync_status': PublicationSyncStatus.pending.dbValue,
          'remote_synced_at': nowIso,
        };
        if (confirmedRemotePhotoPath != null) {
          pubUpdate['remote_photo_path'] = confirmedRemotePhotoPath;
          if (currentPendingRemotePhoto == confirmedRemotePhotoPath) {
            pubUpdate['pending_remote_photo_path'] = null;
          }
        } else if (clearRemotePhotoPath) {
          pubUpdate['remote_photo_path'] = null;
        }
        await txn.update(
          'publications',
          pubUpdate,
          where: 'id = ?',
          whereArgs: [entry.entityId],
        );
      }
      return true;
    });
  }

  /// Recupera operaciones que quedaron con `in_flight_op_id` tras un cierre
  /// abrupto de proceso, conservando intactos `mutation_id`, `first_dispatched_at`
  /// y `remote_effect_possible`.
  Future<int> recoverStaleInFlightOutboxOperations({DateTime? nowUtc}) async {
    final nowIso = (nowUtc ?? DateTime.now()).toUtc().toIso8601String();
    return (await db).update('sync_outbox', {
      'status': SyncOutboxStatus.retryWait.dbValue,
      'in_flight_op_id': null,
      'in_flight_revision': null,
      'in_flight_operation': null,
      'in_flight_mutation_id': null,
      'updated_at': nowIso,
    }, where: 'in_flight_op_id IS NOT NULL');
  }

  /// Reclama atómicamente la siguiente operación elegible perteneciente a
  /// [ownerId] en orden FIFO sin interferir con entradas de otras cuentas.
  Future<SyncOutboxEntry?> claimNextReadyOutboxOperationForOwnerCas({
    required String ownerId,
    DateTime? nowUtc,
  }) async {
    ensureRemoteEligibleOwnerId(ownerId);
    final normOwner = ownerId.trim().toLowerCase();
    final claimToken = _uuid.v4();
    final nowIso = (nowUtc ?? DateTime.now()).toUtc().toIso8601String();
    final database = await db;

    return database.transaction((txn) async {
      final candidates = await txn.query(
        'sync_outbox',
        where: "in_flight_op_id IS NULL AND status IN ('pending', 'retry_wait') AND (next_retry_at IS NULL OR next_retry_at <= ?)",
        whereArgs: [nowIso],
        orderBy: 'created_at ASC',
      );
      String? targetId;
      for (final row in candidates) {
        try {
          final payload = jsonDecode(
            row['payload_json']! as String,
          ) as Map<String, Object?>;
          final rowOwner = (payload['owner_id'] as String?)
              ?.trim()
              .toLowerCase();
          if (rowOwner == normOwner) {
            targetId = row['id']! as String;
            break;
          }
        } catch (_) {}
      }
      if (targetId == null) return null;

      final affected = await txn.rawUpdate(
        '''
        UPDATE sync_outbox
        SET in_flight_op_id = ?,
            in_flight_revision = local_revision,
            in_flight_operation = desired_operation,
            in_flight_mutation_id = mutation_id,
            updated_at = ?
        WHERE id = ?
          AND in_flight_op_id IS NULL
          AND status IN ('pending', 'retry_wait')
          AND (next_retry_at IS NULL OR next_retry_at <= ?)
        ''',
        [claimToken, nowIso, targetId, nowIso],
      );
      if (affected != 1) return null;

      final claimedRows = await txn.query(
        'sync_outbox',
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [targetId, claimToken],
        limit: 1,
      );
      if (claimedRows.isEmpty) return null;
      return SyncOutboxEntry.fromMap(claimedRows.first);
    });
  }

  /// Ejecuta bajo CAS un rebase automático tras `conflict_version`,
  /// incrementando `conflict_rebase_count`, fijando `base_server_revision`
  /// y asignando un nuevo `mutation_id` para el reintento sobre la nueva base.
  Future<bool> rebaseOutboxAfterConflictCas({
    required String outboxId,
    required String claimToken,
    required int newBaseServerRevision,
    required String newMutationId,
    String? reasonMessage,
    DateTime? nowUtc,
  }) async {
    if (newBaseServerRevision < 1) {
      throw ArgumentError.value(
        newBaseServerRevision,
        'newBaseServerRevision',
        'newBaseServerRevision debe ser >= 1.',
      );
    }
    if (!isValidUuid(newMutationId)) {
      throw ArgumentError.value(
        newMutationId,
        'newMutationId',
        'newMutationId debe ser un UUID válido.',
      );
    }
    final nowIso = (nowUtc ?? DateTime.now()).toUtc().toIso8601String();
    final database = await db;

    return database.transaction((txn) async {
      final rows = await txn.query(
        'sync_outbox',
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [outboxId, claimToken],
        limit: 1,
      );
      if (rows.isEmpty) return false;
      final current = SyncOutboxEntry.fromMap(rows.first);
      final updatedPayload = Map<String, Object?>.from(current.decodedPayload)
        ..['base_server_revision'] = newBaseServerRevision;

      final affected = await txn.update(
        'sync_outbox',
        {
          'mutation_id': newMutationId,
          'payload_json': jsonEncode(updatedPayload),
          'base_server_revision': newBaseServerRevision,
          'status': SyncOutboxStatus.pending.dbValue,
          'attempts': 0,
          'next_retry_at': null,
          'last_error': reasonMessage,
          'first_dispatched_at': null,
          'remote_effect_possible': 0,
          'conflict_rebase_count': current.conflictRebaseCount + 1,
          'in_flight_op_id': null,
          'in_flight_revision': null,
          'in_flight_operation': null,
          'in_flight_mutation_id': null,
          'updated_at': nowIso,
        },
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [outboxId, claimToken],
      );
      if (affected != 1) return false;

      if (current.entityType == 'publication') {
        await txn.update(
          'publications',
          {
            'base_server_revision': newBaseServerRevision,
            'sync_status': PublicationSyncStatus.pending.dbValue,
          },
          where: 'id = ?',
          whereArgs: [current.entityId],
        );
      }
      return true;
    });
  }

  /// Cierra bajo CAS una operación `delete` confirmada por el servidor
  /// (`applied_tombstone` o `already_deleted`), marcando el tombstone local
  /// y limpiando hilos/avisos asociados.
  Future<bool> completeOutboxTombstoneCas({
    required String outboxId,
    required String claimToken,
    required int effectiveServerRevision,
    required DateTime deletedAtUtc,
    DateTime? syncedAtUtc,
  }) async {
    final nowIso = (syncedAtUtc ?? DateTime.now()).toUtc().toIso8601String();
    final deletedIso = deletedAtUtc.toUtc().toIso8601String();
    final database = await db;
    String? localPhotoToDelete;

    final ok = await database.transaction((txn) async {
      final rows = await txn.query(
        'sync_outbox',
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [outboxId, claimToken],
        limit: 1,
      );
      if (rows.isEmpty) return false;
      final entry = SyncOutboxEntry.fromMap(rows.first);

      final deleted = await txn.delete(
        'sync_outbox',
        where: 'id = ? AND in_flight_op_id = ?',
        whereArgs: [outboxId, claimToken],
      );
      if (deleted != 1) return false;

      if (entry.entityType == 'publication') {
        final pubRows = await txn.query(
          'publications',
          columns: ['local_photo_path'],
          where: 'id = ?',
          whereArgs: [entry.entityId],
          limit: 1,
        );
        if (pubRows.isNotEmpty) {
          localPhotoToDelete = pubRows.first['local_photo_path'] as String?;
          await txn.update(
            'publications',
            {
              'deleted_at': deletedIso,
              'updated_at': deletedIso,
              'local_photo_path': null,
              'remote_photo_path': null,
              'pending_remote_photo_path': null,
              'base_server_revision': effectiveServerRevision,
              'sync_status': PublicationSyncStatus.synced.dbValue,
              'remote_synced_at': nowIso,
            },
            where: 'id = ?',
            whereArgs: [entry.entityId],
          );
        }
        await _deletePublicationLocalRelations(txn, entry.entityId);
      }
      return true;
    });

    if (ok && localPhotoToDelete != null && localPhotoToDelete!.isNotEmpty) {
      try {
        final f = File(localPhotoToDelete!);
        if (await f.exists() && f.path.contains('lost_found_photos')) {
          await f.delete();
        }
      } catch (_) {}
    }
    return ok;
  }

  Future<void> _deletePublicationLocalRelations(
    DatabaseExecutor txn,
    String publicationId,
  ) async {
    final relatedThreads = await txn.query(
      'threads',
      columns: ['id'],
      where: 'publication_id = ?',
      whereArgs: [publicationId],
    );
    for (final t in relatedThreads) {
      await txn.delete(
        'thread_messages',
        where: 'thread_id = ?',
        whereArgs: [t['id']],
      );
    }
    await txn.delete(
      'threads',
      where: 'publication_id = ?',
      whereArgs: [publicationId],
    );
    await txn.delete(
      'notification_events',
      where: 'target_route = ?',
      whereArgs: ['/publication/$publicationId'],
    );
  }

  /// Aplica una fila activa recibida por pull/resumen únicamente si la entidad
  /// no tiene operaciones pendientes en `sync_outbox` ni estado local sucio/en conflicto.
  Future<bool> applyRemotePublicationIfClean({
    required LostFoundItem remoteItem,
    required int serverRevision,
    DateTime? syncedAtUtc,
    bool allowOverwriteAfterConfirmedSync = false,
  }) async {
    final nowIso = (syncedAtUtc ?? DateTime.now()).toUtc().toIso8601String();
    final database = await db;

    return database.transaction((txn) async {
      final outboxRows = await txn.query(
        'sync_outbox',
        columns: ['id'],
        where: 'entity_type = ? AND entity_id = ?',
        whereArgs: ['publication', remoteItem.id],
        limit: 1,
      );
      if (outboxRows.isNotEmpty) {
        return false;
      }

      final localRows = await txn.query(
        'publications',
        where: 'id = ?',
        whereArgs: [remoteItem.id],
        limit: 1,
      );

      String? preservedLocalPhoto;
      var nextLocalRevision = 1;

      if (localRows.isNotEmpty) {
        final local = LostFoundItem.fromMap(localRows.first);
        if (isLocalDevProfileOrId(userId: local.ownerId)) {
          return false;
        }
        if (!allowOverwriteAfterConfirmedSync &&
            local.syncStatus != PublicationSyncStatus.synced) {
          return false;
        }
        if (serverRevision < local.baseServerRevision) {
          return false;
        }
        if (local.remotePhotoPath != null &&
            local.remotePhotoPath == remoteItem.remotePhotoPath) {
          preservedLocalPhoto = local.localPhotoPath;
        }
        nextLocalRevision = local.localRevision;
      }

      final merged = remoteItem.copyWith(
        localPhotoPath: preservedLocalPhoto,
        clearPhotoPath: preservedLocalPhoto == null,
        clearPendingRemotePhotoPath: true,
        syncStatus: PublicationSyncStatus.synced,
        localRevision: nextLocalRevision,
        baseServerRevision: serverRevision,
        remoteSyncedAt: DateTime.parse(nowIso),
      );
      await txn.insert(
        'publications',
        merged.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      return true;
    });
  }

  /// Aplica un tombstone remoto o purga de resumen únicamente si la publicación
  /// local está limpia (`synced`) y sin entradas en `sync_outbox`.
  Future<bool> applyRemoteTombstoneOrPurgeIfClean({
    required String publicationId,
    int? serverRevision,
    DateTime? deletedAtUtc,
    bool purgeRow = false,
    DateTime? syncedAtUtc,
    bool allowOverwriteAfterConfirmedSync = false,
  }) async {
    final nowIso = (syncedAtUtc ?? DateTime.now()).toUtc().toIso8601String();
    final database = await db;
    String? localPhotoToDelete;

    final changed = await database.transaction((txn) async {
      final outboxRows = await txn.query(
        'sync_outbox',
        columns: ['id'],
        where: 'entity_type = ? AND entity_id = ?',
        whereArgs: ['publication', publicationId],
        limit: 1,
      );
      if (outboxRows.isNotEmpty) {
        return false;
      }

      final localRows = await txn.query(
        'publications',
        where: 'id = ?',
        whereArgs: [publicationId],
        limit: 1,
      );
      if (localRows.isEmpty) {
        return false;
      }
      final local = LostFoundItem.fromMap(localRows.first);
      if (isLocalDevProfileOrId(userId: local.ownerId)) {
        return false;
      }
      if (!allowOverwriteAfterConfirmedSync &&
          local.syncStatus != PublicationSyncStatus.synced) {
        return false;
      }
      if (serverRevision != null && serverRevision < local.baseServerRevision) {
        return false;
      }

      localPhotoToDelete = local.localPhotoPath;
      if (purgeRow) {
        await txn.delete(
          'publications',
          where: 'id = ?',
          whereArgs: [publicationId],
        );
      } else {
        final delIso = (deletedAtUtc ?? DateTime.parse(nowIso))
            .toUtc()
            .toIso8601String();
        await txn.update(
          'publications',
          {
            'deleted_at': delIso,
            'updated_at': delIso,
            'local_photo_path': null,
            'remote_photo_path': null,
            'pending_remote_photo_path': null,
            'base_server_revision': ?serverRevision,
            'sync_status': PublicationSyncStatus.synced.dbValue,
            'remote_synced_at': nowIso,
          },
          where: 'id = ?',
          whereArgs: [publicationId],
        );
      }
      await _deletePublicationLocalRelations(txn, publicationId);
      return true;
    });

    if (changed &&
        localPhotoToDelete != null &&
        localPhotoToDelete!.isNotEmpty) {
      try {
        final f = File(localPhotoToDelete!);
        if (await f.exists() && f.path.contains('lost_found_photos')) {
          await f.delete();
        }
      } catch (_) {}
    }
    return changed;
  }

  /// Actualiza atómicamente el resultado de `reconcileExpiredPublication`:
  /// - Puede cerrar `sync_outbox` adoptando el estado del servidor (activo, tombstone o ausente).
  /// - Puede pausar en `conflict_paused` sin alterar jamás `first_dispatched_at`.
  /// - Puede emitir un NUEVO `mutation_id` anclado a `verifiedServerRevision` cuando se autoriza reemitir.
  Future<void> applyExpiredReconciliationDecision({
    required String publicationId,
    required String expectedOutboxId,
    required String mode, // 'adopt_remote' | 'conflict_paused' | 'reissue_new'
    LostFoundItem? remoteActiveItem,
    int? verifiedServerRevision,
    DateTime? remoteDeletedAtUtc,
    String? newMutationId,
    String? statusReason,
    DateTime? nowUtc,
  }) async {
    final nowIso = (nowUtc ?? DateTime.now()).toUtc().toIso8601String();
    final database = await db;

    await database.transaction((txn) async {
      final rows = await txn.query(
        'sync_outbox',
        where: 'id = ? AND entity_type = ? AND entity_id = ?',
        whereArgs: [expectedOutboxId, 'publication', publicationId],
        limit: 1,
      );
      if (rows.isEmpty) {
        throw StateError(
          'No se encontró la operación expirada en sync_outbox.',
        );
      }
      final current = SyncOutboxEntry.fromMap(rows.first);
      if (current.isClaimed) {
        throw StateError(
          'No se puede reconciliar una operación que continúa en vuelo.',
        );
      }

      if (mode == 'conflict_paused') {
        // Conserva intacto first_dispatched_at y mutation_id original.
        await txn.update(
          'sync_outbox',
          {
            'status': SyncOutboxStatus.conflictPaused.dbValue,
            'base_server_revision': ?verifiedServerRevision,
            'last_error': statusReason ?? 'CONFLICT_DURING_RECONCILIATION',
            'updated_at': nowIso,
          },
          where: 'id = ?',
          whereArgs: [current.id],
        );
        await txn.update(
          'publications',
          {
            'sync_status': PublicationSyncStatus.conflict.dbValue,
            'base_server_revision': ?verifiedServerRevision,
          },
          where: 'id = ?',
          whereArgs: [publicationId],
        );
        return;
      }

      if (mode == 'reissue_new') {
        if (newMutationId == null ||
            !isValidUuid(newMutationId) ||
            newMutationId == current.mutationId) {
          throw ArgumentError.value(
            newMutationId,
            'newMutationId',
            'La reemisión tras reconciliación exige un mutation_id nuevo y distinto.',
          );
        }
        final baseRev = verifiedServerRevision ?? 0;
        final updatedPayload = Map<String, Object?>.from(current.decodedPayload)
          ..['base_server_revision'] = baseRev;

        await txn.update(
          'sync_outbox',
          {
            'mutation_id': newMutationId,
            'payload_json': jsonEncode(updatedPayload),
            'base_server_revision': baseRev,
            'status': SyncOutboxStatus.pending.dbValue,
            'attempts': 0,
            'next_retry_at': null,
            'last_error': null,
            'first_dispatched_at': null,
            'initial_create_mutation_id': baseRev == 0 ? newMutationId : null,
            'conflict_rebase_count': 0,
            'remote_effect_possible': 0,
            'updated_at': nowIso,
          },
          where: 'id = ?',
          whereArgs: [current.id],
        );
        await txn.update(
          'publications',
          {
            'base_server_revision': baseRev,
            'sync_status': PublicationSyncStatus.pending.dbValue,
          },
          where: 'id = ?',
          whereArgs: [publicationId],
        );
        return;
      }

      // mode == 'adopt_remote'
      await txn.delete('sync_outbox', where: 'id = ?', whereArgs: [current.id]);

      if (remoteDeletedAtUtc != null) {
        final delIso = remoteDeletedAtUtc.toUtc().toIso8601String();
        await txn.update(
          'publications',
          {
            'deleted_at': delIso,
            'updated_at': delIso,
            'local_photo_path': null,
            'remote_photo_path': null,
            'pending_remote_photo_path': null,
            'base_server_revision': ?verifiedServerRevision,
            'sync_status': PublicationSyncStatus.synced.dbValue,
            'remote_synced_at': nowIso,
          },
          where: 'id = ?',
          whereArgs: [publicationId],
        );
        await _deletePublicationLocalRelations(txn, publicationId);
      } else if (remoteActiveItem != null && verifiedServerRevision != null) {
        final localRows = await txn.query(
          'publications',
          where: 'id = ?',
          whereArgs: [publicationId],
          limit: 1,
        );
        String? preservedLocalPhoto;
        var nextLocalRev = 1;
        if (localRows.isNotEmpty) {
          final local = LostFoundItem.fromMap(localRows.first);
          nextLocalRev = local.localRevision;
          if (local.remotePhotoPath != null &&
              local.remotePhotoPath == remoteActiveItem.remotePhotoPath) {
            preservedLocalPhoto = local.localPhotoPath;
          }
        }
        final syncedItem = remoteActiveItem.copyWith(
          localPhotoPath: preservedLocalPhoto,
          clearPhotoPath: preservedLocalPhoto == null,
          clearPendingRemotePhotoPath: true,
          syncStatus: PublicationSyncStatus.synced,
          localRevision: nextLocalRev,
          baseServerRevision: verifiedServerRevision,
          remoteSyncedAt: DateTime.parse(nowIso),
        );
        await txn.insert(
          'publications',
          syncedItem.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      } else {
        // No existe en el servidor: eliminar borrador expirado descartado.
        await txn.delete(
          'publications',
          where: 'id = ?',
          whereArgs: [publicationId],
        );
        await _deletePublicationLocalRelations(txn, publicationId);
      }
    });
  }

  // ===========================================================================
  // COLA LOCAL DE LIMPIEZA DIFERIDA DE STORAGE (storage_cleanup_queue) (4C.2)
  // Únicamente persiste tareas pendientes; NO invoca Supabase Storage en 4C.2.
  // ===========================================================================

  Future<StorageCleanupTask> enqueueStorageCleanup({
    required String ownerId,
    String? ownerAuthSource,
    required String publicationId,
    required String objectPath,
    required StorageCleanupReason reason,
    String bucketId = kPublicationPhotosBucketId,
    DateTime? nowUtc,
  }) async {
    ensureRemoteEligibleOwnerId(ownerId, authSource: ownerAuthSource);
    if (!isValidUuid(publicationId)) {
      throw ArgumentError.value(
        publicationId,
        'publicationId',
        'publicationId debe ser un UUID válido.',
      );
    }
    if (!isValidCanonicalStoragePhotoPath(
      objectPath,
      expectedOwnerId: ownerId,
      expectedPublicationId: publicationId,
    )) {
      throw ArgumentError.value(
        objectPath,
        'objectPath',
        'objectPath debe cumplir {owner_id}/{publication_id}/{filename}.',
      );
    }

    final timestamp = (nowUtc ?? DateTime.now()).toUtc();
    final timestampIso = timestamp.toIso8601String();
    final database = await db;

    return database.transaction((txn) async {
      final existing = await txn.query(
        'storage_cleanup_queue',
        where: 'bucket_id = ? AND object_path = ?',
        whereArgs: [bucketId, objectPath],
        limit: 1,
      );

      if (existing.isEmpty) {
        final task = StorageCleanupTask(
          id: _uuid.v4(),
          ownerId: ownerId.trim().toLowerCase(),
          publicationId: publicationId.trim().toLowerCase(),
          bucketId: bucketId,
          objectPath: objectPath,
          reason: reason,
          status: StorageCleanupStatus.pending,
          attempts: 0,
          createdAt: timestamp,
          updatedAt: timestamp,
        );
        await txn.insert('storage_cleanup_queue', task.toMap());
        return task;
      }

      final existingId = existing.first['id']! as String;
      await txn.update(
        'storage_cleanup_queue',
        {
          'reason': reason.dbValue,
          'status': StorageCleanupStatus.pending.dbValue,
          'next_retry_at': null,
          'updated_at': timestampIso,
        },
        where: 'id = ?',
        whereArgs: [existingId],
      );
      final reloaded = await txn.query(
        'storage_cleanup_queue',
        where: 'id = ?',
        whereArgs: [existingId],
        limit: 1,
      );
      return StorageCleanupTask.fromMap(reloaded.first);
    });
  }

  Future<StorageCleanupTask?> getStorageCleanupTaskById(String id) async {
    final rows = await (await db).query(
      'storage_cleanup_queue',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return StorageCleanupTask.fromMap(rows.first);
  }

  Future<List<StorageCleanupTask>> listStorageCleanupTasks({
    StorageCleanupStatus? status,
    DateTime? readyAtOrBeforeUtc,
  }) async {
    final clauses = <String>[];
    final args = <Object?>[];
    if (status != null) {
      clauses.add('status = ?');
      args.add(status.dbValue);
    }
    if (readyAtOrBeforeUtc != null) {
      clauses.add('(next_retry_at IS NULL OR next_retry_at <= ?)');
      args.add(readyAtOrBeforeUtc.toUtc().toIso8601String());
    }
    final rows = await (await db).query(
      'storage_cleanup_queue',
      where: clauses.isEmpty ? null : clauses.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'created_at ASC',
    );
    return rows.map(StorageCleanupTask.fromMap).toList(growable: false);
  }

  Future<bool> recordStorageCleanupFailure({
    required String id,
    required StorageCleanupStatus nextStatus,
    required String errorMessage,
    DateTime? nextRetryAtUtc,
    DateTime? nowUtc,
  }) async {
    final nowIso = (nowUtc ?? DateTime.now()).toUtc().toIso8601String();
    final retryIso = nextRetryAtUtc?.toUtc().toIso8601String();
    final affected = await (await db).rawUpdate(
      '''
      UPDATE storage_cleanup_queue
      SET status = ?,
          attempts = attempts + 1,
          last_error = ?,
          next_retry_at = ?,
          updated_at = ?
      WHERE id = ?
      ''',
      [nextStatus.dbValue, errorMessage, retryIso, nowIso, id],
    );
    return affected == 1;
  }

  Future<bool> completeStorageCleanupTask(String id) async {
    final deleted = await (await db).delete(
      'storage_cleanup_queue',
      where: 'id = ?',
      whereArgs: [id],
    );
    return deleted == 1;
  }

  /// Reclama atómicamente una tarea lista de `storage_cleanup_queue` perteneciente
  /// a [ownerId], marcándola en estado `in_flight` para evitar doble ejecución.
  Future<StorageCleanupTask?> claimNextReadyStorageCleanupTaskCas({
    required String ownerId,
    DateTime? nowUtc,
  }) async {
    ensureRemoteEligibleOwnerId(ownerId);
    final normOwner = ownerId.trim().toLowerCase();
    final nowIso = (nowUtc ?? DateTime.now()).toUtc().toIso8601String();
    final database = await db;

    return database.transaction((txn) async {
      while (true) {
        final candidates = await txn.query(
          'storage_cleanup_queue',
          columns: ['id'],
          where: "owner_id = ? AND status IN ('pending', 'retry_wait') AND (next_retry_at IS NULL OR next_retry_at <= ?)",
          whereArgs: [normOwner, nowIso],
          orderBy: 'created_at ASC',
          limit: 1,
        );
        if (candidates.isEmpty) return null;
        final targetId = candidates.first['id']! as String;

        final affected = await txn.rawUpdate(
          '''
          UPDATE storage_cleanup_queue
          SET status = 'in_flight',
              updated_at = ?
          WHERE id = ?
            AND status IN ('pending', 'retry_wait')
            AND (next_retry_at IS NULL OR next_retry_at <= ?)
          ''',
          [nowIso, targetId, nowIso],
        );
        if (affected != 1) return null;

        final claimedRows = await txn.query(
          'storage_cleanup_queue',
          where: 'id = ?',
          whereArgs: [targetId],
          limit: 1,
        );
        if (claimedRows.isEmpty) return null;

        final row = claimedRows.first;
        final rowPubId = row['publication_id'] as String?;
        final rowObjectPath = row['object_path'] as String?;
        if (rowPubId == null ||
            !isValidCanonicalStoragePhotoPath(
              rowObjectPath,
              expectedOwnerId: normOwner,
              expectedPublicationId: rowPubId,
            )) {
          await txn.update(
            'storage_cleanup_queue',
            {
              'status': StorageCleanupStatus.failedPermanent.dbValue,
              'attempts': ((row['attempts'] as num?)?.toInt() ?? 0) + 1,
              'last_error': 'FORBIDDEN_FOREIGN_STORAGE_OBJECT',
              'updated_at': nowIso,
            },
            where: 'id = ?',
            whereArgs: [targetId],
          );
          continue;
        }

        return StorageCleanupTask.fromMap(row);
      }
    });
  }

  /// Recupera tareas de `storage_cleanup_queue` que quedaron en `in_flight`
  /// tras una interrupción de proceso hacia `retry_wait` para reintento seguro.
  Future<int> recoverInterruptedStorageCleanupTasks({DateTime? nowUtc}) async {
    final nowIso = (nowUtc ?? DateTime.now()).toUtc().toIso8601String();
    return (await db).update(
      'storage_cleanup_queue',
      {
        'status': StorageCleanupStatus.retryWait.dbValue,
        'next_retry_at': null,
        'updated_at': nowIso,
      },
      where: 'status = ?',
      whereArgs: [StorageCleanupStatus.inFlight.dbValue],
    );
  }

  /// Comprueba si una ruta remota aún está referenciada por alguna publicación
  /// local activa o por un `upsert` pendiente en `sync_outbox`.
  Future<bool> isStorageObjectReferencedLocally(String objectPath) async {
    final database = await db;
    final activePubs = await database.query(
      'publications',
      columns: ['id'],
      where: 'deleted_at IS NULL AND (remote_photo_path = ? OR pending_remote_photo_path = ?)',
      whereArgs: [objectPath, objectPath],
      limit: 1,
    );
    if (activePubs.isNotEmpty) return true;

    final pendingOutbox = await database.query(
      'sync_outbox',
      columns: ['payload_json'],
      where: "desired_operation = 'upsert'",
    );
    for (final row in pendingOutbox) {
      try {
        final payload =
            jsonDecode(row['payload_json']! as String) as Map<String, Object?>;
        if (payload['remote_photo_path'] == objectPath ||
            payload['pending_remote_photo_path'] == objectPath ||
            payload['photo_uploaded_path'] == objectPath) {
          return true;
        }
      } catch (_) {}
    }
    return false;
  }

  /// Registra posibles coincidencias entre objetos perdidos y encontrados activos
  /// evitando duplicar notificaciones para el mismo par `(lostId, foundId)`.
  Future<List<PotentialMatch>> syncMatchNotifications() async {
    final all = await list();
    final matches = findPotentialMatches(all);
    for (final m in matches) {
      await recordNotificationEvent(
        AppNotificationEvent(
          id: _uuid.v4(),
          recipientId: m.lostItem.ownerId,
          kind: 'match',
          title: 'Posible coincidencia para "${m.lostItem.name}"',
          body:
              'Se publicó "${m.foundItem.name}" en ${m.foundItem.location} (afinidad ${m.score}).',
          targetRoute: '/publication/${m.foundItem.id}',
          dedupKey: 'match:${m.pairKey}:${m.lostItem.ownerId}',
          createdAt: DateTime.now(),
        ),
      );
      if (m.foundItem.ownerId != m.lostItem.ownerId) {
        await recordNotificationEvent(
          AppNotificationEvent(
            id: _uuid.v4(),
            recipientId: m.foundItem.ownerId,
            kind: 'match',
            title: 'Posible dueño para "${m.foundItem.name}"',
            body:
                'Coincide parcialmente con el reporte perdido "${m.lostItem.name}".',
            targetRoute: '/publication/${m.lostItem.id}',
            dedupKey: 'match:${m.pairKey}:${m.foundItem.ownerId}',
            createdAt: DateTime.now(),
          ),
        );
      }
    }
    return matches;
  }

  Future<void> recordNotificationEvent(AppNotificationEvent event) async {
    final database = await db;
    await database.insert(
      'notification_events',
      event.toMap(),
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  Future<List<AppNotificationEvent>> listNotificationsForUser(
    String userId,
  ) async {
    final rows = await (await db).query(
      'notification_events',
      where: 'recipient_id = ?',
      whereArgs: [userId],
      orderBy: 'created_at DESC',
    );
    return rows.map(AppNotificationEvent.fromMap).toList(growable: false);
  }

  Future<void> markNotificationRead(String id) async {
    await (await db).update(
      'notification_events',
      {'read': 1},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<DirectThread> openOrCreateThread({
    required LostFoundItem publication,
    required UserProfile requester,
  }) async {
    if (publication.ownerId == requester.id) {
      throw StateError(
        'Eres el responsable de esta publicación; consulta tus conversaciones recibidas.',
      );
    }
    final database = await db;
    final existing = await database.query(
      'threads',
      where: 'publication_id = ? AND requester_id = ?',
      whereArgs: [publication.id, requester.id],
      limit: 1,
    );
    if (existing.isNotEmpty) {
      return DirectThread.fromMap(existing.first);
    }
    final thread = DirectThread(
      id: _uuid.v4(),
      publicationId: publication.id,
      publicationName: publication.name,
      ownerId: publication.ownerId,
      ownerName: publication.ownerName,
      requesterId: requester.id,
      requesterName: requester.name,
      updatedAt: DateTime.now(),
    );
    await database.insert('threads', thread.toMap());
    return thread;
  }

  Future<List<DirectThread>> listThreadsForUser(String userId) async {
    final rows = await (await db).query(
      'threads',
      where: 'owner_id = ? OR requester_id = ?',
      whereArgs: [userId, userId],
      orderBy: 'updated_at DESC',
    );
    return rows.map(DirectThread.fromMap).toList(growable: false);
  }

  Future<DirectThread> getAuthorizedThread({
    required String threadId,
    required String userId,
  }) async {
    final rows = await (await db).query(
      'threads',
      where: 'id = ?',
      whereArgs: [threadId],
      limit: 1,
    );
    if (rows.isEmpty) {
      throw StateError('La conversación solicitada no existe.');
    }
    final thread = DirectThread.fromMap(rows.first);
    if (!thread.involves(userId)) {
      throw StateError(
        'Acceso denegado: esta conversación es privada entre sus participantes.',
      );
    }
    return thread;
  }

  Future<List<ThreadMessage>> listMessages({
    required String threadId,
    required String userId,
  }) async {
    await getAuthorizedThread(threadId: threadId, userId: userId);
    final rows = await (await db).query(
      'thread_messages',
      where: 'thread_id = ?',
      whereArgs: [threadId],
      orderBy: 'created_at ASC',
    );
    return rows.map(ThreadMessage.fromMap).toList(growable: false);
  }

  Future<ThreadMessage> sendThreadMessage({
    required String threadId,
    required UserProfile sender,
    required String content,
  }) async {
    final trimmed = content.trim();
    if (trimmed.isEmpty) {
      throw StateError('El mensaje no puede estar vacío.');
    }
    final thread = await getAuthorizedThread(
      threadId: threadId,
      userId: sender.id,
    );
    final database = await db;
    final now = DateTime.now();
    final msg = ThreadMessage(
      id: _uuid.v4(),
      threadId: threadId,
      senderId: sender.id,
      senderName: sender.name,
      content: trimmed,
      createdAt: now,
    );
    await database.insert('thread_messages', msg.toMap());
    await database.update(
      'threads',
      {
        'updated_at': now.toUtc().toIso8601String(),
        'last_message_preview': '${sender.name}: $trimmed',
      },
      where: 'id = ?',
      whereArgs: [threadId],
    );

    final recipientId = thread.peerIdFor(sender.id);
    await recordNotificationEvent(
      AppNotificationEvent(
        id: _uuid.v4(),
        recipientId: recipientId,
        kind: 'message',
        title: 'Nuevo mensaje de ${sender.name}',
        body: '${thread.publicationName}: $trimmed',
        targetRoute: '/chat/$threadId',
        dedupKey: 'msg:${msg.id}:$recipientId',
        createdAt: now,
      ),
    );
    return msg;
  }
}
