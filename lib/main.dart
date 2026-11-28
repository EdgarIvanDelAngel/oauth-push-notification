import 'dart:async';
import 'dart:io';

import 'package:app_links/app_links.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:image_picker/image_picker.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import 'lost_found_domain.dart';
import 'lost_found_store.dart';

const supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');
const googleWebClientId = String.fromEnvironment('GOOGLE_WEB_CLIENT_ID');
const googleIosClientId = String.fromEnvironment('GOOGLE_IOS_CLIENT_ID');
const firebaseAppId = String.fromEnvironment('FIREBASE_APP_ID');
const firebaseProjectId = String.fromEnvironment('FIREBASE_PROJECT_ID');
const firebaseSenderId = String.fromEnvironment('FIREBASE_MESSAGING_SENDER_ID');
const firebaseApiKey = String.fromEnvironment('FIREBASE_API_KEY');

final rootNavigatorKey = GlobalKey<NavigatorState>();
final rootMessengerKey = GlobalKey<ScaffoldMessengerState>();

bool supabaseReady = false;
bool firebaseReady = false;
String? fcmDeviceToken;
String? pendingDeepRoute;

/// Restringe perfiles locales de desarrollo únicamente a builds no-release
/// cuando Google OAuth/Supabase no están configurados.
bool get allowLocalDevProfiles =>
    !kReleaseMode && !(supabaseReady && googleWebClientId.isNotEmpty);

String formatTokenPreview(String token) =>
    token.length > 18 ? '${token.substring(0, 18)}...' : token;

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  // Permite recibir eventos FCM con la aplicación en segundo plano o cerrada.
}

String? routeFromRemoteMessage(RemoteMessage? message) {
  if (message == null) return null;
  final targetRoute = message.data['targetRoute'] as String?;
  if (targetRoute != null &&
      (targetRoute.startsWith('/chat/') ||
          targetRoute.startsWith('/publication/'))) {
    return targetRoute;
  }
  final threadId =
      (message.data['thread_id'] ?? message.data['conversation_id']) as String?;
  if (threadId != null && threadId.isNotEmpty) {
    return '/chat/${Uri.encodeComponent(threadId)}';
  }
  final pubId = message.data['publication_id'] as String?;
  if (pubId != null && pubId.isNotEmpty) {
    return '/publication/${Uri.encodeComponent(pubId)}';
  }
  return null;
}

String? routeFromUri(Uri? uri) {
  if (uri == null) return null;
  final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segs.length == 2 && segs[0] == 'publication') {
    return '/publication/${Uri.encodeComponent(segs[1])}';
  }
  if (segs.length == 2 && segs[0] == 'chat') {
    return '/chat/${Uri.encodeComponent(segs[1])}';
  }
  return null;
}

Future<void> _setupFcmAfterStartup(LostFoundBloc bloc) async {
  try {
    FirebaseMessaging.instance.onRegistered.listen((token) async {
      fcmDeviceToken = token;
      final uid = bloc.state.currentUser?.id;
      if (uid != null && token.isNotEmpty) {
        await bloc.store.saveFcmToken(uid, token);
      }
      bloc.add(const RefreshUserActivity());
    });
    await FirebaseMessaging.instance.requestPermission();
    await FirebaseMessaging.instance.register();

    final initialMsg = await FirebaseMessaging.instance.getInitialMessage();
    final initialRoute = routeFromRemoteMessage(initialMsg);
    if (initialRoute != null) {
      pendingDeepRoute ??= initialRoute;
      LostFoundApp.router.push(initialRoute);
    }
    FirebaseMessaging.onMessage.listen((message) {
      final title = message.notification?.title ?? 'Aviso FCM';
      final body = message.notification?.body ?? '';
      final target = routeFromRemoteMessage(message);
      rootMessengerKey.currentState?.showSnackBar(
        SnackBar(
          content: Text('$title${body.isEmpty ? '' : ': $body'}'),
          action: target == null
              ? null
              : SnackBarAction(
                  label: 'Abrir',
                  onPressed: () => LostFoundApp.router.push(target),
                ),
        ),
      );
    });
    FirebaseMessaging.onMessageOpenedApp.listen((message) {
      final target = routeFromRemoteMessage(message);
      if (target != null) {
        LostFoundApp.router.push(target);
      }
    });
  } catch (_) {
    // Error no bloqueante en registro/permisos FCM; conserva firebaseReady si Core inició.
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  if (supabaseUrl.isNotEmpty && supabaseAnonKey.isNotEmpty) {
    try {
      await Supabase.initialize(
        url: supabaseUrl,
        publishableKey: supabaseAnonKey,
      );
      supabaseReady = true;
    } catch (_) {}
  }

  if (googleWebClientId.isNotEmpty || googleIosClientId.isNotEmpty) {
    try {
      await GoogleSignIn.instance.initialize(
        serverClientId: googleWebClientId.isEmpty ? null : googleWebClientId,
        clientId: googleIosClientId.isEmpty ? null : googleIosClientId,
      );
    } catch (_) {}
  }

  try {
    if (firebaseAppId.isNotEmpty &&
        firebaseProjectId.isNotEmpty &&
        firebaseSenderId.isNotEmpty &&
        firebaseApiKey.isNotEmpty) {
      await Firebase.initializeApp(
        options: FirebaseOptions(
          apiKey: firebaseApiKey,
          appId: firebaseAppId,
          messagingSenderId: firebaseSenderId,
          projectId: firebaseProjectId,
        ),
      );
    } else {
      await Firebase.initializeApp();
    }
    firebaseReady = true;
    FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
  } catch (_) {
    firebaseReady = false;
  }

  final links = AppLinks();
  try {
    final initialLink = await links.getInitialLink();
    pendingDeepRoute ??= routeFromUri(initialLink);
  } catch (_) {}

  final bloc = LostFoundBloc()..add(const InitializeWorkspace());

  runApp(BlocProvider.value(value: bloc, child: const LostFoundApp()));

  if (firebaseReady) {
    unawaited(_setupFcmAfterStartup(bloc));
  }

  links.uriLinkStream.listen((uri) {
    final route = routeFromUri(uri);
    if (route != null) {
      LostFoundApp.router.push(route);
    }
  });
}

sealed class LostFoundEvent {
  const LostFoundEvent();
}

class InitializeWorkspace extends LostFoundEvent {
  const InitializeWorkspace();
}

class SignInGoogleRequested extends LostFoundEvent {
  const SignInGoogleRequested();
}

class SignInLocalProfileRequested extends LostFoundEvent {
  const SignInLocalProfileRequested({required this.name, required this.email});
  final String name;
  final String email;
}

class SignOutRequested extends LostFoundEvent {
  const SignOutRequested();
}

class SaveNewPublication extends LostFoundEvent {
  const SaveNewPublication({
    required this.kind,
    required this.name,
    required this.description,
    required this.category,
    required this.location,
    required this.eventDate,
    this.rawPhotoPath,
  });

  final PublicationKind kind;
  final String name;
  final String description;
  final String category;
  final String location;
  final DateTime eventDate;
  final String? rawPhotoPath;
}

class EditOwnPublication extends LostFoundEvent {
  const EditOwnPublication({
    required this.original,
    required this.name,
    required this.description,
    required this.category,
    required this.location,
    required this.eventDate,
    this.rawPhotoPath,
  });

  final LostFoundItem original;
  final String name;
  final String description;
  final String category;
  final String location;
  final DateTime eventDate;
  final String? rawPhotoPath;
}

class ChangePublicationStatus extends LostFoundEvent {
  const ChangePublicationStatus(this.id, this.status);
  final String id;
  final PublicationStatus status;
}

class DeleteOwnPublication extends LostFoundEvent {
  const DeleteOwnPublication(this.id);
  final String id;
}

class UpdateFilter extends LostFoundEvent {
  const UpdateFilter(this.filter);
  final PublicationFilter filter;
}

class RefreshUserActivity extends LostFoundEvent {
  const RefreshUserActivity();
}

class LostFoundState {
  const LostFoundState({
    this.loading = false,
    this.currentUser,
    this.items = const [],
    this.filter = const PublicationFilter(),
    this.matches = const [],
    this.threads = const [],
    this.notifications = const [],
    this.feedbackMessage,
  });

  final bool loading;
  final UserProfile? currentUser;
  final List<LostFoundItem> items;
  final PublicationFilter filter;
  final List<PotentialMatch> matches;
  final List<DirectThread> threads;
  final List<AppNotificationEvent> notifications;
  final String? feedbackMessage;

  int get unreadNotificationsCount =>
      notifications.where((n) => !n.read).length;

  LostFoundState copyWith({
    bool? loading,
    UserProfile? currentUser,
    bool clearUser = false,
    List<LostFoundItem>? items,
    PublicationFilter? filter,
    List<PotentialMatch>? matches,
    List<DirectThread>? threads,
    List<AppNotificationEvent>? notifications,
    String? feedbackMessage,
    bool clearFeedback = false,
  }) {
    return LostFoundState(
      loading: loading ?? this.loading,
      currentUser: clearUser ? null : (currentUser ?? this.currentUser),
      items: items ?? this.items,
      filter: filter ?? this.filter,
      matches: matches ?? this.matches,
      threads: threads ?? this.threads,
      notifications: notifications ?? this.notifications,
      feedbackMessage: clearFeedback
          ? null
          : (feedbackMessage ?? this.feedbackMessage),
    );
  }
}

class LostFoundBloc extends Bloc<LostFoundEvent, LostFoundState> {
  LostFoundBloc({LostFoundStore? store})
    : _store = store ?? LostFoundStore.instance,
      super(const LostFoundState()) {
    on<InitializeWorkspace>(_onInitialize);
    on<SignInGoogleRequested>(_onSignInGoogle);
    on<SignInLocalProfileRequested>(_onSignInLocal);
    on<SignOutRequested>(_onSignOut);
    on<SaveNewPublication>(_onSaveNew);
    on<EditOwnPublication>(_onEditOwn);
    on<ChangePublicationStatus>(_onChangeStatus);
    on<DeleteOwnPublication>(_onDeleteOwn);
    on<UpdateFilter>(
      (e, emit) => emit(state.copyWith(filter: e.filter, clearFeedback: true)),
    );
    on<RefreshUserActivity>((_, emit) => _reloadAll(emit));
  }

  final LostFoundStore _store;
  LostFoundStore get store => _store;

  Future<void> _onInitialize(
    InitializeWorkspace event,
    Emitter<LostFoundState> emit,
  ) async {
    emit(state.copyWith(loading: true, clearFeedback: true));
    UserProfile? restored;
    if (supabaseReady && Supabase.instance.client.auth.currentUser != null) {
      final supaUser = Supabase.instance.client.auth.currentUser!;
      final meta = supaUser.userMetadata ?? const {};
      restored = UserProfile(
        id: supaUser.id,
        name: (meta['full_name'] ?? meta['name'] ?? supaUser.email ?? 'Usuario')
            .toString(),
        email: supaUser.email ?? '',
        photoUrl: meta['avatar_url']?.toString(),
        authSource: 'google_oauth',
        createdAt: DateTime.now(),
      );
      await _store.saveActiveProfile(restored);
    } else {
      restored = await _store.getActiveProfile();
    }

    if (restored != null && fcmDeviceToken != null) {
      await _store.saveFcmToken(restored.id, fcmDeviceToken!);
    }

    await _reloadAll(emit, overrideUser: restored);
  }

  Future<void> _onSignInGoogle(
    SignInGoogleRequested event,
    Emitter<LostFoundState> emit,
  ) async {
    if (!supabaseReady || googleWebClientId.isEmpty) {
      emit(
        state.copyWith(
          feedbackMessage: 'Google OAuth real requiere SUPABASE_URL, SUPABASE_ANON_KEY y GOOGLE_WEB_CLIENT_ID. Usa el acceso de desarrollo para pruebas locales.',
        ),
      );
      return;
    }
    emit(state.copyWith(loading: true, clearFeedback: true));
    try {
      final account = await GoogleSignIn.instance.authenticate();
      final idToken = account.authentication.idToken;
      if (idToken == null) {
        emit(
          state.copyWith(
            loading: false,
            feedbackMessage: 'Google no devolvió un ID token válido.',
          ),
        );
        return;
      }
      final authRes = await Supabase.instance.client.auth.signInWithIdToken(
        provider: OAuthProvider.google,
        idToken: idToken,
      );
      final user = authRes.user;
      if (user == null) {
        throw StateError('No se obtuvo sesión de usuario en Supabase.');
      }
      final profile = UserProfile(
        id: user.id,
        name: account.displayName ?? user.email ?? 'Usuario Google',
        email: account.email,
        photoUrl: account.photoUrl,
        authSource: 'google_oauth',
        createdAt: DateTime.now(),
      );
      await _store.saveActiveProfile(profile);
      if (fcmDeviceToken != null) {
        await _store.saveFcmToken(profile.id, fcmDeviceToken!);
      }
      await _reloadAll(
        emit,
        overrideUser: profile,
        feedback: 'Sesión iniciada con Google OAuth (${profile.email}).',
      );
    } catch (e) {
      emit(
        state.copyWith(
          loading: false,
          feedbackMessage: 'Error de autenticación Google OAuth: $e',
        ),
      );
    }
  }

  Future<void> _onSignInLocal(
    SignInLocalProfileRequested event,
    Emitter<LostFoundState> emit,
  ) async {
    if (!allowLocalDevProfiles) {
      emit(
        state.copyWith(
          feedbackMessage: 'El perfil local de desarrollo está deshabilitado. Inicia sesión con Google OAuth.',
        ),
      );
      return;
    }
    final email = event.email.trim().toLowerCase();
    final name = event.name.trim();
    if (email.isEmpty || name.isEmpty) return;
    final deterministicId =
        'dev-${email.replaceAll(RegExp(r'[^a-z0-9]'), '_')}';
    final profile = UserProfile(
      id: deterministicId,
      name: name,
      email: email,
      authSource: 'local_dev',
      createdAt: DateTime.now(),
    );
    await _store.saveActiveProfile(profile);
    if (fcmDeviceToken != null) {
      await _store.saveFcmToken(profile.id, fcmDeviceToken!);
    }
    await _reloadAll(
      emit,
      overrideUser: profile,
      feedback: 'Sesión activa como $name ($email).',
    );
  }

  Future<void> _onSignOut(
    SignOutRequested event,
    Emitter<LostFoundState> emit,
  ) async {
    try {
      await GoogleSignIn.instance.signOut();
    } catch (_) {}
    if (supabaseReady) {
      try {
        await Supabase.instance.client.auth.signOut();
      } catch (_) {}
    }
    await _store.clearActiveSession();
    final items = await _store.list();
    emit(
      LostFoundState(
        items: items,
        matches: findPotentialMatches(items),
        filter: state.filter,
        feedbackMessage: 'Sesión cerrada.',
      ),
    );
  }

  Future<void> _onSaveNew(
    SaveNewPublication event,
    Emitter<LostFoundState> emit,
  ) async {
    final user = state.currentUser;
    if (user == null) {
      emit(
        state.copyWith(
          feedbackMessage: 'Debes iniciar sesión antes de publicar un objeto.',
        ),
      );
      return;
    }
    emit(state.copyWith(loading: true, clearFeedback: true));
    String? persistedPhoto;
    if (event.rawPhotoPath != null && event.rawPhotoPath!.isNotEmpty) {
      persistedPhoto = await _store.persistPhotoFile(event.rawPhotoPath!);
    }
    final item = LostFoundItem(
      id: const Uuid().v4(),
      ownerId: user.id,
      ownerName: user.name,
      ownerEmail: user.email,
      kind: event.kind,
      name: event.name.trim(),
      description: event.description.trim(),
      category: event.category.trim(),
      location: event.location.trim(),
      eventDate: event.eventDate,
      createdAt: DateTime.now(),
      status: PublicationStatus.pending,
      photoPath: persistedPhoto,
    );
    await _store.save(item);
    await _reloadAll(emit, feedback: 'Publicación registrada correctamente.');
  }

  Future<void> _onEditOwn(
    EditOwnPublication event,
    Emitter<LostFoundState> emit,
  ) async {
    final user = state.currentUser;
    if (user == null) return;
    try {
      String? photo = event.original.photoPath;
      if (event.rawPhotoPath != null &&
          event.rawPhotoPath != event.original.photoPath) {
        photo = await _store.persistPhotoFile(event.rawPhotoPath!);
      }
      final updated = event.original.copyWith(
        name: event.name.trim(),
        description: event.description.trim(),
        category: event.category.trim(),
        location: event.location.trim(),
        eventDate: event.eventDate,
        photoPath: photo,
      );
      await _store.updateOwnedPublication(
        updated: updated,
        actorUserId: user.id,
      );
      await _reloadAll(emit, feedback: 'Publicación actualizada.');
    } catch (e) {
      emit(state.copyWith(feedbackMessage: e.toString()));
    }
  }

  Future<void> _onChangeStatus(
    ChangePublicationStatus event,
    Emitter<LostFoundState> emit,
  ) async {
    final user = state.currentUser;
    if (user == null) return;
    try {
      await _store.updateStatus(
        id: event.id,
        status: event.status,
        actorUserId: user.id,
      );
      await _reloadAll(
        emit,
        feedback: 'Estado cambiado a ${event.status.label}.',
      );
    } catch (e) {
      emit(state.copyWith(feedbackMessage: e.toString()));
    }
  }

  Future<void> _onDeleteOwn(
    DeleteOwnPublication event,
    Emitter<LostFoundState> emit,
  ) async {
    final user = state.currentUser;
    if (user == null) return;
    try {
      await _store.deleteOwned(id: event.id, actorUserId: user.id);
      await _reloadAll(emit, feedback: 'Publicación eliminada.');
    } catch (e) {
      emit(state.copyWith(feedbackMessage: e.toString()));
    }
  }

  Future<void> _reloadAll(
    Emitter<LostFoundState> emit, {
    UserProfile? overrideUser,
    String? feedback,
  }) async {
    final activeUser = overrideUser ?? state.currentUser;
    final items = await _store.list();
    final matches = await _store.syncMatchNotifications();
    final threads = activeUser == null
        ? const <DirectThread>[]
        : await _store.listThreadsForUser(activeUser.id);
    final notifications = activeUser == null
        ? const <AppNotificationEvent>[]
        : await _store.listNotificationsForUser(activeUser.id);

    emit(
      LostFoundState(
        loading: false,
        currentUser: activeUser,
        items: items,
        filter: state.filter,
        matches: matches,
        threads: threads,
        notifications: notifications,
        feedbackMessage: feedback,
      ),
    );
  }
}

class LostFoundApp extends StatelessWidget {
  const LostFoundApp({super.key});

  static final GoRouter router = GoRouter(
    navigatorKey: rootNavigatorKey,
    routes: [
      GoRoute(path: '/', builder: (_, _) => const LostFoundHome()),
      GoRoute(
        path: '/publication/:id',
        builder: (_, state) =>
            LostFoundDetailPage(id: state.pathParameters['id']!),
      ),
      GoRoute(
        path: '/chat/:threadId',
        builder: (_, state) =>
            DirectThreadChatPage(threadId: state.pathParameters['threadId']!),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    return MaterialApp.router(
      scaffoldMessengerKey: rootMessengerKey,
      title: 'Objetos perdidos y encontrados',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.amber.shade800),
        useMaterial3: true,
      ),
      routerConfig: router,
    );
  }
}

class LostFoundHome extends StatefulWidget {
  const LostFoundHome({super.key});

  @override
  State<LostFoundHome> createState() => _LostFoundHomeState();
}

class _LostFoundHomeState extends State<LostFoundHome> {
  int _tabIndex = 0;

  @override
  void initState() {
    super.initState();
    final route = pendingDeepRoute;
    if (route != null) {
      pendingDeepRoute = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) context.push(route);
      });
    }
  }

  Future<void> _openAuthSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => const LostFoundAuthSheet(),
    );
  }

  Future<void> _openCreateOrEditDialog({LostFoundItem? existing}) async {
    final bloc = context.read<LostFoundBloc>();
    if (bloc.state.currentUser == null) {
      await _openAuthSheet();
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (_) => _PublicationFormDialog(bloc: bloc, existing: existing),
    );
  }

  @override
  Widget build(BuildContext context) {
    return BlocConsumer<LostFoundBloc, LostFoundState>(
      listenWhen: (p, c) =>
          c.feedbackMessage != null && c.feedbackMessage != p.feedbackMessage,
      listener: (context, state) {
        if (state.feedbackMessage != null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(state.feedbackMessage!)));
        }
      },
      builder: (context, state) {
        final user = state.currentUser;
        return Scaffold(
          appBar: AppBar(
            title: const Text('Objetos Perdidos y Encontrados'),
            actions: [
              TextButton.icon(
                onPressed: _openAuthSheet,
                icon: Icon(
                  user == null ? Icons.login : Icons.verified_user_outlined,
                ),
                label: Text(
                  user == null ? 'Acceder' : user.name.split(' ').first,
                ),
              ),
            ],
          ),
          body: Column(
            children: [
              if (!supabaseReady || !firebaseReady)
                Container(
                  width: double.infinity,
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 6,
                  ),
                  child: Text(
                    'Estado externo: Google OAuth/Supabase ${supabaseReady ? "ACTIVO" : "PENDIENTE DE CREDENCIALES"} · '
                    'FCM Push ${firebaseReady ? "ACTIVO" : "PENDIENTE DE CREDENCIALES"}',
                    style: const TextStyle(fontSize: 11),
                  ),
                ),
              Expanded(
                child: switch (_tabIndex) {
                  0 => _ExplorePendingTab(
                    state: state,
                    onEditItem: (item) =>
                        _openCreateOrEditDialog(existing: item),
                  ),
                  1 => _PotentialMatchesTab(matches: state.matches),
                  2 => _ConversationsListTab(
                    user: user,
                    threads: state.threads,
                    onSignInTap: _openAuthSheet,
                  ),
                  3 => _NotificationsTab(
                    user: user,
                    events: state.notifications,
                  ),
                  _ => _ProfileAndHistoryTab(
                    user: user,
                    allItems: state.items,
                    onSignInTap: _openAuthSheet,
                  ),
                },
              ),
            ],
          ),
          floatingActionButton: _tabIndex == 0
              ? FloatingActionButton.extended(
                  onPressed: () => _openCreateOrEditDialog(),
                  icon: const Icon(Icons.add),
                  label: const Text('Publicar objeto'),
                )
              : null,
          bottomNavigationBar: NavigationBar(
            selectedIndex: _tabIndex,
            onDestinationSelected: (idx) {
              setState(() => _tabIndex = idx);
              context.read<LostFoundBloc>().add(const RefreshUserActivity());
            },
            destinations: [
              const NavigationDestination(
                icon: Icon(Icons.manage_search),
                label: 'Pendientes',
              ),
              NavigationDestination(
                icon: Badge(
                  isLabelVisible: state.matches.isNotEmpty,
                  label: Text('${state.matches.length}'),
                  child: const Icon(Icons.compare_arrows),
                ),
                label: 'Coincidencias',
              ),
              const NavigationDestination(
                icon: Icon(Icons.forum_outlined),
                label: 'Chat',
              ),
              NavigationDestination(
                icon: Badge(
                  isLabelVisible: state.unreadNotificationsCount > 0,
                  label: Text('${state.unreadNotificationsCount}'),
                  child: const Icon(Icons.notifications_outlined),
                ),
                label: 'Avisos',
              ),
              const NavigationDestination(
                icon: Icon(Icons.person_outline),
                label: 'Historial',
              ),
            ],
          ),
        );
      },
    );
  }
}

class _ExplorePendingTab extends StatefulWidget {
  const _ExplorePendingTab({required this.state, required this.onEditItem});
  final LostFoundState state;
  final void Function(LostFoundItem item) onEditItem;

  @override
  State<_ExplorePendingTab> createState() => _ExplorePendingTabState();
}

class _ExplorePendingTabState extends State<_ExplorePendingTab> {
  bool _showAdvancedFilters = false;
  late final TextEditingController _queryCtrl = TextEditingController(
    text: widget.state.filter.query,
  );
  late final TextEditingController _locationCtrl = TextEditingController(
    text: widget.state.filter.locationQuery,
  );

  @override
  void didUpdateWidget(covariant _ExplorePendingTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    final q = widget.state.filter.query;
    if (_queryCtrl.text != q) {
      _queryCtrl.value = TextEditingValue(
        text: q,
        selection: TextSelection.collapsed(offset: q.length),
      );
    }
    final loc = widget.state.filter.locationQuery;
    if (_locationCtrl.text != loc) {
      _locationCtrl.value = TextEditingValue(
        text: loc,
        selection: TextSelection.collapsed(offset: loc.length),
      );
    }
  }

  @override
  void dispose() {
    _queryCtrl.dispose();
    _locationCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bloc = context.read<LostFoundBloc>();
    final filter = widget.state.filter;
    final visible = applyPublicationFilter(widget.state.items, filter);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _queryCtrl,
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search),
                    hintText: 'Buscar por nombre o descripción...',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (q) =>
                      bloc.add(UpdateFilter(filter.copyWith(query: q))),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filledTonal(
                onPressed: () => setState(
                  () => _showAdvancedFilters = !_showAdvancedFilters,
                ),
                icon: Icon(
                  _showAdvancedFilters
                      ? Icons.filter_alt_off
                      : Icons.filter_alt,
                ),
                tooltip: 'Filtros combinados',
              ),
            ],
          ),
        ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              FilterChip(
                label: const Text('Todos'),
                selected: filter.kind == null,
                onSelected: (_) =>
                    bloc.add(UpdateFilter(filter.copyWith(clearKind: true))),
              ),
              const SizedBox(width: 6),
              FilterChip(
                label: const Text('Perdidos'),
                selected: filter.kind == PublicationKind.lost,
                onSelected: (_) => bloc.add(
                  UpdateFilter(filter.copyWith(kind: PublicationKind.lost)),
                ),
              ),
              const SizedBox(width: 6),
              FilterChip(
                label: const Text('Encontrados'),
                selected: filter.kind == PublicationKind.found,
                onSelected: (_) => bloc.add(
                  UpdateFilter(filter.copyWith(kind: PublicationKind.found)),
                ),
              ),
              if (filter.hasActiveFilters) ...[
                const SizedBox(width: 8),
                ActionChip(
                  label: const Text('Limpiar filtros'),
                  onPressed: () =>
                      bloc.add(const UpdateFilter(PublicationFilter())),
                ),
              ],
            ],
          ),
        ),
        if (_showAdvancedFilters)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Column(
                  children: [
                    DropdownButtonFormField<String?>(
                      initialValue: filter.category,
                      decoration: const InputDecoration(
                        labelText: 'Filtrar por categoría',
                        isDense: true,
                      ),
                      items: [
                        const DropdownMenuItem<String?>(
                          value: null,
                          child: Text('Todas las categorías'),
                        ),
                        ...kPublicationCategories.map(
                          (c) => DropdownMenuItem<String?>(
                            value: c,
                            child: Text(c),
                          ),
                        ),
                      ],
                      onChanged: (val) => bloc.add(
                        UpdateFilter(
                          val == null
                              ? filter.copyWith(clearCategory: true)
                              : filter.copyWith(category: val),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _locationCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Filtrar por ubicación',
                        isDense: true,
                      ),
                      onChanged: (loc) => bloc.add(
                        UpdateFilter(filter.copyWith(locationQuery: loc)),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () async {
                              final range = await showDateRangePicker(
                                context: context,
                                firstDate: DateTime(2020),
                                lastDate: DateTime.now().add(
                                  const Duration(days: 1),
                                ),
                              );
                              if (range != null) {
                                bloc.add(
                                  UpdateFilter(
                                    filter.copyWith(
                                      fromDate: range.start,
                                      toDate: range.end,
                                    ),
                                  ),
                                );
                              }
                            },
                            icon: const Icon(Icons.date_range, size: 18),
                            label: Text(
                              filter.fromDate == null
                                  ? 'Rango de fechas'
                                  : '${filter.fromDate!.toString().substring(0, 10)} → ${filter.toDate!.toString().substring(0, 10)}',
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        Expanded(
          child: visible.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                      'No hay publicaciones pendientes que coincidan con los filtros actuales.',
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.all(10),
                  itemCount: visible.length,
                  itemBuilder: (context, index) {
                    final item = visible[index];
                    final isMine = item.ownerId == widget.state.currentUser?.id;
                    return Card(
                      child: ListTile(
                        leading:
                            item.photoPath != null &&
                                File(item.photoPath!).existsSync()
                            ? ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: Image.file(
                                  File(item.photoPath!),
                                  width: 52,
                                  height: 52,
                                  fit: BoxFit.cover,
                                ),
                              )
                            : CircleAvatar(
                                child: Icon(
                                  item.kind == PublicationKind.lost
                                      ? Icons.search
                                      : Icons.inventory_2_outlined,
                                ),
                              ),
                        title: Text(item.name),
                        subtitle: Text(
                          '${item.kind.label} · ${item.category}\n'
                          '${item.location} · ${item.eventDate.toLocal().toString().substring(0, 10)} · Por ${item.ownerName}',
                        ),
                        isThreeLine: true,
                        onTap: () => context.push(
                          '/publication/${Uri.encodeComponent(item.id)}',
                        ),
                        trailing: isMine
                            ? IconButton(
                                icon: const Icon(Icons.edit_outlined),
                                tooltip: 'Editar mi publicación',
                                onPressed: () => widget.onEditItem(item),
                              )
                            : const Icon(Icons.chevron_right),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _PotentialMatchesTab extends StatelessWidget {
  const _PotentialMatchesTab({required this.matches});
  final List<PotentialMatch> matches;

  @override
  Widget build(BuildContext context) {
    if (matches.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'Aún no se detectan posibles coincidencias entre objetos perdidos y encontrados pendientes.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.all(12),
      itemCount: matches.length,
      itemBuilder: (context, index) {
        final m = matches[index];
        return Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.tips_and_updates_outlined, size: 20),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'Posible coincidencia (sugerencia · puntaje ${m.score}/8)',
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text('Perdido: "${m.lostItem.name}" (${m.lostItem.ownerName})'),
                Text(
                  'Encontrado: "${m.foundItem.name}" (${m.foundItem.ownerName})',
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: m.reasons
                      .map(
                        (r) => Chip(
                          label: Text(r, style: const TextStyle(fontSize: 11)),
                          visualDensity: VisualDensity.compact,
                        ),
                      )
                      .toList(),
                ),
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () => context.push(
                        '/publication/${Uri.encodeComponent(m.lostItem.id)}',
                      ),
                      child: const Text('Ver perdido'),
                    ),
                    FilledButton.tonal(
                      onPressed: () => context.push(
                        '/publication/${Uri.encodeComponent(m.foundItem.id)}',
                      ),
                      child: const Text('Ver encontrado'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ConversationsListTab extends StatelessWidget {
  const _ConversationsListTab({
    required this.user,
    required this.threads,
    required this.onSignInTap,
  });

  final UserProfile? user;
  final List<DirectThread> threads;
  final VoidCallback onSignInTap;

  @override
  Widget build(BuildContext context) {
    if (user == null) {
      return Center(
        child: FilledButton.icon(
          onPressed: onSignInTap,
          icon: const Icon(Icons.login),
          label: const Text('Inicia sesión para consultar tus chats'),
        ),
      );
    }
    if (threads.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'Todavía no tienes conversaciones.\nAbre cualquier publicación de otro usuario y pulsa "Contactar por chat".',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.all(12),
      itemCount: threads.length,
      itemBuilder: (context, index) {
        final t = threads[index];
        return Card(
          child: ListTile(
            leading: const CircleAvatar(child: Icon(Icons.chat_outlined)),
            title: Text(
              '${t.publicationName} · con ${t.peerNameFor(user!.id)}',
            ),
            subtitle: Text(
              t.lastMessagePreview.isEmpty
                  ? 'Conversación iniciada'
                  : t.lastMessagePreview,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: Text(
              t.updatedAt.toString().substring(11, 16),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            onTap: () => context.push('/chat/${Uri.encodeComponent(t.id)}'),
          ),
        );
      },
    );
  }
}

class _NotificationsTab extends StatelessWidget {
  const _NotificationsTab({required this.user, required this.events});
  final UserProfile? user;
  final List<AppNotificationEvent> events;

  @override
  Widget build(BuildContext context) {
    if (user == null) {
      return const Center(
        child: Text('Inicia sesión para ver tus notificaciones y estado FCM.'),
      );
    }
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        Card(
          child: ListTile(
            leading: Icon(
              firebaseReady
                  ? Icons.notifications_active
                  : Icons.notifications_paused_outlined,
            ),
            title: Text(
              firebaseReady
                  ? 'Firebase Cloud Messaging conectado'
                  : 'FCM en espera de credenciales de plataforma',
            ),
            subtitle: Text(
              fcmDeviceToken != null && fcmDeviceToken!.isNotEmpty
                  ? 'Token registrado: ${formatTokenPreview(fcmDeviceToken!)}'
                  : 'Proporciona google-services.json / FirebaseOptions para recibir push remotos con la app cerrada.',
            ),
          ),
        ),
        const SizedBox(height: 8),
        if (events.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(
              child: Text('No hay eventos de coincidencias o mensajes nuevos.'),
            ),
          )
        else
          ...events.map(
            (ev) => Card(
              child: ListTile(
                leading: Icon(switch (ev.kind) {
                  'match' => Icons.compare_arrows,
                  'message' => Icons.mark_chat_unread_outlined,
                  _ => Icons.check_circle_outline,
                }),
                title: Text(
                  ev.title,
                  style: TextStyle(
                    fontWeight: ev.read ? FontWeight.normal : FontWeight.bold,
                  ),
                ),
                subtitle: Text(ev.body),
                onTap: () async {
                  await context
                      .read<LostFoundBloc>()
                      .store
                      .markNotificationRead(ev.id);
                  if (context.mounted) {
                    context.read<LostFoundBloc>().add(
                      const RefreshUserActivity(),
                    );
                    context.push(ev.targetRoute);
                  }
                },
              ),
            ),
          ),
      ],
    );
  }
}

class _ProfileAndHistoryTab extends StatelessWidget {
  const _ProfileAndHistoryTab({
    required this.user,
    required this.allItems,
    required this.onSignInTap,
  });

  final UserProfile? user;
  final List<LostFoundItem> allItems;
  final VoidCallback onSignInTap;

  @override
  Widget build(BuildContext context) {
    if (user == null) {
      return Center(
        child: FilledButton.icon(
          onPressed: onSignInTap,
          icon: const Icon(Icons.login),
          label: const Text('Iniciar sesión para ver perfil e historial'),
        ),
      );
    }

    final myItems = allItems.where((i) => i.ownerId == user!.id).toList();
    final resolvedGlobal = allItems.where((i) => i.status.isResolved).toList();

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          child: ListTile(
            leading: CircleAvatar(
              backgroundImage: user!.photoUrl != null
                  ? NetworkImage(user!.photoUrl!)
                  : null,
              child: user!.photoUrl == null ? const Icon(Icons.person) : null,
            ),
            title: Text(user!.name),
            subtitle: Text(
              '${user!.email}\nOrigen sesión: ${user!.authSource == "google_oauth" ? "Google OAuth 2.0" : "Perfil local de desarrollo"}\nRegistro: ${user!.createdAt.toLocal().toString().substring(0, 10)}',
            ),
            isThreeLine: true,
            trailing: IconButton(
              onPressed: () =>
                  context.read<LostFoundBloc>().add(const SignOutRequested()),
              icon: const Icon(Icons.logout),
              tooltip: 'Cerrar sesión',
            ),
          ),
        ),
        const SizedBox(height: 16),
        Text(
          'Mis publicaciones (${myItems.length})',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 8),
        if (myItems.isEmpty)
          const Text('Aún no has registrado publicaciones con este perfil.')
        else
          ...myItems.map(
            (item) => Card(
              child: ListTile(
                title: Text('${item.name} (${item.status.label})'),
                subtitle: Text(
                  '${item.kind.label} · Publicado: ${item.createdAt.toString().substring(0, 10)}'
                  '${item.resolvedAt != null ? " · Resuelto: ${item.resolvedAt!.toString().substring(0, 10)}" : ""}',
                ),
                onTap: () => context.push(
                  '/publication/${Uri.encodeComponent(item.id)}',
                ),
              ),
            ),
          ),
        if (resolvedGlobal.isNotEmpty) ...[
          const SizedBox(height: 18),
          Text(
            'Archivo de objetos recuperados / entregados (${resolvedGlobal.length})',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          ...resolvedGlobal.map(
            (item) => Card(
              child: ListTile(
                leading: const Icon(
                  Icons.verified_outlined,
                  color: Colors.green,
                ),
                title: Text(item.name),
                subtitle: Text(
                  '${item.status.label} · Responsable: ${item.ownerName}',
                ),
                onTap: () => context.push(
                  '/publication/${Uri.encodeComponent(item.id)}',
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class LostFoundDetailPage extends StatelessWidget {
  const LostFoundDetailPage({super.key, required this.id});
  final String id;

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<LostFoundBloc, LostFoundState>(
      builder: (context, state) {
        final item = state.items.where((x) => x.id == id).firstOrNull;
        if (item == null) {
          return Scaffold(
            appBar: AppBar(title: const Text('Publicación')),
            body: const Center(child: Text('Publicación no encontrada.')),
          );
        }

        final isOwner = state.currentUser?.id == item.ownerId;
        final relatedMatches =
            state.items
                .where((c) => c.id != item.id)
                .map((c) => (c, possibleMatchScore(item, c)))
                .where((pair) => pair.$2 >= 3)
                .toList()
              ..sort((a, b) => b.$2.compareTo(a.$2));

        return Scaffold(
          appBar: AppBar(title: Text(item.kind.label)),
          body: SafeArea(
            top: false,
            child: ListView(
              padding: const EdgeInsets.all(18),
              children: [
                if (item.photoPath != null &&
                    File(item.photoPath!).existsSync())
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: Image.file(
                      File(item.photoPath!),
                      height: 220,
                      fit: BoxFit.cover,
                    ),
                  ),
                const SizedBox(height: 12),
                Text(
                  item.name,
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    Chip(label: Text('Estado: ${item.status.label}')),
                    Chip(label: Text(item.category)),
                    Chip(label: Text(item.location)),
                  ],
                ),
                const SizedBox(height: 12),
                Text(item.description),
                const SizedBox(height: 12),
                Text(
                  'Fecha del suceso: ${item.eventDate.toLocal().toString().substring(0, 10)}\n'
                  'Responsable: ${item.ownerName}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 18),
                if (isOwner) ...[
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (item.status == PublicationStatus.pending) ...[
                        FilledButton.tonalIcon(
                          onPressed: () => context.read<LostFoundBloc>().add(
                            ChangePublicationStatus(
                              item.id,
                              PublicationStatus.recovered,
                            ),
                          ),
                          icon: const Icon(Icons.check_circle_outline),
                          label: const Text('Marcar recuperado'),
                        ),
                        FilledButton.tonalIcon(
                          onPressed: () => context.read<LostFoundBloc>().add(
                            ChangePublicationStatus(
                              item.id,
                              PublicationStatus.delivered,
                            ),
                          ),
                          icon: const Icon(Icons.handshake_outlined),
                          label: const Text('Marcar entregado'),
                        ),
                      ],
                      OutlinedButton.icon(
                        onPressed: () {
                          context.read<LostFoundBloc>().add(
                            DeleteOwnPublication(item.id),
                          );
                          context.pop();
                        },
                        icon: const Icon(
                          Icons.delete_outline,
                          color: Colors.red,
                        ),
                        label: const Text('Eliminar'),
                      ),
                    ],
                  ),
                ] else ...[
                  FilledButton.icon(
                    onPressed: () async {
                      final bloc = context.read<LostFoundBloc>();
                      final me = bloc.state.currentUser;
                      if (me == null) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text(
                              'Inicia sesión primero para contactar al responsable.',
                            ),
                          ),
                        );
                        return;
                      }
                      try {
                        final thread = await bloc.store.openOrCreateThread(
                          publication: item,
                          requester: me,
                        );
                        bloc.add(const RefreshUserActivity());
                        if (context.mounted) {
                          context.push(
                            '/chat/${Uri.encodeComponent(thread.id)}',
                          );
                        }
                      } catch (e) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context)
                              .showSnackBar(SnackBar(content: Text('$e')));
                        }
                      }
                    },
                    icon: const Icon(Icons.chat_outlined),
                    label: Text('Contactar a ${item.ownerName} por chat'),
                  ),
                ],
                if (relatedMatches.isNotEmpty) ...[
                  const Divider(height: 32),
                  Text(
                    'Posibles coincidencias relacionadas (por verificar)',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  ...relatedMatches.map(
                    (pair) => Card(
                      child: ListTile(
                        leading: const Icon(Icons.compare_arrows),
                        title: Text(pair.$1.name),
                        subtitle: Text(
                          '${pair.$1.location} · Puntaje de afinidad ${pair.$2}/8',
                        ),
                        onTap: () => context.push(
                          '/publication/${Uri.encodeComponent(pair.$1.id)}',
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

class LostFoundAuthSheet extends StatefulWidget {
  const LostFoundAuthSheet({super.key});

  @override
  State<LostFoundAuthSheet> createState() => _LostFoundAuthSheetState();
}

class _LostFoundAuthSheetState extends State<LostFoundAuthSheet> {
  final TextEditingController _nameCtrl = TextEditingController(
    text: 'Ana Estudiante',
  );
  final TextEditingController _emailCtrl = TextEditingController(
    text: 'ana@universidad.edu',
  );

  @override
  void dispose() {
    _nameCtrl.dispose();
    _emailCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final showLocal = allowLocalDevProfiles;
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: EdgeInsets.only(
          left: 20,
          right: 20,
          top: 20,
          bottom: MediaQuery.viewInsetsOf(context).bottom + 20,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Autenticación de usuario',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 10),
            FilledButton.icon(
              onPressed: () {
                Navigator.pop(context);
                context.read<LostFoundBloc>().add(
                  const SignInGoogleRequested(),
                );
              },
              icon: const Icon(Icons.account_circle_outlined),
              label: const Text('Iniciar sesión con Google OAuth 2.0'),
            ),
            if (showLocal) ...[
              const Divider(height: 24),
              const Text(
                'Perfil local de desarrollo (solo en compilaciones sin OAuth ni modo release):',
                style: TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _nameCtrl,
                decoration: const InputDecoration(
                  labelText: 'Nombre completo',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _emailCtrl,
                decoration: const InputDecoration(
                  labelText: 'Correo electrónico',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                children: [
                  ActionChip(
                    label: const Text('Usar Ana'),
                    onPressed: () {
                      _nameCtrl.text = 'Ana Estudiante';
                      _emailCtrl.text = 'ana@universidad.edu';
                    },
                  ),
                  ActionChip(
                    label: const Text('Usar Carlos'),
                    onPressed: () {
                      _nameCtrl.text = 'Carlos Vigilancia';
                      _emailCtrl.text = 'carlos@universidad.edu';
                    },
                  ),
                ],
              ),
              const SizedBox(height: 10),
              FilledButton.tonal(
                onPressed: () {
                  context.read<LostFoundBloc>().add(
                    SignInLocalProfileRequested(
                      name: _nameCtrl.text,
                      email: _emailCtrl.text,
                    ),
                  );
                  Navigator.pop(context);
                },
                child: const Text('Activar perfil local'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _PublicationFormDialog extends StatefulWidget {
  const _PublicationFormDialog({required this.bloc, this.existing});
  final LostFoundBloc bloc;
  final LostFoundItem? existing;

  @override
  State<_PublicationFormDialog> createState() => _PublicationFormDialogState();
}

class _PublicationFormDialogState extends State<_PublicationFormDialog> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  late final TextEditingController _nameCtrl = TextEditingController(
    text: widget.existing?.name ?? '',
  );
  late final TextEditingController _descCtrl = TextEditingController(
    text: widget.existing?.description ?? '',
  );
  late final TextEditingController _locCtrl = TextEditingController(
    text: widget.existing?.location ?? '',
  );
  late PublicationKind _kind = widget.existing?.kind ?? PublicationKind.lost;
  late String _category =
      kPublicationCategories.contains(widget.existing?.category)
      ? widget.existing!.category
      : kPublicationCategories.first;
  late DateTime _eventDate = widget.existing?.eventDate ?? DateTime.now();
  late String? _photoPath = widget.existing?.photoPath;
  String? _photoError;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _descCtrl.dispose();
    _locCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickPhoto(ImageSource source) async {
    try {
      final picked = await ImagePicker().pickImage(
        source: source,
        imageQuality: 82,
      );
      if (picked != null && mounted) {
        setState(() {
          _photoPath = picked.path;
          _photoError = null;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _photoError = source == ImageSource.camera
              ? 'No se pudo acceder a la cámara.'
              : 'No se pudo acceder a la galería.',
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final existing = widget.existing;
    return AlertDialog(
      title: Text(existing == null ? 'Publicar objeto' : 'Editar publicación'),
      content: Form(
        key: _formKey,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (existing == null)
                SegmentedButton<PublicationKind>(
                  segments: const [
                    ButtonSegment(
                      value: PublicationKind.lost,
                      label: Text('Perdido'),
                      icon: Icon(Icons.search),
                    ),
                    ButtonSegment(
                      value: PublicationKind.found,
                      label: Text('Encontrado'),
                      icon: Icon(Icons.inventory_2_outlined),
                    ),
                  ],
                  selected: {_kind},
                  onSelectionChanged: (s) => setState(() => _kind = s.first),
                ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _nameCtrl,
                decoration: const InputDecoration(
                  labelText: 'Nombre del objeto *',
                  border: OutlineInputBorder(),
                ),
                validator: (v) =>
                    v == null || v.trim().isEmpty ? 'Ingresa el nombre' : null,
              ),
              const SizedBox(height: 10),
              DropdownButtonFormField<String>(
                initialValue: _category,
                decoration: const InputDecoration(
                  labelText: 'Categoría',
                  border: OutlineInputBorder(),
                ),
                items: kPublicationCategories
                    .map((c) => DropdownMenuItem(value: c, child: Text(c)))
                    .toList(),
                onChanged: (v) => setState(() => _category = v ?? _category),
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: _locCtrl,
                decoration: const InputDecoration(
                  labelText: 'Ubicación (edificio, salón, zona) *',
                  border: OutlineInputBorder(),
                ),
                validator: (v) => v == null || v.trim().isEmpty
                    ? 'Ingresa la ubicación'
                    : null,
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: _descCtrl,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: 'Descripción detallada *',
                  border: OutlineInputBorder(),
                ),
                validator: (v) => v == null || v.trim().isEmpty
                    ? 'Ingresa una descripción'
                    : null,
              ),
              const SizedBox(height: 8),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.event),
                title: Text(
                  'Fecha: ${_eventDate.toLocal().toString().substring(0, 10)}',
                ),
                trailing: TextButton(
                  onPressed: () async {
                    final picked = await showDatePicker(
                      context: context,
                      initialDate: _eventDate,
                      firstDate: DateTime(2020),
                      lastDate: DateTime.now().add(const Duration(days: 1)),
                    );
                    if (picked != null && mounted) {
                      setState(() => _eventDate = picked);
                    }
                  },
                  child: const Text('Cambiar'),
                ),
              ),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () => _pickPhoto(ImageSource.gallery),
                      icon: const Icon(Icons.photo_library_outlined),
                      label: const Text('Galería'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () => _pickPhoto(ImageSource.camera),
                      icon: const Icon(Icons.camera_alt_outlined),
                      label: const Text('Cámara'),
                    ),
                  ),
                ],
              ),
              if (_photoPath != null) ...[
                const SizedBox(height: 8),
                Text(
                  'Fotografía lista para persistir localmente',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
              if (_photoError != null) ...[
                const SizedBox(height: 6),
                Text(
                  _photoError!,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                    fontSize: 12,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancelar'),
        ),
        FilledButton(
          onPressed: () {
            if (!_formKey.currentState!.validate()) return;
            if (existing == null) {
              widget.bloc.add(
                SaveNewPublication(
                  kind: _kind,
                  name: _nameCtrl.text,
                  description: _descCtrl.text,
                  category: _category,
                  location: _locCtrl.text,
                  eventDate: _eventDate,
                  rawPhotoPath: _photoPath,
                ),
              );
            } else {
              widget.bloc.add(
                EditOwnPublication(
                  original: existing,
                  name: _nameCtrl.text,
                  description: _descCtrl.text,
                  category: _category,
                  location: _locCtrl.text,
                  eventDate: _eventDate,
                  rawPhotoPath: _photoPath,
                ),
              );
            }
            Navigator.pop(context);
          },
          child: const Text('Guardar'),
        ),
      ],
    );
  }
}

class DirectThreadChatPage extends StatefulWidget {
  const DirectThreadChatPage({super.key, required this.threadId});
  final String threadId;

  @override
  State<DirectThreadChatPage> createState() => _DirectThreadChatPageState();
}

class _DirectThreadChatPageState extends State<DirectThreadChatPage> {
  final TextEditingController _msgCtrl = TextEditingController();
  DirectThread? _thread;
  List<ThreadMessage> _messages = const [];
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _msgCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final bloc = context.read<LostFoundBloc>();
    final user = bloc.state.currentUser;
    if (user == null) {
      setState(() {
        _loading = false;
        _error = 'Debes iniciar sesión para abrir esta conversación privada.';
      });
      return;
    }
    try {
      final thread = await bloc.store.getAuthorizedThread(
        threadId: widget.threadId,
        userId: user.id,
      );
      final msgs = await bloc.store.listMessages(
        threadId: widget.threadId,
        userId: user.id,
      );
      if (mounted) {
        setState(() {
          _thread = thread;
          _messages = msgs;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _send() async {
    final text = _msgCtrl.text.trim();
    if (text.isEmpty) return;
    final bloc = context.read<LostFoundBloc>();
    final user = bloc.state.currentUser;
    if (user == null) return;
    _msgCtrl.clear();
    await bloc.store.sendThreadMessage(
      threadId: widget.threadId,
      sender: user,
      content: text,
    );
    bloc.add(const RefreshUserActivity());
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final me = context.watch<LostFoundBloc>().state.currentUser;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _thread == null || me == null
              ? 'Conversación'
              : '${_thread!.publicationName} · ${_thread!.peerNameFor(me.id)}',
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(_error!, textAlign: TextAlign.center),
              ),
            )
          : Column(
              children: [
                Expanded(
                  child: _messages.isEmpty
                      ? const Center(
                          child: Text(
                            'Escribe un mensaje para coordinar la entrega o verificación del objeto.',
                            textAlign: TextAlign.center,
                          ),
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.all(12),
                          itemCount: _messages.length,
                          itemBuilder: (context, index) {
                            final m = _messages[index];
                            final isMine = m.senderId == me?.id;
                            return Align(
                              alignment: isMine
                                  ? Alignment.centerRight
                                  : Alignment.centerLeft,
                              child: Container(
                                constraints: const BoxConstraints(
                                  maxWidth: 300,
                                ),
                                margin: const EdgeInsets.symmetric(vertical: 4),
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: isMine
                                      ? Theme.of(context)
                                            .colorScheme
                                            .primaryContainer
                                      : Theme.of(context)
                                            .colorScheme
                                            .surfaceContainerHighest,
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      m.senderName,
                                      style: const TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(m.content),
                                    const SizedBox(height: 4),
                                    Text(
                                      m.createdAt.toString().substring(0, 16),
                                      style: const TextStyle(fontSize: 10),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                ),
                SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _msgCtrl,
                            onSubmitted: (_) => _send(),
                            decoration: const InputDecoration(
                              hintText: 'Mensaje...',
                              border: OutlineInputBorder(),
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton.filled(
                          onPressed: _send,
                          icon: const Icon(Icons.send),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}
