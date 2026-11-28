import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lost_found_oauth_fcm_app/lost_found_domain.dart';
import 'package:lost_found_oauth_fcm_app/lost_found_store.dart';
import 'package:lost_found_oauth_fcm_app/main.dart'
    show
        LostFoundAuthSheet,
        LostFoundBloc,
        formatTokenPreview,
        routeFromRemoteMessage,
        routeFromUri;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

LostFoundItem item(
  String id,
  PublicationKind kind, {
  String ownerId = 'user-1',
  PublicationStatus status = PublicationStatus.pending,
  String category = 'Electrónica',
  String description = 'teléfono negro',
  String location = 'Biblioteca',
  DateTime? date,
}) => LostFoundItem(
  id: id,
  ownerId: ownerId,
  ownerName: ownerId,
  kind: kind,
  name: id,
  description: description,
  category: category,
  location: location,
  eventDate: date ?? DateTime.utc(2026, 4, 10),
  createdAt: DateTime.utc(2026, 4, 10),
  status: status,
);

void main() {
  sqfliteFfiInit();

  test(
    'possible matches require opposite publication types and pending status',
    () {
      final lost = item('perdido', PublicationKind.lost);
      final found = item(
        'encontrado',
        PublicationKind.found,
        ownerId: 'user-2',
      );
      expect(possibleMatchScore(lost, found), greaterThan(0));
      expect(possibleMatchScore(lost, item('otro', PublicationKind.lost)), 0);
      expect(
        possibleMatchScore(
          lost,
          item(
            'resuelto',
            PublicationKind.found,
            status: PublicationStatus.delivered,
          ),
        ),
        0,
      );
      expect(
        possibleMatchScore(
          lost,
          item(
            'mismatch',
            PublicationKind.found,
            category: 'Ropa',
            description: 'sombrero rojo',
            location: 'Parque',
            date: DateTime.utc(2020),
          ),
        ),
        0,
      );
    },
  );

  test('combined filter applies text, category, location, date range, and excludes resolved items', () {
    final all = [
      item(
        'laptop-azul',
        PublicationKind.lost,
        category: 'Electrónica',
        description: 'Laptop gris con funda azul',
        location: 'Biblioteca Central',
        date: DateTime(2026, 4, 12),
      ),
      item(
        'llaves-auto',
        PublicationKind.found,
        category: 'Llaves',
        description: 'Llavero metálico',
        location: 'Estacionamiento',
        date: DateTime(2026, 4, 12),
      ),
      item(
        'laptop-resuelta',
        PublicationKind.lost,
        status: PublicationStatus.recovered,
        category: 'Electrónica',
        description: 'Laptop gris entregada',
        location: 'Biblioteca Central',
        date: DateTime(2026, 4, 12),
      ),
    ];

    final filtered = applyPublicationFilter(
      all,
      PublicationFilter(
        query: 'funda',
        category: 'Electrónica',
        locationQuery: 'biblioteca',
        fromDate: DateTime(2026, 4, 10),
        toDate: DateTime(2026, 4, 15),
      ),
    );
    expect(filtered.map((e) => e.id), ['laptop-azul']);
  });

  test('SQLite store enforces ownership, deduplicates match alerts, and persists private 1:1 chat', () async {
    final rawDb = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 2,
        onCreate: (db, _) => LostFoundStore.createSchema(db),
      ),
    );
    final store = LostFoundStore(customDatabase: rawDb);

    final ana = UserProfile(
      id: 'ana',
      name: 'Ana',
      email: 'ana@test.edu',
      authSource: 'local_dev',
      createdAt: DateTime.utc(2026, 4, 1),
    );
    final carlos = UserProfile(
      id: 'carlos',
      name: 'Carlos',
      email: 'carlos@test.edu',
      authSource: 'local_dev',
      createdAt: DateTime.utc(2026, 4, 1),
    );
    final intruso = UserProfile(
      id: 'intruso',
      name: 'Intruso',
      email: 'intruso@test.edu',
      authSource: 'local_dev',
      createdAt: DateTime.utc(2026, 4, 1),
    );

    final lostItem = item(
      'mochila-negra',
      PublicationKind.lost,
      ownerId: ana.id,
      category: 'Mochilas y bolsos',
      description: 'Mochila negra con cuadernos',
      location: 'Edificio B',
    );
    final foundItem = item(
      'mochila-hallada',
      PublicationKind.found,
      ownerId: carlos.id,
      category: 'Mochilas y bolsos',
      description: 'Mochila negra encontrada en banca',
      location: 'Edificio B',
    );

    await store.save(lostItem);
    await store.save(foundItem);
    // Syncing again must NOT duplicate match notifications
    await store.syncMatchNotifications();

    final anaAlerts = await store.listNotificationsForUser(ana.id);
    expect(anaAlerts.where((n) => n.kind == 'match'), hasLength(1));

    // Non-owner cannot edit or delete Ana's publication
    await expectLater(
      () => store.deleteOwned(id: lostItem.id, actorUserId: carlos.id),
      throwsStateError,
    );

    // Carlos opens 1:1 thread on Ana's lost item and sends a message
    final thread = await store.openOrCreateThread(
      publication: lostItem,
      requester: carlos,
    );
    await store.sendThreadMessage(
      threadId: thread.id,
      sender: carlos,
      content: 'Hola Ana, tengo la mochila en vigilancia.',
    );

    // Outsider cannot read private thread
    await expectLater(
      () => store.listMessages(threadId: thread.id, userId: intruso.id),
      throwsStateError,
    );

    final msgs = await store.listMessages(threadId: thread.id, userId: ana.id);
    expect(msgs, hasLength(1));
    expect(msgs.first.content, contains('vigilancia'));

    // Ana marks item recovered -> disappears from pending feed & matches, stays in history
    await store.updateStatus(
      id: lostItem.id,
      status: PublicationStatus.recovered,
      actorUserId: ana.id,
    );
    final allAfter = await store.list();
    expect(
      applyPublicationFilter(allAfter, const PublicationFilter()),
      hasLength(1), // only foundItem remains pending
    );
    expect(findPotentialMatches(allAfter), isEmpty);
    expect(
      allAfter.firstWhere((x) => x.id == lostItem.id).resolvedAt,
      isNotNull,
    );

    // Preserves createdAt on profile re-login and cascades deleteOwned cleanup
    final initialDate = DateTime.utc(2026, 1, 15);
    await store.saveActiveProfile(
      UserProfile(
        id: ana.id,
        name: ana.name,
        email: ana.email,
        authSource: 'google_oauth',
        createdAt: initialDate,
      ),
    );
    await store.saveActiveProfile(
      UserProfile(
        id: ana.id,
        name: 'Ana Actualizada',
        email: ana.email,
        authSource: 'google_oauth',
        createdAt: DateTime.utc(2026, 11, 28),
      ),
    );
    final restoredProfile = await store.getActiveProfile();
    expect(restoredProfile?.createdAt.toUtc(), initialDate);

    await store.deleteOwned(id: lostItem.id, actorUserId: ana.id);
    expect(await store.listThreadsForUser(ana.id), isEmpty);

    await rawDb.close();
  });

  test('FCM routing, deep link parsing, and short token preview never throw RangeError', () {
    expect(formatTokenPreview('short'), 'short');
    expect(formatTokenPreview('12345678901234567890'), '123456789012345678...');

    expect(
      routeFromRemoteMessage(
        const RemoteMessage(data: {'targetRoute': '/chat/thr-9'}),
      ),
      '/chat/thr-9',
    );
    expect(
      routeFromRemoteMessage(
        const RemoteMessage(data: {'publication_id': 'pub-42'}),
      ),
      '/publication/pub-42',
    );
    expect(
      routeFromUri(Uri.parse('lostfound://app/publication/pub-7')),
      '/publication/pub-7',
    );
    expect(
      routeFromUri(Uri.parse('lostfound://app/chat/thr-3')),
      '/chat/thr-3',
    );
  });

  testWidgets(
    'LostFoundAuthSheet handles narrow viewport and open keyboard without overflow',
    (tester) async {
      tester.view.physicalSize = const Size(320, 480);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final rawDb = (await tester.runAsync(
        () => databaseFactoryFfi.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(
            version: 2,
            onCreate: (db, _) => LostFoundStore.createSchema(db),
          ),
        ),
      ))!;
      final bloc = LostFoundBloc(store: LostFoundStore(customDatabase: rawDb));
      addTearDown(() async {
        await bloc.close();
        await tester.runAsync(() => rawDb.close());
      });

      await tester.pumpWidget(
        BlocProvider.value(
          value: bloc,
          child: MaterialApp(
            home: Scaffold(
              body: MediaQuery(
                data: const MediaQueryData(
                  size: Size(320, 480),
                  viewInsets: EdgeInsets.only(bottom: 240),
                ),
                child: const LostFoundAuthSheet(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Iniciar sesión con Google OAuth 2.0'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
