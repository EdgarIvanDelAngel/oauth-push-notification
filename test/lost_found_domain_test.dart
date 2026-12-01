import 'dart:async';
import 'dart:io';

import 'package:firebase_messaging/firebase_messaging.dart'
    show AuthorizationStatus, RemoteMessage;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:lost_found_oauth_fcm_app/lost_found_domain.dart';
import 'package:lost_found_oauth_fcm_app/lost_found_store.dart';
import 'package:path/path.dart' as p;
import 'package:lost_found_oauth_fcm_app/main.dart'
    show
        AuthLifecycleEvent,
        AuthLifecycleType,
        AuthSessionGateway,
        FcmDeviceRegistryGateway,
        FcmTokenGateway,
        InitializeWorkspace,
        LostFoundAuthSheet,
        LostFoundBloc,
        LostFoundHome,
        NotificationRouteConsumed,
        NotificationRouteQueued,
        RefreshUserActivity,
        SignInGoogleRequested,
        SignInLocalProfileRequested,
        SignOutRequested,
        fcmDeviceToken,
        formatTokenPreview,
        routeFromRemoteMessage,
        routeFromUri,
        setupFcmTokenRegistration;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show AuthException;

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

  test('OAuth lifecycle handles sign-in, sign-out, remote expiration, cancellation, and real errors', () async {
    final rawDb = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 2,
        onCreate: (db, _) => LostFoundStore.createSchema(db),
      ),
    );
    final authGateway = _FakeAuthSessionGateway();
    final bloc = LostFoundBloc(
      store: LostFoundStore(customDatabase: rawDb),
      authGateway: authGateway,
    );
    addTearDown(() async {
      await authGateway.dispose();
      await bloc.close();
      await rawDb.close();
    });

    bloc.add(const InitializeWorkspace());
    await _waitBlocIdle(bloc);
    expect(bloc.state.currentUser, isNull);

    // 1. Cancelación voluntaria de Google Sign-In: sin mensaje de error técnico.
    authGateway.nextSignInError = const GoogleSignInException(
      code: GoogleSignInExceptionCode.canceled,
    );
    bloc.add(const SignInGoogleRequested());
    await _waitBlocIdle(bloc);
    expect(bloc.state.loading, isFalse);
    expect(bloc.state.currentUser, isNull);
    expect(bloc.state.feedbackMessage, isNull);

    // 2. Error real de autenticación (GoogleSignInException / AuthException).
    authGateway.nextSignInError = const GoogleSignInException(
      code: GoogleSignInExceptionCode.interrupted,
      description: 'Network interrupted',
    );
    bloc.add(const SignInGoogleRequested());
    await _waitBlocIdle(bloc);
    expect(bloc.state.loading, isFalse);
    expect(bloc.state.feedbackMessage, contains('interrupted'));

    authGateway.nextSignInError = const AuthException('Invalid ID token');
    bloc.add(const SignInGoogleRequested());
    await _waitBlocIdle(bloc);
    expect(bloc.state.feedbackMessage, contains('Invalid ID token'));

    // 3. Inicio de sesión exitoso.
    authGateway.nextSignInError = null;
    bloc.add(const SignInGoogleRequested());
    await _waitBlocIdle(bloc);
    expect(bloc.state.currentUser?.id, 'oauth-u1');
    expect(
      bloc.state.feedbackMessage,
      contains('Sesión iniciada con Google OAuth'),
    );

    // 4. Expiración o cierre remoto vía onAuthStateChange.
    authGateway.emitAuth(
      const AuthLifecycleEvent(type: AuthLifecycleType.signedOut),
    );
    await _waitBlocIdle(bloc);
    expect(bloc.state.currentUser, isNull);
    expect(bloc.state.feedbackMessage, contains('expiró o se cerró'));

    // 5. Re-autenticación vía stream externo y cierre explícito de sesión.
    authGateway.emitAuth(
      AuthLifecycleEvent(
        type: AuthLifecycleType.signedIn,
        user: UserProfile(
          id: 'oauth-u1',
          name: 'Ana OAuth',
          email: 'ana@example.com',
          authSource: 'google_oauth',
          createdAt: DateTime.utc(2026, 1, 1),
        ),
      ),
    );
    await _waitBlocIdle(bloc);
    expect(bloc.state.currentUser?.id, 'oauth-u1');

    bloc.add(const SignOutRequested());
    await _waitBlocIdle(bloc);
    expect(authGateway.signOutCalls, 1);
    expect(bloc.state.currentUser, isNull);
    expect(bloc.state.feedbackMessage, 'Sesión cerrada.');

    // 6. Al cerrar el Bloc no debe lanzar errores si el stream emite después.
    await bloc.close();
    authGateway.emitAuth(
      const AuthLifecycleEvent(type: AuthLifecycleType.signedOut),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
  });

  test('deferred notification route is preserved during startup and unauthenticated state until ready', () async {
    final rawDb = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 2,
        onCreate: (db, _) => LostFoundStore.createSchema(db),
      ),
    );
    final authGateway = _FakeAuthSessionGateway();
    final bloc = LostFoundBloc(
      store: LostFoundStore(customDatabase: rawDb),
      authGateway: authGateway,
    );
    addTearDown(() async {
      await authGateway.dispose();
      await bloc.close();
      await rawDb.close();
    });

    // Ruta de chat recibida antes de completar inicialización e inicio de sesión.
    bloc.add(const NotificationRouteQueued('/chat/thread-99'));
    bloc.add(const InitializeWorkspace());
    await _waitBlocIdle(bloc);

    expect(bloc.state.loading, isFalse);
    expect(bloc.state.currentUser, isNull);
    expect(bloc.state.pendingNotificationRoute, '/chat/thread-99');
    expect(bloc.state.canNavigatePendingRoute, isFalse);

    // Al iniciar sesión, la ruta sigue preservada y queda lista para navegar.
    bloc.add(const SignInGoogleRequested());
    await _waitBlocIdle(bloc);
    expect(bloc.state.currentUser, isNotNull);
    expect(bloc.state.pendingNotificationRoute, '/chat/thread-99');
    expect(bloc.state.canNavigatePendingRoute, isTrue);

    // Tras consumir la ruta, se limpia para evitar navegaciones duplicadas.
    bloc.add(const NotificationRouteConsumed());
    await _waitBlocIdle(bloc);
    expect(bloc.state.pendingNotificationRoute, isNull);
    expect(bloc.state.canNavigatePendingRoute, isFalse);

    // Una ruta de publicación no exige sesión iniciada una vez terminada la carga.
    bloc.add(const SignOutRequested());
    await _waitBlocIdle(bloc);
    bloc.add(const NotificationRouteQueued('/publication/pub-1'));
    await _waitBlocIdle(bloc);
    expect(bloc.state.canNavigatePendingRoute, isTrue);
  });

  testWidgets(
    'LostFoundHome with GoRouter waits for initialization and auth for /chat/:threadId and navigates once',
    (WidgetTester tester) async {
      final initGate = Completer<void>();
      final store = _InMemoryLostFoundStore(beforeList: () => initGate.future);
      final authGateway = _FakeAuthSessionGateway();
      final bloc = LostFoundBloc(store: store, authGateway: authGateway);
      final pushedRoutes = <String>[];
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const LostFoundHome()),
          GoRoute(
            path: '/chat/:threadId',
            builder: (_, state) {
              final route = '/chat/${state.pathParameters['threadId']}';
              pushedRoutes.add(route);
              return Scaffold(body: Text('ChatDestino:$route'));
            },
          ),
        ],
      );
      addTearDown(() async {
        router.dispose();
        await authGateway.dispose();
        await bloc.close();
      });

      // Ruta pendiente llega antes de completar inicialización y sin sesión.
      bloc.add(const NotificationRouteQueued('/chat/t-widget-1'));
      bloc.add(const InitializeWorkspace());

      await tester.pumpWidget(
        BlocProvider.value(
          value: bloc,
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pump();

      // Mientras inicializa (loading == true), no navega y conserva la ruta.
      expect(bloc.state.loading, isTrue);
      expect(pushedRoutes, isEmpty);
      expect(bloc.state.pendingNotificationRoute, '/chat/t-widget-1');

      // Completa inicialización sin sesión: sigue sin navegar a /chat/.
      initGate.complete();
      await tester.pump();
      await tester.pump();
      await tester.pump();

      expect(bloc.state.loading, isFalse);
      expect(bloc.state.currentUser, isNull);
      expect(pushedRoutes, isEmpty);
      expect(bloc.state.pendingNotificationRoute, '/chat/t-widget-1');

      // Al iniciar sesión, navega una sola vez y limpia la ruta pendiente.
      bloc.add(const SignInGoogleRequested());
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pumpAndSettle();

      expect(bloc.state.currentUser, isNotNull);
      expect(pushedRoutes, ['/chat/t-widget-1']);
      expect(find.text('ChatDestino:/chat/t-widget-1'), findsOneWidget);
      expect(bloc.state.pendingNotificationRoute, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Notifications tab shows debug FCM copy button, warns when missing, and copies token to clipboard',
    (WidgetTester tester) async {
      String? copiedClipboard;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copiedClipboard = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );

      final store = _InMemoryLostFoundStore();
      final authGateway = _FakeAuthSessionGateway();
      final bloc = LostFoundBloc(store: store, authGateway: authGateway);
      addTearDown(() async {
        fcmDeviceToken = null;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
        await authGateway.dispose();
        await bloc.close();
      });

      bloc.add(const InitializeWorkspace());

      await tester.pumpWidget(
        BlocProvider.value(
          value: bloc,
          child: const MaterialApp(home: LostFoundHome()),
        ),
      );
      await tester.pump();
      await tester.pump();

      bloc.add(const SignInGoogleRequested());
      await tester.pump();
      await tester.pump();
      await tester.pumpAndSettle();

      // Abrir pestaña Avisos / Notificaciones.
      await tester.tap(find.text('Avisos'));
      await tester.pumpAndSettle();

      final copyBtn = find.text('Copiar token FCM (Debug)');
      expect(copyBtn, findsOneWidget);
      ScaffoldMessenger.of(tester.element(copyBtn)).clearSnackBars();
      await tester.pumpAndSettle();

      // Sin token disponible, muestra mensaje informativo sin copiar.
      fcmDeviceToken = null;
      await tester.tap(copyBtn);
      await tester.pumpAndSettle();
      expect(
        find.text('El token FCM todavía no está disponible.'),
        findsOneWidget,
      );
      expect(copiedClipboard, isNull);

      ScaffoldMessenger.of(tester.element(copyBtn)).clearSnackBars();
      await tester.pumpAndSettle();

      // Con token disponible, copia el token completo y confirma visualmente.
      fcmDeviceToken = 'token-fcm-completo-de-prueba-1234567890';
      await tester.tap(copyBtn);
      await tester.pumpAndSettle();
      expect(copiedClipboard, 'token-fcm-completo-de-prueba-1234567890');
      expect(find.text('Token FCM copiado al portapapeles.'), findsOneWidget);
    },
  );

  test('setupFcmTokenRegistration obtains initial token via getToken, persists it in SQLite, and handles onTokenRefresh', () async {
    fcmDeviceToken = null;
    final rawDb = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 2,
        onCreate: (db, _) => LostFoundStore.createSchema(db),
      ),
    );
    final store = LostFoundStore(customDatabase: rawDb);
    final authGateway = _FakeAuthSessionGateway();
    final bloc = LostFoundBloc(store: store, authGateway: authGateway);
    final fcmGateway = _FakeFcmTokenGateway(
      initialToken: 'fcm-token-initial-1',
    );
    addTearDown(() async {
      fcmDeviceToken = null;
      await fcmGateway.dispose();
      await bloc.close();
      await authGateway.dispose();
      await rawDb.close();
    });

    bloc.add(const InitializeWorkspace());
    await _waitBlocIdle(bloc);
    bloc.add(const SignInGoogleRequested());
    await _waitBlocIdle(bloc);

    final sub = await setupFcmTokenRegistration(bloc, gateway: fcmGateway);
    addTearDown(() async => sub?.cancel());
    await _waitBlocIdle(bloc);

    expect(fcmDeviceToken, 'fcm-token-initial-1');
    final savedInitial = await rawDb.query(
      'fcm_tokens',
      where: 'user_id = ?',
      whereArgs: ['oauth-u1'],
    );
    expect(savedInitial, hasLength(1));
    expect(savedInitial.first['token'], 'fcm-token-initial-1');

    fcmGateway.emitRefresh('fcm-token-refreshed-2');
    await _waitBlocIdle(bloc);

    expect(fcmDeviceToken, 'fcm-token-refreshed-2');
    final savedRefreshed = await rawDb.query(
      'fcm_tokens',
      where: 'user_id = ?',
      whereArgs: ['oauth-u1'],
    );
    expect(savedRefreshed, hasLength(1));
    expect(savedRefreshed.first['token'], 'fcm-token-refreshed-2');
  });

  test('setupFcmTokenRegistration handles permission, getToken, and onTokenRefresh errors without crashing', () async {
    fcmDeviceToken = null;
    final rawDb = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 2,
        onCreate: (db, _) => LostFoundStore.createSchema(db),
      ),
    );
    final store = LostFoundStore(customDatabase: rawDb);
    final bloc = LostFoundBloc(store: store);
    final fcmGateway = _FakeFcmTokenGateway(
      permissionError: StateError('permission-error'),
      getTokenError: StateError('service-not-available'),
    );
    addTearDown(() async {
      fcmDeviceToken = null;
      await fcmGateway.dispose();
      await bloc.close();
      await rawDb.close();
    });

    final sub = await setupFcmTokenRegistration(bloc, gateway: fcmGateway);
    addTearDown(() async => sub?.cancel());
    await _waitBlocIdle(bloc);

    expect(fcmDeviceToken, isNull);

    fcmGateway.emitError(StateError('refresh-stream-error'));
    await _waitBlocIdle(bloc);
    expect(fcmDeviceToken, isNull);

    fcmGateway.emitRefresh('fcm-token-recovered-3');
    await _waitBlocIdle(bloc);
    expect(fcmDeviceToken, 'fcm-token-recovered-3');
  });

  test('FcmDeviceRegistryGateway registers Google OAuth token, handles rotation/deactivation, account switch, and sign-out', () async {
    fcmDeviceToken = 'fcm-device-a-1';
    final rawDb = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 2,
        onCreate: (db, _) => LostFoundStore.createSchema(db),
      ),
    );
    final store = LostFoundStore(customDatabase: rawDb);
    final authGateway = _FakeAuthSessionGateway();
    final registry = _FakeFcmDeviceRegistryGateway();
    final bloc = LostFoundBloc(
      store: store,
      authGateway: authGateway,
      deviceRegistryGateway: registry,
    );
    final fcmGateway = _FakeFcmTokenGateway(initialToken: 'fcm-device-a-1');
    addTearDown(() async {
      fcmDeviceToken = null;
      await fcmGateway.dispose();
      await bloc.close();
      await authGateway.dispose();
      await rawDb.close();
    });

    bloc.add(const InitializeWorkspace());
    await _waitBlocIdle(bloc);
    bloc.add(const SignInGoogleRequested());
    await _waitBlocIdle(bloc);

    expect(registry.registeredCalls, hasLength(1));
    expect(registry.registeredCalls.first.token, 'fcm-device-a-1');
    expect(registry.registeredCalls.first.previousToken, isNull);

    // Token refresh deactivates previous token via p_previous_fcm_token
    final sub = await setupFcmTokenRegistration(bloc, gateway: fcmGateway);
    addTearDown(() async => sub?.cancel());
    await _waitBlocIdle(bloc);
    fcmGateway.emitRefresh('fcm-device-a-2');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await _waitBlocIdle(bloc);

    expect(registry.registeredCalls.last.token, 'fcm-device-a-2');
    expect(registry.registeredCalls.last.previousToken, 'fcm-device-a-1');

    // Explicit sign-out deactivates current device token before signOut()
    bloc.add(const SignOutRequested());
    await _waitBlocIdle(bloc);
    expect(registry.deactivatedTokens, ['fcm-device-a-2']);
    expect(authGateway.signOutCalls, 1);

    // Account switch on the same device reassigns current token to account B
    authGateway.nextSignInProfile = UserProfile(
      id: 'oauth-u2',
      name: 'Luis OAuth',
      email: 'luis@example.com',
      authSource: 'google_oauth',
      createdAt: DateTime.utc(2026, 1, 2),
    );
    bloc.add(const SignInGoogleRequested());
    await _waitBlocIdle(bloc);
    expect(registry.registeredCalls.last.token, 'fcm-device-a-2');
  });

  test('FcmDeviceRegistryGateway excludes local_dev users, handles no Supabase session, remote expiration, and retries after network failure', () async {
    fcmDeviceToken = 'fcm-offline-1';
    final rawDb = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 2,
        onCreate: (db, _) => LostFoundStore.createSchema(db),
      ),
    );
    final store = LostFoundStore(customDatabase: rawDb);
    final authGateway = _FakeAuthSessionGateway();
    final registry = _FakeFcmDeviceRegistryGateway();
    final bloc = LostFoundBloc(
      store: store,
      authGateway: authGateway,
      deviceRegistryGateway: registry,
    );
    addTearDown(() async {
      fcmDeviceToken = null;
      await bloc.close();
      await authGateway.dispose();
      await rawDb.close();
    });

    // 1. Local dev profile must NEVER trigger remote registration
    bloc.add(const InitializeWorkspace());
    await _waitBlocIdle(bloc);
    bloc.add(
      const SignInLocalProfileRequested(
        name: 'Ana Local',
        email: 'ana.local@example.com',
      ),
    );
    await _waitBlocIdle(bloc);
    expect(registry.registeredCalls, isEmpty);
    expect(
      await store.getFcmToken('dev-ana_local_example_com'),
      'fcm-offline-1',
    );

    // Sign out from local_dev must NOT call remote deactivate
    bloc.add(const SignOutRequested());
    await _waitBlocIdle(bloc);
    expect(registry.deactivatedTokens, isEmpty);

    // 2. Absence of Supabase session (canSync == false) does not block sign-in
    registry.canSyncValue = false;
    bloc.add(const SignInGoogleRequested());
    await _waitBlocIdle(bloc);
    expect(bloc.state.currentUser?.id, 'oauth-u1');
    expect(registry.registeredCalls, isEmpty);
    expect(await store.getFcmToken('oauth-u1'), 'fcm-offline-1');

    // 3. Network failure on registerDevice does not block login or lose SQLite token,
    //    and subsequent RefreshUserActivity retries and succeeds
    registry.canSyncValue = true;
    registry.nextRegisterError = StateError('network-timeout');
    bloc.add(const RefreshUserActivity());
    await _waitBlocIdle(bloc);
    expect(registry.registeredCalls, isEmpty);
    expect(await store.getFcmToken('oauth-u1'), 'fcm-offline-1');

    registry.nextRegisterError = null;
    bloc.add(const RefreshUserActivity());
    await _waitBlocIdle(bloc);
    expect(registry.registeredCalls, hasLength(1));
    expect(registry.registeredCalls.first.token, 'fcm-offline-1');

    // 4. Remote session expiration clears local session without calling authenticated remote ops
    authGateway.emitAuth(
      const AuthLifecycleEvent(type: AuthLifecycleType.signedOut),
    );
    await _waitBlocIdle(bloc);
    expect(bloc.state.currentUser, isNull);
    expect(registry.deactivatedTokens, isEmpty);
  });

  group('Fase 4C.2 — SQLite v3, modelo, colas y validaciones locales', () {
    const ownerUuid = '11111111-2222-4333-8444-555555555555';
    const pubUuid1 = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0001';
    const pubUuid2 = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0002';
    const mutUuid1 = '99999999-8888-4777-8666-555555550001';
    const mutUuid2 = '99999999-8888-4777-8666-555555550002';

    Future<void> createLegacyV2Schema(Database db) async {
      await db.execute('''
        CREATE TABLE profiles(
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          email TEXT NOT NULL,
          photo_url TEXT,
          auth_source TEXT NOT NULL DEFAULT 'local_dev',
          created_at TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE session_meta(
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE publications(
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
        CREATE TABLE threads(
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
        CREATE TABLE thread_messages(
          id TEXT PRIMARY KEY,
          thread_id TEXT NOT NULL,
          sender_id TEXT NOT NULL,
          sender_name TEXT NOT NULL,
          content TEXT NOT NULL,
          created_at TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE notification_events(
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
        CREATE TABLE fcm_tokens(
          user_id TEXT PRIMARY KEY,
          token TEXT NOT NULL,
          updated_at TEXT NOT NULL
        )
      ''');
    }

    test('4C.2-01: Migrates SQLite v2 -> v3 preserving all records and local photo files', () async {
      final tempDir = await Directory.systemTemp.createTemp('lf_mig_v2_v3_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final dbPath = p.join(tempDir.path, 'legacy_lost_found.sqlite');
      final localPhotoFile = File(
        p.join(tempDir.path, 'lost_found_photos', 'legacy_keys.jpg'),
      );
      await localPhotoFile.parent.create(recursive: true);
      await localPhotoFile.writeAsBytes([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]);

      final v2Db = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: 2,
          onCreate: (db, _) => createLegacyV2Schema(db),
        ),
      );
      await v2Db.insert('profiles', {
        'id': ownerUuid,
        'name': 'Usuario OAuth',
        'email': 'oauth@test.edu',
        'photo_url': null,
        'auth_source': 'google_oauth',
        'created_at': '2026-05-01T10:00:00.000Z',
      });
      await v2Db.insert('session_meta', {
        'key': 'active_user_id',
        'value': ownerUuid,
      });
      await v2Db.insert('publications', {
        'id': pubUuid1,
        'owner_id': ownerUuid,
        'owner_name': 'Usuario OAuth',
        'owner_email': 'oauth@test.edu',
        'kind': 'lost',
        'name': 'Llaves laboratorio',
        'description': 'Llavero azul con tres llaves',
        'category': 'Llaves',
        'location': 'Edificio C',
        'event_date': '2026-05-02T08:00:00.000Z',
        'created_at': '2026-05-02T09:00:00.000Z',
        'resolved_at': '2026-05-03T12:00:00.000Z',
        'status': 'recovered',
        'photo_path': localPhotoFile.path,
      });
      await v2Db.insert('fcm_tokens', {
        'user_id': ownerUuid,
        'token': 'fcm-legacy-v2',
        'updated_at': '2026-05-02T09:00:00.000Z',
      });
      await v2Db.close();

      final v3Db = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: LostFoundStore.schemaVersion,
          onCreate: (db, _) => LostFoundStore.createSchema(db),
          onUpgrade: LostFoundStore.migrateSchema,
        ),
      );
      addTearDown(() => v3Db.close());
      final store = LostFoundStore(customDatabase: v3Db);

      final cols = await v3Db.rawQuery('PRAGMA table_info(publications)');
      final colNames = cols.map((r) => r['name'] as String).toSet();
      expect(colNames, contains('local_photo_path'));
      expect(colNames, contains('remote_photo_path'));
      expect(colNames, contains('pending_remote_photo_path'));
      expect(colNames, contains('updated_at'));
      expect(colNames, contains('deleted_at'));
      expect(colNames, contains('sync_status'));
      expect(colNames, contains('local_revision'));
      expect(colNames, contains('base_server_revision'));
      expect(colNames, contains('remote_synced_at'));
      expect(colNames, isNot(contains('photo_path')));

      final migratedItem = await store.getPublicationById(pubUuid1);
      expect(migratedItem, isNotNull);
      expect(migratedItem!.name, 'Llaves laboratorio');
      expect(migratedItem.localPhotoPath, localPhotoFile.path);
      expect(migratedItem.photoPath, localPhotoFile.path);
      expect(migratedItem.remotePhotoPath, isNull);
      expect(migratedItem.pendingRemotePhotoPath, isNull);
      expect(migratedItem.localRevision, 1);
      expect(migratedItem.baseServerRevision, 0);
      expect(migratedItem.syncStatus, PublicationSyncStatus.pending);
      expect(
        migratedItem.updatedAt.toUtc(),
        DateTime.parse('2026-05-03T12:00:00.000Z'),
      );
      expect(await localPhotoFile.exists(), isTrue);
      expect((await store.getActiveProfile())?.id, ownerUuid);
      expect(await store.getFcmToken(ownerUuid), 'fcm-legacy-v2');
    });

    test('4C.2-02: Reopens an already-migrated v3 database idempotently without destructive changes', () async {
      final tempDir = await Directory.systemTemp.createTemp('lf_reopen_v3_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final dbPath = p.join(tempDir.path, 'v3_existing.sqlite');

      final initialDb = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: LostFoundStore.schemaVersion,
          onCreate: (db, _) => LostFoundStore.createSchema(db),
          onUpgrade: LostFoundStore.migrateSchema,
        ),
      );
      final initialStore = LostFoundStore(customDatabase: initialDb);
      final remotePath = buildCanonicalStoragePhotoPath(
        ownerId: ownerUuid,
        publicationId: pubUuid1,
        fileName: 'synced_v1.jpg',
      );
      await initialStore.save(
        LostFoundItem(
          id: pubUuid1,
          ownerId: ownerUuid,
          kind: PublicationKind.lost,
          name: 'Termo metálico',
          description: 'Termo gris 1L',
          category: 'Otros',
          location: 'Cafetería',
          eventDate: DateTime.utc(2026, 5, 10),
          createdAt: DateTime.utc(2026, 5, 10),
          status: PublicationStatus.pending,
          localPhotoPath: '/tmp/termo_local.jpg',
          remotePhotoPath: remotePath,
          localRevision: 4,
          baseServerRevision: 3,
          syncStatus: PublicationSyncStatus.synced,
        ),
      );
      await initialStore.enqueueSyncOutbox(
        entityId: pubUuid1,
        ownerId: ownerUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: {'id': pubUuid1},
        localRevision: 4,
        baseServerRevision: 3,
        mutationId: mutUuid1,
      );
      await initialStore.enqueueStorageCleanup(
        ownerId: ownerUuid,
        ownerAuthSource: 'google_oauth',
        publicationId: pubUuid1,
        objectPath: remotePath,
        reason: StorageCleanupReason.photoReplaced,
      );
      await initialDb.close();

      final reopenedDb = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: LostFoundStore.schemaVersion,
          onCreate: (db, _) => LostFoundStore.createSchema(db),
          onUpgrade: LostFoundStore.migrateSchema,
        ),
      );
      addTearDown(() => reopenedDb.close());
      await LostFoundStore.migrateSchema(reopenedDb, 3, 3);
      final reopenedStore = LostFoundStore(customDatabase: reopenedDb);

      final afterReopen = await reopenedStore.getPublicationById(pubUuid1);
      expect(afterReopen?.localPhotoPath, '/tmp/termo_local.jpg');
      expect(afterReopen?.remotePhotoPath, remotePath);
      expect(afterReopen?.localRevision, 4);
      expect(afterReopen?.baseServerRevision, 3);
      expect(afterReopen?.syncStatus, PublicationSyncStatus.synced);
      expect(await reopenedStore.listOutboxEntries(), hasLength(1));
      expect(await reopenedStore.listStorageCleanupTasks(), hasLength(1));
    });

    test('4C.2-03: Persists and recovers local_photo_path, remote_photo_path, and pending_remote_photo_path independently', () async {
      final rawDb = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: LostFoundStore.schemaVersion,
          onCreate: (db, _) => LostFoundStore.createSchema(db),
        ),
      );
      addTearDown(() => rawDb.close());
      final store = LostFoundStore(customDatabase: rawDb);

      final remoteConfirmed =
          '$ownerUuid/$pubUuid1/10000000-0000-4000-8000-000000000001.jpg';
      final remotePending =
          '$ownerUuid/$pubUuid1/20000000-0000-4000-8000-000000000002.webp';
      const localFile =
          '/data/user/0/com.edgar.lostfound/app_flutter/lost_found_photos/local_1.jpg';

      await store.save(
        LostFoundItem(
          id: pubUuid1,
          ownerId: ownerUuid,
          kind: PublicationKind.found,
          name: 'Mochila gris',
          description: 'Con parche reflectante',
          category: 'Mochilas y bolsos',
          location: 'Biblioteca',
          eventDate: DateTime.utc(2026, 6, 1, 10),
          createdAt: DateTime.utc(2026, 6, 1, 11),
          status: PublicationStatus.pending,
          localPhotoPath: localFile,
          remotePhotoPath: remoteConfirmed,
          pendingRemotePhotoPath: remotePending,
        ),
      );

      final loaded = await store.getPublicationById(pubUuid1);
      expect(loaded, isNotNull);
      expect(loaded!.localPhotoPath, localFile);
      expect(loaded.photoPath, localFile);
      expect(loaded.remotePhotoPath, remoteConfirmed);
      expect(loaded.pendingRemotePhotoPath, remotePending);
    });

    test('4C.2-04: Supports clearPhotoPath, clearRemotePhotoPath, and clearPendingRemotePhotoPath in copyWith and SQLite', () async {
      final rawDb = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: LostFoundStore.schemaVersion,
          onCreate: (db, _) => LostFoundStore.createSchema(db),
        ),
      );
      addTearDown(() => rawDb.close());
      final store = LostFoundStore(customDatabase: rawDb);

      final remoteConfirmed = '$ownerUuid/$pubUuid1/photo_a.jpg';
      final remotePending = '$ownerUuid/$pubUuid1/photo_b.png';
      final initial = LostFoundItem(
        id: pubUuid1,
        ownerId: ownerUuid,
        kind: PublicationKind.lost,
        name: 'Audífonos',
        description: 'Estuche blanco',
        category: 'Electrónica',
        location: 'Aula 5',
        eventDate: DateTime.utc(2026, 6, 2),
        createdAt: DateTime.utc(2026, 6, 2),
        status: PublicationStatus.pending,
        localPhotoPath: '/tmp/audifonos.jpg',
        remotePhotoPath: remoteConfirmed,
        pendingRemotePhotoPath: remotePending,
      );
      await store.save(initial);

      final clearedLocal = initial.copyWith(clearPhotoPath: true);
      expect(clearedLocal.localPhotoPath, isNull);
      expect(clearedLocal.photoPath, isNull);
      expect(clearedLocal.remotePhotoPath, remoteConfirmed);
      expect(clearedLocal.pendingRemotePhotoPath, remotePending);

      final clearedAll = clearedLocal.copyWith(
        clearRemotePhotoPath: true,
        clearPendingRemotePhotoPath: true,
      );
      await store.updateOwnedPublication(
        updated: clearedAll,
        actorUserId: ownerUuid,
      );
      final reloaded = await store.getPublicationById(pubUuid1);
      expect(reloaded!.localPhotoPath, isNull);
      expect(reloaded.remotePhotoPath, isNull);
      expect(reloaded.pendingRemotePhotoPath, isNull);
    });

    test('4C.2-05: Converts LostFoundItem to/from SQLite maps coherently and never treats local paths as Storage paths', () {
      const localFile = r'C:\Users\Rafa\Pictures\objeto.jpg';
      final remotePath = '$ownerUuid/$pubUuid1/remota.webp';
      final itemModel = LostFoundItem(
        id: pubUuid1,
        ownerId: ownerUuid,
        ownerName: 'Carlos',
        ownerEmail: 'carlos@test.edu',
        kind: PublicationKind.found,
        name: 'Paraguas',
        description: 'Negro plegable',
        category: 'Ropa y accesorios',
        location: 'Pasillo norte',
        eventDate: DateTime.utc(2026, 6, 3, 8),
        createdAt: DateTime.utc(2026, 6, 3, 9),
        updatedAt: DateTime.utc(2026, 6, 3, 10),
        resolvedAt: DateTime.utc(2026, 6, 4, 15),
        status: PublicationStatus.delivered,
        localPhotoPath: localFile,
        remotePhotoPath: remotePath,
        syncStatus: PublicationSyncStatus.synced,
        localRevision: 5,
        baseServerRevision: 4,
        remoteSyncedAt: DateTime.utc(2026, 6, 4, 15, 1),
      );

      final serialized = itemModel.toMap();
      expect(serialized['local_photo_path'], localFile);
      expect(serialized['remote_photo_path'], remotePath);
      expect(serialized.containsKey('photo_path'), isFalse);

      final roundTripped = LostFoundItem.fromMap(serialized);
      expect(roundTripped, itemModel);

      expect(
        () => LostFoundItem(
          id: pubUuid1,
          ownerId: ownerUuid,
          kind: PublicationKind.lost,
          name: 'Item',
          description: 'Desc',
          category: 'Otros',
          location: 'Aula 1',
          eventDate: DateTime.utc(2026, 6, 1),
          createdAt: DateTime.utc(2026, 6, 1),
          status: PublicationStatus.pending,
          remotePhotoPath: localFile,
        ),
        throwsArgumentError,
      );

      final legacyMapWithBadRemote = <String, Object?>{
        'id': pubUuid1,
        'owner_id': ownerUuid,
        'kind': 'lost',
        'name': 'Legacy',
        'description': 'Desde v2',
        'category': 'Otros',
        'location': 'Patio',
        'event_date': '2026-06-01T00:00:00.000Z',
        'created_at': '2026-06-01T00:00:00.000Z',
        'status': 'pending',
        'photo_path': localFile,
        'remote_photo_path': localFile,
      };
      final sanitized = LostFoundItem.fromMap(legacyMapWithBadRemote);
      expect(sanitized.localPhotoPath, localFile);
      expect(sanitized.remotePhotoPath, isNull);
    });

    test(
      '4C.2-06: Creates, coalesces, and recovers operations in sync_outbox',
      () async {
        final rawDb = await databaseFactoryFfi.openDatabase(
          inMemoryDatabasePath,
          options: OpenDatabaseOptions(
            version: LostFoundStore.schemaVersion,
            onCreate: (db, _) => LostFoundStore.createSchema(db),
          ),
        );
        addTearDown(() => rawDb.close());
        final store = LostFoundStore(customDatabase: rawDb);

        final t0 = DateTime.utc(2026, 6, 10, 12, 0, 0);
        final created = await store.enqueueSyncOutbox(
          entityId: pubUuid1,
          ownerId: ownerUuid,
          ownerAuthSource: 'google_oauth',
          operation: SyncOutboxOperation.upsert,
          payload: {'id': pubUuid1, 'name': 'Borrador v1'},
          localRevision: 1,
          baseServerRevision: 0,
          mutationId: mutUuid1,
          nowUtc: t0,
        );
        expect(created.mutationId, mutUuid1);
        expect(created.initialCreateMutationId, mutUuid1);
        expect(created.firstDispatchedAt, isNull);
        expect(created.remoteEffectPossible, isFalse);

        // Consolidación sobre borrador offline preserva initialCreateMutationId y 1 fila por entidad.
        final coalesced = await store.enqueueSyncOutbox(
          entityId: pubUuid1,
          ownerId: ownerUuid,
          ownerAuthSource: 'google_oauth',
          operation: SyncOutboxOperation.delete,
          payload: {'id': pubUuid1},
          localRevision: 2,
          baseServerRevision: 0,
          nowUtc: t0.add(const Duration(minutes: 1)),
        );
        expect(coalesced.id, created.id);
        expect(coalesced.desiredOperation, SyncOutboxOperation.delete);
        expect(coalesced.localRevision, 2);
        expect(coalesced.initialCreateMutationId, mutUuid1);
        expect(coalesced.firstDispatchedAt, isNull);
        expect(await store.listOutboxEntries(), hasLength(1));
      },
    );

    test('4C.2-07: Persists outbox retry states, immutable first_dispatched_at, and reconcile_required barrier', () async {
      final rawDb = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: LostFoundStore.schemaVersion,
          onCreate: (db, _) => LostFoundStore.createSchema(db),
        ),
      );
      addTearDown(() => rawDb.close());
      final store = LostFoundStore(customDatabase: rawDb);

      final pub = LostFoundItem(
        id: pubUuid2,
        ownerId: ownerUuid,
        kind: PublicationKind.found,
        name: 'Credencial',
        description: 'Credencial universitaria',
        category: 'Documentos e identificaciones',
        location: 'Entrada',
        eventDate: DateTime.utc(2026, 6, 10),
        createdAt: DateTime.utc(2026, 6, 10),
        status: PublicationStatus.pending,
      );
      await store.save(pub);

      final t0 = DateTime.utc(2026, 6, 10, 12, 0, 0);
      final entry = await store.enqueueSyncOutbox(
        entityId: pubUuid2,
        ownerId: ownerUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: pub.toSyncPayloadMap(),
        localRevision: 1,
        baseServerRevision: 0,
        mutationId: mutUuid1,
        nowUtc: t0,
      );

      final claim1 = await store.claimOutboxOperationCas(entry.id, nowUtc: t0);
      final tDispatch1 = DateTime.utc(2026, 6, 10, 12, 1, 0);
      await store.markOutboxDispatchedCas(
        outboxId: entry.id,
        claimToken: claim1!.inFlightOpId!,
        dispatchedAtUtc: tDispatch1,
      );

      final tRetryWindow = DateTime.utc(2026, 6, 10, 12, 5, 0);
      await store.recordOutboxFailureCas(
        outboxId: entry.id,
        claimToken: claim1.inFlightOpId!,
        nextStatus: SyncOutboxStatus.retryWait,
        errorMessage: 'SocketException: red caída',
        nextRetryAtUtc: tRetryWindow,
        nowUtc: tDispatch1,
      );

      expect(
        await store.claimNextReadyOutboxOperationCas(
          nowUtc: DateTime.utc(2026, 6, 10, 12, 3, 0),
        ),
        isNull,
      );

      final claim2 = await store.claimNextReadyOutboxOperationCas(
        nowUtc: tRetryWindow,
      );
      expect(claim2, isNotNull);
      expect(claim2!.mutationId, mutUuid1);
      await store.markOutboxDispatchedCas(
        outboxId: entry.id,
        claimToken: claim2.inFlightOpId!,
        dispatchedAtUtc: DateTime.utc(2026, 6, 10, 12, 5, 5),
      );

      final afterRetry = await store.getOutboxEntryById(entry.id);
      expect(afterRetry!.attempts, 2);
      expect(afterRetry.firstDispatchedAt, tDispatch1);
      expect(afterRetry.remoteEffectPossible, isTrue);

      // Transición a reconcile_required bloquea mutaciones locales posteriores.
      await store.recordOutboxFailureCas(
        outboxId: entry.id,
        claimToken: claim2.inFlightOpId!,
        nextStatus: SyncOutboxStatus.reconcileRequired,
        errorMessage: 'expired_mutation (>14d)',
      );
      await expectLater(
        () => store.updateOwnedPublication(
          updated: pub.copyWith(name: 'Cambio bloqueado'),
          actorUserId: ownerUuid,
        ),
        throwsStateError,
      );
      await expectLater(
        () => store.updateStatus(
          id: pubUuid2,
          status: PublicationStatus.delivered,
          actorUserId: ownerUuid,
        ),
        throwsStateError,
      );
      await expectLater(
        () => store.deleteOwned(id: pubUuid2, actorUserId: ownerUuid),
        throwsStateError,
      );
    });

    test('4C.2-08: Enforces atomic CAS claim preventing double processing and preserves newer local edits on completion', () async {
      final rawDb = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: LostFoundStore.schemaVersion,
          onCreate: (db, _) => LostFoundStore.createSchema(db),
        ),
      );
      addTearDown(() => rawDb.close());
      final store = LostFoundStore(customDatabase: rawDb);

      final pub = LostFoundItem(
        id: pubUuid1,
        ownerId: ownerUuid,
        kind: PublicationKind.lost,
        name: 'Calculadora',
        description: 'Científica negra',
        category: 'Electrónica',
        location: 'Salón 204',
        eventDate: DateTime.utc(2026, 6, 10),
        createdAt: DateTime.utc(2026, 6, 10),
        status: PublicationStatus.pending,
      );
      await store.save(pub);

      final t0 = DateTime.utc(2026, 6, 10, 12, 0, 0);
      final outbox = await store.enqueueSyncOutbox(
        entityId: pubUuid1,
        ownerId: ownerUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: pub.toSyncPayloadMap(),
        localRevision: 1,
        baseServerRevision: 0,
        mutationId: mutUuid1,
        nowUtc: t0,
      );

      final claims = await Future.wait([
        store.claimOutboxOperationCas(outbox.id, nowUtc: t0),
        store.claimOutboxOperationCas(outbox.id, nowUtc: t0),
        store.claimNextReadyOutboxOperationCas(nowUtc: t0),
      ]);
      final winners = claims.whereType<SyncOutboxEntry>().toList();
      expect(winners, hasLength(1));
      final claimed = winners.single;

      expect(
        await store.completeOutboxOperationCas(
          outboxId: outbox.id,
          claimToken: 'invalid-token',
          appliedServerRevision: 1,
        ),
        isFalse,
      );

      await store.markOutboxDispatchedCas(
        outboxId: outbox.id,
        claimToken: claimed.inFlightOpId!,
        dispatchedAtUtc: t0,
      );

      // Edición concurrente desde UI (localRevision = 2) mientras rev=1 sigue en vuelo.
      await store.enqueueSyncOutbox(
        entityId: pubUuid1,
        ownerId: ownerUuid,
        ownerAuthSource: 'google_oauth',
        operation: SyncOutboxOperation.upsert,
        payload: pub.copyWith(name: 'Calculadora v2').toSyncPayloadMap(),
        localRevision: 2,
        baseServerRevision: 0,
        mutationId: mutUuid2,
        nowUtc: t0.add(const Duration(seconds: 5)),
      );

      expect(
        await store.completeOutboxOperationCas(
          outboxId: outbox.id,
          claimToken: claimed.inFlightOpId!,
          appliedServerRevision: 1,
        ),
        isTrue,
      );

      final pendingRev2 = await store.getOutboxEntry(entityId: pubUuid1);
      expect(pendingRev2, isNotNull);
      expect(pendingRev2!.localRevision, 2);
      expect(pendingRev2.baseServerRevision, 1);
      expect(pendingRev2.mutationId, mutUuid2);
      expect(pendingRev2.isClaimed, isFalse);

      final claimRev2 = await store.claimOutboxOperationCas(pendingRev2.id);
      expect(
        await store.completeOutboxOperationCas(
          outboxId: pendingRev2.id,
          claimToken: claimRev2!.inFlightOpId!,
          appliedServerRevision: 2,
        ),
        isTrue,
      );
      expect(await store.getOutboxEntry(entityId: pubUuid1), isNull);
      final syncedPub = await store.getPublicationById(pubUuid1);
      expect(syncedPub?.syncStatus, PublicationSyncStatus.synced);
      expect(syncedPub?.baseServerRevision, 2);
    });

    test('4C.2-09: Creates, deduplicates, updates retry state, and completes storage_cleanup_queue tasks locally', () async {
      final rawDb = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: LostFoundStore.schemaVersion,
          onCreate: (db, _) => LostFoundStore.createSchema(db),
        ),
      );
      addTearDown(() => rawDb.close());
      final store = LostFoundStore(customDatabase: rawDb);

      final objectPath = buildCanonicalStoragePhotoPath(
        ownerId: ownerUuid,
        publicationId: pubUuid1,
        fileName: 'old_photo.png',
      );
      final t0 = DateTime.utc(2026, 6, 15, 9, 0, 0);

      final firstTask = await store.enqueueStorageCleanup(
        ownerId: ownerUuid,
        ownerAuthSource: 'google_oauth',
        publicationId: pubUuid1,
        objectPath: objectPath,
        reason: StorageCleanupReason.photoReplaced,
        nowUtc: t0,
      );
      final dedupTask = await store.enqueueStorageCleanup(
        ownerId: ownerUuid,
        ownerAuthSource: 'google_oauth',
        publicationId: pubUuid1,
        objectPath: objectPath,
        reason: StorageCleanupReason.tombstone,
        nowUtc: t0.add(const Duration(seconds: 10)),
      );
      expect(dedupTask.id, firstTask.id);
      expect(dedupTask.reason, StorageCleanupReason.tombstone);
      expect(await store.listStorageCleanupTasks(), hasLength(1));

      final retryAt = t0.add(const Duration(minutes: 5));
      expect(
        await store.recordStorageCleanupFailure(
          id: firstTask.id,
          nextStatus: StorageCleanupStatus.retryWait,
          errorMessage: 'Timeout al contactar Storage',
          nextRetryAtUtc: retryAt,
          nowUtc: t0.add(const Duration(minutes: 1)),
        ),
        isTrue,
      );

      final failedOnce = await store.getStorageCleanupTaskById(firstTask.id);
      expect(failedOnce!.status, StorageCleanupStatus.retryWait);
      expect(failedOnce.attempts, 1);
      expect(failedOnce.lastError, contains('Timeout'));
      expect(
        await store.listStorageCleanupTasks(
          readyAtOrBeforeUtc: t0.add(const Duration(minutes: 2)),
        ),
        isEmpty,
      );
      expect(
        await store.listStorageCleanupTasks(readyAtOrBeforeUtc: retryAt),
        hasLength(1),
      );

      expect(await store.completeStorageCleanupTask(firstTask.id), isTrue);
      expect(await store.listStorageCleanupTasks(), isEmpty);
    });

    test('4C.2-10: Validates UUIDs and strictly rejects dev-* and local_dev profiles for remote operations', () async {
      expect(isValidUuid(ownerUuid), isTrue);
      expect(isValidUuid('DEV-11111111-2222-4333-8444-555555555555'), isFalse);
      expect(isValidUuid('dev-ana_universidad_edu'), isFalse);
      expect(isValidUuid('oauth-u1'), isFalse);
      expect(isValidUuid('not-a-uuid'), isFalse);

      final validOAuthUser = UserProfile(
        id: ownerUuid,
        name: 'Ana OAuth',
        email: 'ana@test.edu',
        authSource: 'google_oauth',
        createdAt: DateTime.utc(2026, 1, 1),
      );
      final localDevWithUuidShape = UserProfile(
        id: ownerUuid,
        name: 'Ana Local',
        email: 'ana@test.edu',
        authSource: 'local_dev',
        createdAt: DateTime.utc(2026, 1, 1),
      );
      final devIdUser = UserProfile(
        id: 'dev-ana_test_edu',
        name: 'Ana Dev',
        email: 'ana@test.edu',
        authSource: 'google_oauth',
        createdAt: DateTime.utc(2026, 1, 1),
      );

      expect(isRemotePublicationSyncEligibleProfile(validOAuthUser), isTrue);
      expect(
        isRemotePublicationSyncEligibleProfile(localDevWithUuidShape),
        isFalse,
      );
      expect(isRemotePublicationSyncEligibleProfile(devIdUser), isFalse);
      expect(
        () => ensureRemoteEligibleOwnerId(ownerUuid, authSource: 'local_dev'),
        throwsArgumentError,
      );
      expect(
        () => ensureRemoteEligibleOwnerId('dev-ana_test_edu'),
        throwsArgumentError,
      );

      final rawDb = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: LostFoundStore.schemaVersion,
          onCreate: (db, _) => LostFoundStore.createSchema(db),
        ),
      );
      addTearDown(() => rawDb.close());
      final store = LostFoundStore(customDatabase: rawDb);

      await expectLater(
        () => store.enqueueSyncOutbox(
          entityId: pubUuid1,
          ownerId: 'dev-ana_test_edu',
          operation: SyncOutboxOperation.upsert,
          payload: {'id': pubUuid1},
          localRevision: 1,
          baseServerRevision: 0,
        ),
        throwsArgumentError,
      );
      await expectLater(
        () => store.enqueueSyncOutbox(
          entityId: pubUuid1,
          ownerId: ownerUuid,
          ownerAuthSource: 'local_dev',
          operation: SyncOutboxOperation.upsert,
          payload: {'id': pubUuid1},
          localRevision: 1,
          baseServerRevision: 0,
        ),
        throwsArgumentError,
      );
    });

    test('4C.2-11: Validates real binary format (JPEG, PNG, WEBP magic bytes) and 5 MB limit', () async {
      final jpegBytes = Uint8List.fromList([
        0xFF,
        0xD8,
        0xFF,
        0xE0,
        0x00,
        0x10,
      ]);
      final pngBytes = Uint8List.fromList([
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
      ]);
      final webpBytes = Uint8List.fromList([
        0x52, 0x49, 0x46, 0x46, // RIFF
        0x24, 0x00, 0x00, 0x00,
        0x57, 0x45, 0x42, 0x50, // WEBP
        0x56, 0x50, 0x38, 0x20,
      ]);
      final gifSpoofedAsJpg = Uint8List.fromList('GIF89a_not_a_jpeg'.codeUnits);

      expect(
        validatePublicationPhotoBytes(jpegBytes, fileName: 'foto.jpeg'),
        const PhotoValidationResult.valid(
          format: PhotoMediaFormat.jpeg,
          byteLength: 6,
        ),
      );
      expect(
        validatePublicationPhotoBytes(pngBytes, fileName: 'foto.png').format,
        PhotoMediaFormat.png,
      );
      expect(
        validatePublicationPhotoBytes(webpBytes, fileName: 'foto.webp').format,
        PhotoMediaFormat.webp,
      );

      final spoofRes = validatePublicationPhotoBytes(
        gifSpoofedAsJpg,
        fileName: 'engano.jpg',
      );
      expect(spoofRes.isValid, isFalse);
      expect(spoofRes.errorCode, PhotoValidationErrorCode.unsupportedFormat);

      final mismatchRes = validatePublicationPhotoBytes(
        pngBytes,
        fileName: 'discrepancia.jpg',
      );
      expect(mismatchRes.isValid, isFalse);
      expect(
        mismatchRes.errorCode,
        PhotoValidationErrorCode.extensionFormatMismatch,
      );

      final exact5MbJpeg = Uint8List(kMaxPublicationPhotoBytes)
        ..[0] = 0xFF
        ..[1] = 0xD8
        ..[2] = 0xFF;
      expect(
        validatePublicationPhotoBytes(
          exact5MbJpeg,
          fileName: 'max.jpg',
        ).isValid,
        isTrue,
      );

      final over5MbJpeg = Uint8List(kMaxPublicationPhotoBytes + 1)
        ..[0] = 0xFF
        ..[1] = 0xD8
        ..[2] = 0xFF;
      final overRes = validatePublicationPhotoBytes(
        over5MbJpeg,
        fileName: 'over.jpg',
      );
      expect(overRes.isValid, isFalse);
      expect(overRes.errorCode, PhotoValidationErrorCode.exceedsMaxSize);

      final tempDir = await Directory.systemTemp.createTemp('lf_photo_val_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final rawDb = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: LostFoundStore.schemaVersion,
          onCreate: (db, _) => LostFoundStore.createSchema(db),
        ),
      );
      addTearDown(() => rawDb.close());
      final store = LostFoundStore(customDatabase: rawDb);

      final diskWebp = File(p.join(tempDir.path, 'real.webp'));
      await diskWebp.writeAsBytes(webpBytes);
      final diskOk = await store.validatePhotoFile(diskWebp.path);
      expect(diskOk.isValid, isTrue);
      expect(diskOk.format, PhotoMediaFormat.webp);

      final diskOversize = File(p.join(tempDir.path, 'huge.jpg'));
      await diskOversize.writeAsBytes(over5MbJpeg);
      final diskBad = await store.validatePhotoFile(diskOversize.path);
      expect(diskBad.isValid, isFalse);
      expect(diskBad.errorCode, PhotoValidationErrorCode.exceedsMaxSize);
    });

    test('4C.2-12: Generates canonical Storage paths {owner_id}/{publication_id}/{filename} and rejects invalid/local paths', () {
      final canonical = generateCanonicalStoragePhotoPath(
        ownerId: ownerUuid.toUpperCase(),
        publicationId: pubUuid1.toUpperCase(),
        photoId: '33333333-4444-4555-8666-777777777777',
        format: PhotoMediaFormat.jpeg,
      );
      expect(
        canonical,
        '$ownerUuid/$pubUuid1/33333333-4444-4555-8666-777777777777.jpg',
      );
      expect(
        isValidCanonicalStoragePhotoPath(
          canonical,
          expectedOwnerId: ownerUuid,
          expectedPublicationId: pubUuid1,
        ),
        isTrue,
      );

      for (final invalidFileArg in [
        '/data/user/0/com.edgar.lostfound/app_flutter/lost_found_photos/a.jpg',
        r'C:\Users\Rafa\Pictures\a.jpg',
        '../escape.jpg',
        'nested/sub/a.jpg',
        'malware.exe',
        'animacion.gif',
        '',
      ]) {
        expect(
          () => buildCanonicalStoragePhotoPath(
            ownerId: ownerUuid,
            publicationId: pubUuid1,
            fileName: invalidFileArg,
          ),
          throwsArgumentError,
          reason: 'Debió rechazar fileName inválido: $invalidFileArg',
        );
      }

      expect(
        isValidCanonicalStoragePhotoPath(
          '/storage/emulated/0/DCIM/Camera/IMG_1.jpg',
        ),
        isFalse,
      );
      expect(
        isValidCanonicalStoragePhotoPath('dev-ana/$pubUuid1/foto.jpg'),
        isFalse,
      );
      expect(
        isValidCanonicalStoragePhotoPath('$ownerUuid/$pubUuid1/..jpg'),
        isFalse,
      );
    });
  });
}

Future<void> _waitBlocIdle(LostFoundBloc bloc) async {
  await Future<void>.delayed(const Duration(milliseconds: 50));
  var guard = 0;
  while (bloc.state.loading && guard < 100) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    guard++;
  }
  await Future<void>.delayed(const Duration(milliseconds: 50));
}

final class _InMemoryLostFoundStore extends LostFoundStore {
  _InMemoryLostFoundStore({this.beforeList}) : super(customDatabase: null);

  final Future<void> Function()? beforeList;
  UserProfile? _active;
  String? _photoCacheOwnerId;

  @override
  Future<UserProfile?> getActiveProfile() async => _active;

  @override
  Future<void> saveActiveProfile(UserProfile profile) async {
    _active = profile;
  }

  @override
  Future<void> clearActiveSession() async {
    _active = null;
  }

  @override
  Future<String?> getPhotoCacheOwnerId() async => _photoCacheOwnerId;

  @override
  Future<void> savePhotoCacheOwnerId(String userId) async {
    final norm = userId.trim().toLowerCase();
    _photoCacheOwnerId = norm.isEmpty ? null : norm;
  }

  @override
  Future<void> clearPhotoCacheOwnerId() async {
    _photoCacheOwnerId = null;
  }

  @override
  Future<int> pruneSyncedLocalPhotosForSessionChange() async => 0;

  @override
  Future<String?> getFcmToken(String userId) async => null;

  @override
  Future<List<LostFoundItem>> list() async {
    if (beforeList != null) {
      await beforeList!();
    }
    return const [];
  }

  @override
  Future<List<PotentialMatch>> syncMatchNotifications() async => const [];

  @override
  Future<List<DirectThread>> listThreadsForUser(String userId) async =>
      const [];

  @override
  Future<List<AppNotificationEvent>> listNotificationsForUser(
    String userId,
  ) async => const [];
}

final class _FakeAuthSessionGateway implements AuthSessionGateway {
  final StreamController<AuthLifecycleEvent> _controller =
      StreamController<AuthLifecycleEvent>.broadcast();

  Object? nextSignInError;
  UserProfile? nextSignInProfile;
  int signOutCalls = 0;

  @override
  bool get isConfigured => true;

  @override
  UserProfile? get currentUser => null;

  @override
  Stream<AuthLifecycleEvent> get onAuthStateChange => _controller.stream;

  void emitAuth(AuthLifecycleEvent event) {
    if (!_controller.isClosed) {
      _controller.add(event);
    }
  }

  @override
  Future<UserProfile> signInWithGoogle() async {
    if (nextSignInError != null) {
      throw nextSignInError!;
    }
    return nextSignInProfile ??
        UserProfile(
          id: 'oauth-u1',
          name: 'Ana OAuth',
          email: 'ana@example.com',
          authSource: 'google_oauth',
          createdAt: DateTime.utc(2026, 1, 1),
        );
  }

  @override
  Future<void> signOut() async {
    signOutCalls++;
  }

  Future<void> dispose() => _controller.close();
}

final class _FakeFcmTokenGateway implements FcmTokenGateway {
  _FakeFcmTokenGateway({
    this.initialToken,
    this.permissionError,
    this.getTokenError,
  });

  final String? initialToken;
  final Object? permissionError;
  final Object? getTokenError;
  final StreamController<String> _refreshController =
      StreamController<String>.broadcast();

  @override
  Future<AuthorizationStatus> requestPermission() async {
    if (permissionError != null) {
      throw permissionError!;
    }
    return AuthorizationStatus.authorized;
  }

  @override
  Future<String?> getToken() async {
    if (getTokenError != null) {
      throw getTokenError!;
    }
    return initialToken;
  }

  @override
  Stream<String> get onTokenRefresh => _refreshController.stream;

  void emitRefresh(String token) {
    if (!_refreshController.isClosed) {
      _refreshController.add(token);
    }
  }

  void emitError(Object error) {
    if (!_refreshController.isClosed) {
      _refreshController.addError(error);
    }
  }

  Future<void> dispose() => _refreshController.close();
}

final class _FakeFcmDeviceRegistryGateway implements FcmDeviceRegistryGateway {
  bool canSyncValue = true;
  Object? nextRegisterError;
  final List<({String token, String platform, String? previousToken})>
  registeredCalls = [];
  final List<String> deactivatedTokens = [];

  @override
  bool get canSync => canSyncValue;

  @override
  Future<void> registerDevice({
    required String token,
    required String platform,
    String? previousToken,
  }) async {
    if (nextRegisterError != null) {
      throw nextRegisterError!;
    }
    registeredCalls.add((
      token: token,
      platform: platform,
      previousToken: previousToken,
    ));
  }

  @override
  Future<void> deactivateDevice({required String token}) async {
    deactivatedTokens.add(token);
  }
}
