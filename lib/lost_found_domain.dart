import 'package:equatable/equatable.dart';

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
  const LostFoundItem({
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
    required this.status,
    this.resolvedAt,
    this.photoPath,
  });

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
  final DateTime? resolvedAt;
  final PublicationStatus status;
  final String? photoPath;

  LostFoundItem copyWith({
    PublicationKind? kind,
    String? name,
    String? description,
    String? category,
    String? location,
    DateTime? eventDate,
    PublicationStatus? status,
    DateTime? resolvedAt,
    bool clearResolvedAt = false,
    String? photoPath,
  }) {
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
      status: status ?? this.status,
      resolvedAt: clearResolvedAt ? null : (resolvedAt ?? this.resolvedAt),
      photoPath: photoPath ?? this.photoPath,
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
    'resolved_at': resolvedAt?.toUtc().toIso8601String(),
    'status': status.name,
    'photo_path': photoPath,
  };

  factory LostFoundItem.fromMap(Map<String, Object?> m) => LostFoundItem(
    id: m['id']! as String,
    ownerId: m['owner_id']! as String,
    ownerName: (m['owner_name'] as String?) ?? 'Usuario registrado',
    ownerEmail: (m['owner_email'] as String?) ?? '',
    kind: PublicationKind.values.byName(m['kind']! as String),
    name: m['name']! as String,
    description: m['description']! as String,
    category: m['category']! as String,
    location: m['location']! as String,
    eventDate: DateTime.parse(m['event_date']! as String).toLocal(),
    createdAt: DateTime.parse(m['created_at']! as String).toLocal(),
    resolvedAt: m['resolved_at'] == null
        ? null
        : DateTime.tryParse(m['resolved_at']! as String)?.toLocal(),
    status: PublicationStatus.values.byName(m['status']! as String),
    photoPath: m['photo_path'] as String?,
  );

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
    eventDate,
    status,
    resolvedAt,
    photoPath,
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
  if (a.kind == b.kind ||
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
      .where((i) => i.status == PublicationStatus.pending)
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
