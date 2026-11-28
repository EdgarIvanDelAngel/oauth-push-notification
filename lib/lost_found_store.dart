import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'lost_found_domain.dart';

class LostFoundStore {
  LostFoundStore({Database? customDatabase}) : _database = customDatabase;

  static final LostFoundStore instance = LostFoundStore();
  static const Uuid _uuid = Uuid();

  Database? _database;

  static Future<void> createSchema(Database db) async {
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
        resolved_at TEXT,
        status TEXT NOT NULL,
        photo_path TEXT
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
  }

  static Future<void> migrateSchema(
    Database db,
    int oldVersion,
    int newVersion,
  ) async {
    await createSchema(db);
    if (oldVersion < 2) {
      final cols = await db.rawQuery('PRAGMA table_info(publications)');
      final names = cols.map((r) => r['name'] as String? ?? '').toSet();
      if (!names.contains('owner_name')) {
        await db.execute(
          "ALTER TABLE publications ADD COLUMN owner_name TEXT NOT NULL DEFAULT 'Usuario registrado'",
        );
      }
      if (!names.contains('owner_email')) {
        await db.execute(
          "ALTER TABLE publications ADD COLUMN owner_email TEXT NOT NULL DEFAULT ''",
        );
      }
      if (!names.contains('resolved_at')) {
        await db.execute(
          'ALTER TABLE publications ADD COLUMN resolved_at TEXT',
        );
      }
    }
  }

  Future<Database> get db async {
    if (_database != null) return _database!;
    final dir = await getApplicationDocumentsDirectory();
    _database = await openDatabase(
      p.join(dir.path, 'lost_found.sqlite'),
      version: 2,
      onCreate: (database, _) => createSchema(database),
      onUpgrade: migrateSchema,
    );
    return _database!;
  }

  Future<String> persistPhotoFile(String sourcePath) async {
    final source = File(sourcePath);
    if (!await source.exists()) return sourcePath;
    final baseDir = await getApplicationDocumentsDirectory();
    final photosDir = Directory(p.join(baseDir.path, 'lost_found_photos'));
    if (!await photosDir.exists()) {
      await photosDir.create(recursive: true);
    }
    if (p.isWithin(photosDir.path, sourcePath)) {
      return sourcePath;
    }
    final ext = p.extension(sourcePath).isNotEmpty
        ? p.extension(sourcePath)
        : '.jpg';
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

  Future<void> saveFcmToken(String userId, String token) async {
    final database = await db;
    await database.insert('fcm_tokens', {
      'user_id': userId,
      'token': token,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<LostFoundItem>> list() async {
    final rows = await (await db).query(
      'publications',
      orderBy: 'created_at DESC',
    );
    return rows.map(LostFoundItem.fromMap).toList(growable: false);
  }

  Future<void> save(LostFoundItem item) async {
    final database = await db;
    await database.insert(
      'publications',
      item.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await syncMatchNotifications();
  }

  Future<void> updateOwnedPublication({
    required LostFoundItem updated,
    required String actorUserId,
  }) async {
    final database = await db;
    final rows = await database.query(
      'publications',
      where: 'id = ?',
      whereArgs: [updated.id],
      limit: 1,
    );
    if (rows.isEmpty) {
      throw StateError('La publicación no existe.');
    }
    if (rows.first['owner_id'] != actorUserId) {
      throw StateError('Solo el responsable puede editar su publicación.');
    }
    await database.update(
      'publications',
      updated.toMap(),
      where: 'id = ? AND owner_id = ?',
      whereArgs: [updated.id, actorUserId],
    );
    await syncMatchNotifications();
  }

  Future<void> updateStatus({
    required String id,
    required PublicationStatus status,
    required String actorUserId,
  }) async {
    final database = await db;
    final rows = await database.query(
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
    final resolvedAt = status.isResolved
        ? DateTime.now().toUtc().toIso8601String()
        : null;
    await database.update(
      'publications',
      {'status': status.name, 'resolved_at': resolvedAt},
      where: 'id = ? AND owner_id = ?',
      whereArgs: [id, actorUserId],
    );

    if (status.isResolved) {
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
                'El objeto "${current.name}" cambió a estado ${status.label}.',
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
        columns: ['photo_path'],
        where: 'id = ? AND owner_id = ?',
        whereArgs: [id, actorUserId],
        limit: 1,
      );
      if (rows.isEmpty) {
        throw StateError('Solo el autor puede eliminar esta publicación.');
      }
      photoToDelete = rows.first['photo_path'] as String?;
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
