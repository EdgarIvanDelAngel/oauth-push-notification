import 'dart:async';
import 'dart:io';

import 'package:app_links/app_links.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:image_picker/image_picker.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import 'lost_found_domain.dart';
import 'lost_found_store.dart';
import 'publication_sync.dart';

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

enum AuthLifecycleType { signedIn, signedOut }

final class AuthLifecycleEvent {
  const AuthLifecycleEvent({required this.type, this.user});
  final AuthLifecycleType type;
  final UserProfile? user;
}

abstract interface class AuthSessionGateway {
  bool get isConfigured;
  UserProfile? get currentUser;
  Stream<AuthLifecycleEvent> get onAuthStateChange;
  Future<UserProfile> signInWithGoogle();
  Future<void> signOut();
}

final class SupabaseAuthSessionGateway implements AuthSessionGateway {
  const SupabaseAuthSessionGateway();

  @override
  bool get isConfigured => supabaseReady && googleWebClientId.isNotEmpty;

  @override
  UserProfile? get currentUser {
    if (!supabaseReady) return null;
    final supaUser = Supabase.instance.client.auth.currentUser;
    return supaUser == null ? null : _mapSupabaseUser(supaUser);
  }

  @override
  Stream<AuthLifecycleEvent> get onAuthStateChange {
    if (!supabaseReady) return const Stream<AuthLifecycleEvent>.empty();
    return Supabase.instance.client.auth.onAuthStateChange.map((authState) {
      final sessionUser = authState.session?.user;
      if (authState.event == AuthChangeEvent.signedOut || sessionUser == null) {
        return const AuthLifecycleEvent(type: AuthLifecycleType.signedOut);
      }
      return AuthLifecycleEvent(
        type: AuthLifecycleType.signedIn,
        user: _mapSupabaseUser(sessionUser),
      );
    });
  }

  @override
  Future<UserProfile> signInWithGoogle() async {
    final account = await GoogleSignIn.instance.authenticate();
    final idToken = account.authentication.idToken;
    if (idToken == null || idToken.isEmpty) {
      throw const GoogleSignInException(
        code: GoogleSignInExceptionCode.unknownError,
        description: 'Google no devolvió un ID token válido.',
      );
    }
    final authRes = await Supabase.instance.client.auth.signInWithIdToken(
      provider: OAuthProvider.google,
      idToken: idToken,
    );
    final user = authRes.user;
    if (user == null) {
      throw StateError('No se obtuvo sesión de usuario en Supabase.');
    }
    return UserProfile(
      id: user.id,
      name: account.displayName ?? user.email ?? 'Usuario Google',
      email: account.email,
      photoUrl: account.photoUrl,
      authSource: 'google_oauth',
      createdAt: DateTime.now(),
    );
  }

  @override
  Future<void> signOut() async {
    try {
      await GoogleSignIn.instance.signOut();
    } catch (_) {}
    if (supabaseReady) {
      try {
        await Supabase.instance.client.auth.signOut();
      } catch (_) {}
    }
  }

  static UserProfile _mapSupabaseUser(User supaUser) {
    final meta = supaUser.userMetadata ?? const {};
    return UserProfile(
      id: supaUser.id,
      name: (meta['full_name'] ?? meta['name'] ?? supaUser.email ?? 'Usuario')
          .toString(),
      email: supaUser.email ?? '',
      photoUrl: meta['avatar_url']?.toString(),
      authSource: 'google_oauth',
      createdAt: DateTime.now(),
    );
  }
}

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

abstract interface class FcmDeviceRegistryGateway {
  bool get canSync;
  Future<void> registerDevice({
    required String token,
    required String platform,
    String? previousToken,
  });
  Future<void> deactivateDevice({required String token});
}

final class SupabaseFcmDeviceRegistryGateway
    implements FcmDeviceRegistryGateway {
  const SupabaseFcmDeviceRegistryGateway();

  @override
  bool get canSync =>
      supabaseReady && Supabase.instance.client.auth.currentSession != null;

  @override
  Future<void> registerDevice({
    required String token,
    required String platform,
    String? previousToken,
  }) async {
    if (!canSync || token.isEmpty) return;
    final params = <String, dynamic>{
      'p_fcm_token': token,
      'p_platform': platform,
      if (previousToken != null &&
          previousToken.isNotEmpty &&
          previousToken != token)
        'p_previous_fcm_token': previousToken,
    };
    await Supabase.instance.client.rpc('register_fcm_device', params: params);
  }

  @override
  Future<void> deactivateDevice({required String token}) async {
    if (!canSync || token.isEmpty) return;
    await Supabase.instance.client
        .from('user_fcm_devices')
        .update({'is_active': false})
        .eq('fcm_token', token);
  }
}

String currentDevicePlatform() {
  if (kIsWeb) return 'web';
  if (Platform.isAndroid) return 'android';
  if (Platform.isIOS) return 'ios';
  return 'unknown';
}

bool isRemoteSyncEligibleUser(UserProfile? user) =>
    user != null &&
    user.authSource == 'google_oauth' &&
    !user.id.startsWith('dev-');

abstract interface class FcmTokenGateway {
  Future<AuthorizationStatus> requestPermission();
  Future<String?> getToken();
  Stream<String> get onTokenRefresh;
}

class FirebaseFcmTokenGateway implements FcmTokenGateway {
  @override
  Future<AuthorizationStatus> requestPermission() async {
    final settings = await FirebaseMessaging.instance.requestPermission();
    return settings.authorizationStatus;
  }

  @override
  Future<String?> getToken() {
    // En firebase_messaging 17.1.0, register()/onRegistered devuelven el FID
    // (Firebase Installation ID). El token de registro FCM se obtiene con getToken().
    // ignore: deprecated_member_use
    return FirebaseMessaging.instance.getToken();
  }

  @override
  // En firebase_messaging 17.1.0, onTokenRefresh escucha FirebaseMessagingService.onNewToken.
  Stream<String> get onTokenRefresh =>
      // ignore: deprecated_member_use
      FirebaseMessaging.instance.onTokenRefresh;
}

Future<void> _handleFcmToken(
  LostFoundBloc bloc,
  String? token, {
  required String source,
}) async {
  if (token == null || token.isEmpty) {
    debugPrint('[FCM] Token FCM no disponible ($source).');
    return;
  }
  final previousMemoryToken = fcmDeviceToken;
  fcmDeviceToken = token;
  debugPrint(
    '[FCM] Token FCM actualizado ($source, longitud=${token.length}).',
  );
  final currentUser = bloc.state.currentUser;
  String? previousToken = previousMemoryToken;
  if (currentUser != null && !bloc.isClosed) {
    try {
      previousToken ??= await bloc.store.getFcmToken(currentUser.id);
      await bloc.store.saveFcmToken(currentUser.id, token);
    } catch (e, st) {
      debugPrint('[FCM] Error al guardar token FCM en SQLite: $e\n$st');
    }
  }
  if (!bloc.isClosed) {
    bloc.add(
      SyncFcmDeviceRequested(
        token: token,
        previousToken: previousToken != token ? previousToken : null,
      ),
    );
    bloc.add(const RefreshUserActivity());
  }
}

Future<StreamSubscription<String>?> setupFcmTokenRegistration(
  LostFoundBloc bloc, {
  FcmTokenGateway? gateway,
}) async {
  final fcmGateway = gateway ?? FirebaseFcmTokenGateway();

  try {
    final status = await fcmGateway.requestPermission();
    debugPrint('[FCM] Estado de permiso de notificaciones: ${status.name}.');
  } catch (e, st) {
    debugPrint('[FCM] Error al solicitar permisos de notificaciones: $e\n$st');
  }

  final subscription = fcmGateway.onTokenRefresh.listen(
    (token) {
      unawaited(_handleFcmToken(bloc, token, source: 'onTokenRefresh'));
    },
    onError: (Object e, StackTrace st) {
      debugPrint('[FCM] Error en stream onTokenRefresh: $e\n$st');
    },
  );

  try {
    final token = await fcmGateway.getToken();
    await _handleFcmToken(bloc, token, source: 'getToken');
  } catch (e, st) {
    debugPrint('[FCM] Error al obtener token FCM con getToken(): $e\n$st');
  }

  return subscription;
}

Future<void> _setupFcmAfterStartup(LostFoundBloc bloc) async {
  await setupFcmTokenRegistration(bloc);

  try {
    final initialMsg = await FirebaseMessaging.instance.getInitialMessage();
    final initialRoute = routeFromRemoteMessage(initialMsg);
    if (initialRoute != null && !bloc.isClosed) {
      bloc.add(NotificationRouteQueued(initialRoute));
    }
  } catch (e, st) {
    debugPrint('[FCM] Error en getInitialMessage(): $e\n$st');
  }

  FirebaseMessaging.onMessage.listen(
    (message) {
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
                  onPressed: () {
                    if (!bloc.isClosed) {
                      bloc.add(NotificationRouteQueued(target));
                    }
                  },
                ),
        ),
      );
    },
    onError: (Object e, StackTrace st) {
      debugPrint('[FCM] Error en stream onMessage: $e\n$st');
    },
  );

  FirebaseMessaging.onMessageOpenedApp.listen(
    (message) {
      final target = routeFromRemoteMessage(message);
      if (target != null && !bloc.isClosed) {
        bloc.add(NotificationRouteQueued(target));
      }
    },
    onError: (Object e, StackTrace st) {
      debugPrint('[FCM] Error en stream onMessageOpenedApp: $e\n$st');
    },
  );
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  if (supabaseUrl.isNotEmpty && supabaseAnonKey.isNotEmpty) {
    final parsedSupabaseUri = Uri.tryParse(supabaseUrl);
    final hasValidSupabaseUrl =
        parsedSupabaseUri != null &&
        parsedSupabaseUri.scheme == 'https' &&
        parsedSupabaseUri.host.isNotEmpty;
    if (!hasValidSupabaseUrl) {
      debugPrint('[OAuth] SUPABASE_URL no tiene formato HTTPS válido.');
    } else {
      try {
        await Supabase.initialize(
          url: supabaseUrl,
          publishableKey: supabaseAnonKey,
        );
        supabaseReady = true;
        debugPrint('[OAuth] Supabase inicializado correctamente.');
      } catch (e) {
        debugPrint('[OAuth] Error al inicializar Supabase (${e.runtimeType}).');
      }
    }
  } else {
    debugPrint(
      '[OAuth] Supabase omitido: faltan SUPABASE_URL o SUPABASE_ANON_KEY.',
    );
  }

  if (googleWebClientId.isNotEmpty || googleIosClientId.isNotEmpty) {
    try {
      await GoogleSignIn.instance.initialize(
        serverClientId: googleWebClientId.isEmpty ? null : googleWebClientId,
        clientId: googleIosClientId.isEmpty ? null : googleIosClientId,
      );
      debugPrint(
        '[OAuth] GoogleSignIn inicializado (webClientId=${googleWebClientId.isNotEmpty}).',
      );
    } catch (e) {
      debugPrint(
        '[OAuth] Error al inicializar GoogleSignIn (${e.runtimeType}).',
      );
    }
  } else {
    debugPrint('[OAuth] GoogleSignIn omitido: falta GOOGLE_WEB_CLIENT_ID.');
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
  } catch (e, st) {
    firebaseReady = false;
    debugPrint('[FCM] Error al inicializar Firebase Core/Messaging: $e\n$st');
  }

  String? initialDeepRoute;
  final links = AppLinks();
  try {
    final initialLink = await links.getInitialLink();
    initialDeepRoute = routeFromUri(initialLink);
  } catch (_) {}

  final bloc = LostFoundBloc(enablePeriodicSyncTimer: supabaseReady)
    ..add(const InitializeWorkspace());
  if (initialDeepRoute != null) {
    bloc.add(NotificationRouteQueued(initialDeepRoute));
  }

  runApp(BlocProvider.value(value: bloc, child: const LostFoundApp()));

  if (firebaseReady) {
    unawaited(_setupFcmAfterStartup(bloc));
  }

  links.uriLinkStream.listen((uri) {
    final route = routeFromUri(uri);
    if (route != null && !bloc.isClosed) {
      bloc.add(NotificationRouteQueued(route));
    }
  });
}

enum PublicationUiSyncBadge {
  pending('Pendiente de sincronización'),
  syncing('Sincronizando'),
  synced('Sincronizado'),
  recoverableError('Error recuperable'),
  conflictPaused('Conflicto pendiente'),
  reconcileRequired('Requiere reconciliación'),
  localOnly('Solo en este dispositivo');

  const PublicationUiSyncBadge(this.label);
  final String label;
}

PublicationUiSyncBadge resolveItemSyncBadge(
  LostFoundItem item, {
  SyncOutboxEntry? outboxEntry,
  required bool isSyncRunning,
}) {
  if (isLocalDevProfileOrId(userId: item.ownerId)) {
    return PublicationUiSyncBadge.localOnly;
  }
  if (outboxEntry?.status == SyncOutboxStatus.reconcileRequired ||
      item.syncStatus == PublicationSyncStatus.reconcileRequired) {
    return PublicationUiSyncBadge.reconcileRequired;
  }
  if (outboxEntry?.status == SyncOutboxStatus.conflictPaused ||
      item.syncStatus == PublicationSyncStatus.conflict) {
    return PublicationUiSyncBadge.conflictPaused;
  }
  if (isSyncRunning &&
      (outboxEntry?.isClaimed == true ||
          outboxEntry?.status == SyncOutboxStatus.pending)) {
    return PublicationUiSyncBadge.syncing;
  }
  if (outboxEntry?.status == SyncOutboxStatus.retryWait ||
      outboxEntry?.status == SyncOutboxStatus.failedPermanent ||
      item.syncStatus == PublicationSyncStatus.error) {
    return PublicationUiSyncBadge.recoverableError;
  }
  if (outboxEntry != null ||
      item.syncStatus == PublicationSyncStatus.pending ||
      item.pendingRemotePhotoPath != null) {
    return PublicationUiSyncBadge.pending;
  }
  return PublicationUiSyncBadge.synced;
}

String friendlySyncErrorMessage(SyncOutboxEntry? entry) {
  final raw = (entry?.lastError ?? '').trim();
  final lower = raw.toLowerCase();
  if (raw.isEmpty) {
    return 'Esperando reconexión para completar la sincronización.';
  }
  if (lower.contains('tombstone_terminal') ||
      lower.contains('conflict_deleted') ||
      lower.contains('eliminada remotamente')) {
    return 'Esta publicación ya fue eliminada en el servidor y no puede reactivarse.';
  }
  if (lower.contains('conflict_missing')) {
    return 'La publicación aún no existe o fue retirada en el servidor.';
  }
  if (lower.contains('conflict_max_rebases_exceeded') ||
      lower.contains('reconcile_conflict_detected') ||
      lower.contains('conflict_version')) {
    return 'La publicación cambió en otro dispositivo mientras trabajabas sin conexión.';
  }
  if (lower.contains('expired_cooperative_window_14d') ||
      lower.contains('expired_mutation') ||
      lower.contains('clock_skew_rejected')) {
    return 'La sincronización necesita verificar el estado actual en el servidor antes de continuar.';
  }
  if (lower.contains('5 mb') ||
      lower.contains('jpeg') ||
      lower.contains('png') ||
      lower.contains('webp')) {
    return 'La fotografía no cumple los requisitos de formato (JPEG, PNG o WEBP) o supera 5 MB.';
  }
  if (lower.contains('socket') ||
      lower.contains('timeout') ||
      lower.contains('network') ||
      lower.contains('conexión') ||
      lower.contains('red transitorio')) {
    return 'Sin conexión estable. Tus cambios locales siguen guardados y se reintentarán automáticamente.';
  }
  if (lower.contains('sesión') || lower.contains('unauthenticated')) {
    return 'Inicia sesión con Google para reanudar la sincronización con el servidor.';
  }
  return 'No se pudo completar el envío automático. Puedes verificar o reintentar cuando tengas conexión.';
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
    this.removePhoto = false,
  });

  final LostFoundItem original;
  final String name;
  final String description;
  final String category;
  final String location;
  final DateTime eventDate;
  final String? rawPhotoPath;
  final bool removePhoto;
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

class SyncPublicationsRequested extends LostFoundEvent {
  const SyncPublicationsRequested({this.trigger = SyncTrigger.manual});
  final SyncTrigger trigger;
}

class AppLifecycleResumed extends LostFoundEvent {
  const AppLifecycleResumed();
}

class RetryPublicationSyncRequested extends LostFoundEvent {
  const RetryPublicationSyncRequested(this.publicationId);
  final String publicationId;
}

class ResolvePublicationConflictRequested extends LostFoundEvent {
  const ResolvePublicationConflictRequested({
    required this.publicationId,
    required this.strategy,
  });

  final String publicationId;
  final ExpiredReconciliationStrategy strategy;
}

class SyncFcmDeviceRequested extends LostFoundEvent {
  const SyncFcmDeviceRequested({required this.token, this.previousToken});
  final String token;
  final String? previousToken;
}

class NotificationRouteQueued extends LostFoundEvent {
  const NotificationRouteQueued(this.route);
  final String route;
}

class NotificationRouteConsumed extends LostFoundEvent {
  const NotificationRouteConsumed();
}

class _ExternalAuthStateChanged extends LostFoundEvent {
  const _ExternalAuthStateChanged(this.event);
  final AuthLifecycleEvent event;
}

class _SyncExecutionFinished extends LostFoundEvent {
  const _SyncExecutionFinished({
    required this.succeeded,
    this.syncErrorBanner,
    this.clearErrorBanner = false,
    this.syncedAtUtc,
  });

  final bool succeeded;
  final String? syncErrorBanner;
  final bool clearErrorBanner;
  final DateTime? syncedAtUtc;
}

class LostFoundState {
  const LostFoundState({
    this.loading = false,
    this.isSyncing = false,
    this.currentUser,
    this.items = const [],
    this.filter = const PublicationFilter(),
    this.matches = const [],
    this.threads = const [],
    this.notifications = const [],
    this.outboxByPublicationId = const {},
    this.pendingCleanupCount = 0,
    this.lastSyncedAt,
    this.syncErrorBanner,
    this.feedbackMessage,
    this.pendingNotificationRoute,
  });

  final bool loading;
  final bool isSyncing;
  final UserProfile? currentUser;
  final List<LostFoundItem> items;
  final PublicationFilter filter;
  final List<PotentialMatch> matches;
  final List<DirectThread> threads;
  final List<AppNotificationEvent> notifications;
  final Map<String, SyncOutboxEntry> outboxByPublicationId;
  final int pendingCleanupCount;
  final DateTime? lastSyncedAt;
  final String? syncErrorBanner;
  final String? feedbackMessage;
  final String? pendingNotificationRoute;

  bool get canNavigatePendingRoute {
    final route = pendingNotificationRoute;
    if (route == null || loading) return false;
    if (route.startsWith('/chat/')) return currentUser != null;
    return true;
  }

  int get unreadNotificationsCount =>
      notifications.where((n) => !n.read).length;

  int get pendingSyncCount => outboxByPublicationId.values
      .where(
        (e) =>
            e.status == SyncOutboxStatus.pending ||
            e.status == SyncOutboxStatus.retryWait,
      )
      .length;

  int get conflictCount => outboxByPublicationId.values
      .where((e) => e.status == SyncOutboxStatus.conflictPaused)
      .length;

  int get reconcileRequiredCount => outboxByPublicationId.values
      .where((e) => e.status == SyncOutboxStatus.reconcileRequired)
      .length;

  int get recoverableErrorCount => outboxByPublicationId.values
      .where(
        (e) =>
            e.status == SyncOutboxStatus.retryWait ||
            e.status == SyncOutboxStatus.failedPermanent,
      )
      .length;

  PublicationUiSyncBadge badgeFor(LostFoundItem item) => resolveItemSyncBadge(
    item,
    outboxEntry: outboxByPublicationId[item.id],
    isSyncRunning: isSyncing,
  );

  LostFoundState copyWith({
    bool? loading,
    bool? isSyncing,
    UserProfile? currentUser,
    bool clearUser = false,
    List<LostFoundItem>? items,
    PublicationFilter? filter,
    List<PotentialMatch>? matches,
    List<DirectThread>? threads,
    List<AppNotificationEvent>? notifications,
    Map<String, SyncOutboxEntry>? outboxByPublicationId,
    int? pendingCleanupCount,
    DateTime? lastSyncedAt,
    String? syncErrorBanner,
    bool clearSyncErrorBanner = false,
    String? feedbackMessage,
    bool clearFeedback = false,
    String? pendingNotificationRoute,
    bool clearPendingNotificationRoute = false,
  }) {
    return LostFoundState(
      loading: loading ?? this.loading,
      isSyncing: isSyncing ?? this.isSyncing,
      currentUser: clearUser ? null : (currentUser ?? this.currentUser),
      items: items ?? this.items,
      filter: filter ?? this.filter,
      matches: matches ?? this.matches,
      threads: threads ?? this.threads,
      notifications: notifications ?? this.notifications,
      outboxByPublicationId:
          outboxByPublicationId ?? this.outboxByPublicationId,
      pendingCleanupCount: pendingCleanupCount ?? this.pendingCleanupCount,
      lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
      syncErrorBanner: clearSyncErrorBanner
          ? null
          : (syncErrorBanner ?? this.syncErrorBanner),
      feedbackMessage: clearFeedback
          ? null
          : (feedbackMessage ?? this.feedbackMessage),
      pendingNotificationRoute: clearPendingNotificationRoute
          ? null
          : (pendingNotificationRoute ?? this.pendingNotificationRoute),
    );
  }
}

class LostFoundBloc extends Bloc<LostFoundEvent, LostFoundState> {
  LostFoundBloc({
    LostFoundStore? store,
    AuthSessionGateway? authGateway,
    FcmDeviceRegistryGateway? deviceRegistryGateway,
    PublicationSyncGateway? publicationSyncGateway,
    PublicationSyncCoordinator? syncCoordinator,
    PublicationPhotoService? photoService,
    bool enablePeriodicSyncTimer = false,
    this.enableAutoRetryTimer = true,
  }) : _store = store ?? LostFoundStore.instance,
       _authGateway = authGateway ?? const SupabaseAuthSessionGateway(),
       _deviceRegistryGateway =
           deviceRegistryGateway ?? const SupabaseFcmDeviceRegistryGateway(),
       _publicationSyncGateway =
           publicationSyncGateway ??
           SupabasePublicationSyncGateway(isReadyProvider: () => supabaseReady),
       super(const LostFoundState()) {
    _syncCoordinator =
        syncCoordinator ??
        PublicationSyncCoordinator(
          store: _store,
          gateway: _publicationSyncGateway,
        );
    _photoService =
        photoService ??
        PublicationPhotoService(gateway: _publicationSyncGateway);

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
    on<RefreshUserActivity>((_, emit) async {
      if (!_workspaceInitialized) return;
      if (_pendingRemoteDeviceSync &&
          isRemoteSyncEligibleUser(state.currentUser)) {
        await _syncFcmDeviceForUser(state.currentUser);
      }
      await _reloadAll(emit);
    });
    on<SyncPublicationsRequested>(_onSyncPublicationsRequested);
    on<AppLifecycleResumed>(_onAppLifecycleResumed);
    on<RetryPublicationSyncRequested>(_onRetryPublicationSync);
    on<ResolvePublicationConflictRequested>(_onResolvePublicationConflict);
    on<_SyncExecutionFinished>(_onSyncExecutionFinished);
    on<SyncFcmDeviceRequested>(_onSyncFcmDevice);
    on<NotificationRouteQueued>(_onNotificationRouteQueued);
    on<NotificationRouteConsumed>(
      (_, emit) => emit(state.copyWith(clearPendingNotificationRoute: true)),
    );
    on<_ExternalAuthStateChanged>(_onExternalAuthStateChanged);

    _authSub = _authGateway.onAuthStateChange.listen((event) {
      if (!isClosed) {
        add(_ExternalAuthStateChanged(event));
      }
    });

    if (enablePeriodicSyncTimer) {
      _periodicSyncTimer = Timer.periodic(kPeriodicFullSummaryInterval, (_) {
        if (!_isClosed &&
            !isClosed &&
            _isRemotePublicationSyncActive(state.currentUser)) {
          add(const SyncPublicationsRequested(trigger: SyncTrigger.periodic));
        }
      });
    }
  }

  final LostFoundStore _store;
  final AuthSessionGateway _authGateway;
  final FcmDeviceRegistryGateway _deviceRegistryGateway;
  final PublicationSyncGateway _publicationSyncGateway;
  late final PublicationSyncCoordinator _syncCoordinator;
  late final PublicationPhotoService _photoService;
  final bool enableAutoRetryTimer;

  StreamSubscription<AuthLifecycleEvent>? _authSub;
  Timer? _retryTimer;
  Timer? _periodicSyncTimer;
  bool _isExplicitAuthInProgress = false;
  bool _pendingRemoteDeviceSync = false;
  String? _lastSyncedUserId;
  String? _lastSyncedToken;
  bool _syncInFlight = false;
  SyncTrigger? _queuedSyncTrigger;
  bool _workspaceInitialized = false;
  bool _isClosed = false;

  LostFoundStore get store => _store;
  PublicationSyncCoordinator get syncCoordinator => _syncCoordinator;
  PublicationPhotoService get photoService => _photoService;

  bool _isRemotePublicationSyncActive(UserProfile? user) =>
      isRemotePublicationSyncEligibleProfile(user) &&
      _publicationSyncGateway.hasActiveSession;

  static int _triggerPriority(SyncTrigger trigger) => switch (trigger) {
    SyncTrigger.initial => 4,
    SyncTrigger.appResumed => 3,
    SyncTrigger.manual => 2,
    SyncTrigger.periodic => 1,
  };

  static SyncTrigger _mergeTrigger(SyncTrigger? existing, SyncTrigger next) {
    if (existing == null) return next;
    return _triggerPriority(next) >= _triggerPriority(existing)
        ? next
        : existing;
  }

  void _cancelSyncTimers() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  @override
  Future<void> close() async {
    _isClosed = true;
    _cancelSyncTimers();
    _periodicSyncTimer?.cancel();
    _periodicSyncTimer = null;
    await _authSub?.cancel();
    return super.close();
  }

  void _triggerBackgroundSync(
    UserProfile? user,
    SyncTrigger trigger, {
    Emitter<LostFoundState>? emit,
  }) {
    if (_isClosed || isClosed) return;
    if (!_isRemotePublicationSyncActive(user)) return;

    if (_syncInFlight) {
      _queuedSyncTrigger = _mergeTrigger(_queuedSyncTrigger, trigger);
      return;
    }

    _syncInFlight = true;
    _cancelSyncTimers();
    if (emit != null) {
      emit(state.copyWith(isSyncing: true, clearSyncErrorBanner: true));
    }
    unawaited(_runBackgroundSync(user!, trigger));
  }

  Future<void> _runBackgroundSync(
    UserProfile profile,
    SyncTrigger trigger,
  ) async {
    try {
      if (trigger == SyncTrigger.initial || trigger == SyncTrigger.appResumed) {
        await _syncCoordinator.recoverInterruptedWork();
      }
      final summary = await _syncCoordinator.runSyncCycle(
        activeProfile: profile,
        trigger: trigger,
      );
      String? banner;
      if (summary.outbox.reconcileRequiredCount > 0) {
        banner = 'Hay publicaciones que requieren reconciliación antes de poder editarse.';
      } else if (summary.outbox.conflictPausedCount > 0) {
        banner = 'Hay conflictos pendientes de revisión entre tu dispositivo y el servidor.';
      } else if (summary.outbox.failedPermanentCount > 0) {
        banner = 'Algunas publicaciones no pudieron enviarse automáticamente. Revisa su detalle.';
      }
      if (!_isClosed && !isClosed) {
        add(
          _SyncExecutionFinished(
            succeeded: true,
            syncErrorBanner: banner,
            clearErrorBanner: banner == null,
            syncedAtUtc: DateTime.now().toUtc(),
          ),
        );
      }
    } catch (rawError) {
      final syncErr = PublicationSyncException.fromError(rawError);
      final banner = syncErr.isTransient
          ? 'Sin conexión estable. Tus cambios locales permanecen protegidos para reintento.'
          : syncErr.kind == PublicationSyncErrorKind.unauthenticated
          ? 'Inicia sesión nuevamente para sincronizar tus publicaciones.'
          : 'No se pudo completar la sincronización en este momento.';
      if (!_isClosed && !isClosed) {
        add(_SyncExecutionFinished(succeeded: false, syncErrorBanner: banner));
      }
    }
  }

  Future<void> _onSyncPublicationsRequested(
    SyncPublicationsRequested event,
    Emitter<LostFoundState> emit,
  ) async {
    final user = state.currentUser;
    if (!isRemotePublicationSyncEligibleProfile(user)) return;
    if (!_publicationSyncGateway.hasActiveSession) {
      await _reloadAll(
        emit,
        feedback: 'Sin sesión activa en Supabase. Los cambios locales se enviarán al reconectar.',
      );
      return;
    }
    _triggerBackgroundSync(user, event.trigger, emit: emit);
  }

  Future<void> _onAppLifecycleResumed(
    AppLifecycleResumed event,
    Emitter<LostFoundState> emit,
  ) async {
    final user = state.currentUser;
    if (!isRemotePublicationSyncEligibleProfile(user)) return;
    await _syncCoordinator.handleSessionChanged(user);
    if (_publicationSyncGateway.hasActiveSession) {
      await _syncCoordinator.recoverInterruptedWork();
      _triggerBackgroundSync(user, SyncTrigger.appResumed, emit: emit);
    } else {
      await _reloadAll(emit);
    }
  }

  Future<void> _onSyncExecutionFinished(
    _SyncExecutionFinished event,
    Emitter<LostFoundState> emit,
  ) async {
    _syncInFlight = false;
    await _reloadAll(
      emit,
      isSyncing: false,
      lastSyncedAt: event.succeeded ? event.syncedAtUtc : state.lastSyncedAt,
      syncErrorBanner: event.clearErrorBanner ? null : event.syncErrorBanner,
      clearSyncErrorBanner: event.clearErrorBanner,
    );

    if (_isClosed || isClosed) return;

    final queued = _queuedSyncTrigger;
    _queuedSyncTrigger = null;
    if (queued != null && _isRemotePublicationSyncActive(state.currentUser)) {
      _triggerBackgroundSync(state.currentUser, queued, emit: emit);
      return;
    }

    if (enableAutoRetryTimer &&
        _isRemotePublicationSyncActive(state.currentUser)) {
      _scheduleRetryTimerIfNeeded();
    }
  }

  void _scheduleRetryTimerIfNeeded() {
    _cancelSyncTimers();
    DateTime? earliestRetry;
    for (final entry in state.outboxByPublicationId.values) {
      if (entry.status == SyncOutboxStatus.retryWait &&
          entry.nextRetryAt != null) {
        if (earliestRetry == null ||
            entry.nextRetryAt!.isBefore(earliestRetry)) {
          earliestRetry = entry.nextRetryAt;
        }
      }
    }
    if (earliestRetry == null) return;
    final nowCalibrated = _syncCoordinator.clockCalibrator
        .estimatedServerNowUtc();
    var delay = earliestRetry.difference(nowCalibrated);
    if (delay < const Duration(milliseconds: 200)) {
      delay = const Duration(milliseconds: 200);
    } else if (delay > const Duration(minutes: 5)) {
      delay = const Duration(minutes: 5);
    }
    _retryTimer = Timer(delay, () {
      if (!_isClosed &&
          !isClosed &&
          _isRemotePublicationSyncActive(state.currentUser)) {
        add(const SyncPublicationsRequested(trigger: SyncTrigger.manual));
      }
    });
  }

  Future<void> _onRetryPublicationSync(
    RetryPublicationSyncRequested event,
    Emitter<LostFoundState> emit,
  ) async {
    final reset = await _store.resetOutboxEntryForManualRetry(
      publicationId: event.publicationId,
    );
    await _reloadAll(
      emit,
      feedback: reset ? 'Reintento programado.' : 'Esta publicación requiere resolución manual antes de reintentarse.',
    );
    if (reset) {
      _triggerBackgroundSync(state.currentUser, SyncTrigger.manual, emit: emit);
    }
  }

  Future<void> _onResolvePublicationConflict(
    ResolvePublicationConflictRequested event,
    Emitter<LostFoundState> emit,
  ) async {
    final user = state.currentUser;
    if (!isRemotePublicationSyncEligibleProfile(user) ||
        !_publicationSyncGateway.hasActiveSession) {
      emit(
        state.copyWith(
          feedbackMessage: 'Necesitas conexión e iniciar sesión con Google para resolver este conflicto.',
        ),
      );
      return;
    }

    final entry = await _store.getOutboxEntry(entityId: event.publicationId);
    if (entry == null) {
      await _reloadAll(
        emit,
        feedback: 'La publicación ya se encuentra sincronizada.',
      );
      return;
    }

    emit(state.copyWith(loading: true, clearFeedback: true));
    try {
      final ExpiredReconciliationResult result;
      if (entry.status == SyncOutboxStatus.reconcileRequired) {
        result = await _syncCoordinator.reconcileExpiredPublication(
          event.publicationId,
          strategy: event.strategy,
          activeProfile: user,
        );
      } else {
        result = await _syncCoordinator.resolveConflictPausedPublication(
          event.publicationId,
          strategy: event.strategy,
          activeProfile: user,
        );
      }

      final msg = switch (result.outcome) {
        ExpiredReconciliationOutcome.alreadyAppliedOnServer =>
          'Tu cambio ya figuraba aplicado en el servidor. Estado actualizado.',
        ExpiredReconciliationOutcome.adoptedServerState =>
          'Se aplicó la versión confirmada del servidor.',
        ExpiredReconciliationOutcome.reissuedWithNewMutationId =>
          'Cambios locales listos para reenviarse sobre la revisión actual.',
        ExpiredReconciliationOutcome.pausedOnConflict => 'La publicación ya fue eliminada en el servidor o presenta otro cambio concurrente; solo puedes adoptar el estado del servidor.',
      };

      await _reloadAll(emit, feedback: msg);
      if (result.outcome ==
          ExpiredReconciliationOutcome.reissuedWithNewMutationId) {
        _triggerBackgroundSync(user, SyncTrigger.manual, emit: emit);
      }
    } catch (rawError) {
      final syncErr = PublicationSyncException.fromError(rawError);
      await _reloadAll(
        emit,
        feedback: syncErr.isTransient
            ? 'No se pudo contactar al servidor para resolver el conflicto. Intenta más tarde.'
            : 'No se pudo completar la reconciliación en este momento.',
      );
    }
  }

  Future<void> _syncFcmDeviceForUser(
    UserProfile? user, {
    String? tokenOverride,
    String? previousToken,
  }) async {
    if (!isRemoteSyncEligibleUser(user)) return;
    final resolvedToken = (tokenOverride != null && tokenOverride.isNotEmpty)
        ? tokenOverride
        : (fcmDeviceToken != null && fcmDeviceToken!.isNotEmpty)
        ? fcmDeviceToken
        : await _store.getFcmToken(user!.id);
    if (resolvedToken == null || resolvedToken.isEmpty) return;

    if (!_deviceRegistryGateway.canSync) {
      _pendingRemoteDeviceSync = true;
      return;
    }

    final effectivePrevious =
        (previousToken != null &&
            previousToken.isNotEmpty &&
            previousToken != resolvedToken)
        ? previousToken
        : (_lastSyncedUserId == user!.id &&
              _lastSyncedToken != null &&
              _lastSyncedToken != resolvedToken)
        ? _lastSyncedToken
        : null;

    if (!_pendingRemoteDeviceSync &&
        _lastSyncedUserId == user!.id &&
        _lastSyncedToken == resolvedToken &&
        effectivePrevious == null) {
      return;
    }

    try {
      await _deviceRegistryGateway.registerDevice(
        token: resolvedToken,
        platform: currentDevicePlatform(),
        previousToken: effectivePrevious,
      );
      _pendingRemoteDeviceSync = false;
      _lastSyncedUserId = user!.id;
      _lastSyncedToken = resolvedToken;
      debugPrint(
        '[FCM] Dispositivo sincronizado remotamente (longitud=${resolvedToken.length}).',
      );
    } catch (e) {
      _pendingRemoteDeviceSync = true;
      debugPrint(
        '[FCM] Error no bloqueante al sincronizar dispositivo (${e.runtimeType}).',
      );
    }
  }

  Future<void> _onSyncFcmDevice(
    SyncFcmDeviceRequested event,
    Emitter<LostFoundState> emit,
  ) async {
    await _syncFcmDeviceForUser(
      state.currentUser,
      tokenOverride: event.token,
      previousToken: event.previousToken,
    );
  }

  Future<void> _onInitialize(
    InitializeWorkspace event,
    Emitter<LostFoundState> emit,
  ) async {
    emit(state.copyWith(loading: true, clearFeedback: true));
    UserProfile? restored = _authGateway.currentUser;
    if (restored != null) {
      await _store.saveActiveProfile(restored);
    } else {
      restored = await _store.getActiveProfile();
    }

    await _syncCoordinator.handleSessionChanged(restored);
    await _syncPhotoCachesForSession(restored, forceClearDisk: false);

    String? previousToken;
    if (restored != null && fcmDeviceToken != null) {
      previousToken = await _store.getFcmToken(restored.id);
      await _store.saveFcmToken(restored.id, fcmDeviceToken!);
    }

    await _reloadAll(emit, overrideUser: restored);
    _workspaceInitialized = true;
    if (restored != null && isRemoteSyncEligibleUser(restored)) {
      await _syncFcmDeviceForUser(restored, previousToken: previousToken);
    }
    if (_isRemotePublicationSyncActive(restored)) {
      await _syncCoordinator.recoverInterruptedWork();
      _triggerBackgroundSync(restored, SyncTrigger.initial, emit: emit);
    }
  }

  Future<void> _onSignInGoogle(
    SignInGoogleRequested event,
    Emitter<LostFoundState> emit,
  ) async {
    if (state.loading || _isExplicitAuthInProgress) return;
    if (!_authGateway.isConfigured) {
      emit(
        state.copyWith(
          feedbackMessage: 'Google OAuth real requiere SUPABASE_URL, SUPABASE_ANON_KEY y GOOGLE_WEB_CLIENT_ID. Usa el acceso de desarrollo para pruebas locales.',
        ),
      );
      return;
    }
    _isExplicitAuthInProgress = true;
    emit(state.copyWith(loading: true, clearFeedback: true));
    try {
      final prevUid = state.currentUser?.id.trim().toLowerCase();
      final profile = await _authGateway.signInWithGoogle();
      await _store.saveActiveProfile(profile);
      await _syncCoordinator.handleSessionChanged(profile);
      await _syncPhotoCachesForSession(
        profile,
        forceClearDisk:
            prevUid != null && prevUid != profile.id.trim().toLowerCase(),
      );
      String? previousToken;
      if (fcmDeviceToken != null) {
        previousToken = await _store.getFcmToken(profile.id);
        await _store.saveFcmToken(profile.id, fcmDeviceToken!);
      }
      await _reloadAll(
        emit,
        overrideUser: profile,
        feedback: 'Sesión iniciada con Google OAuth (${profile.email}).',
      );
      await _syncFcmDeviceForUser(profile, previousToken: previousToken);
      if (_isRemotePublicationSyncActive(profile)) {
        await _syncCoordinator.recoverInterruptedWork();
        _triggerBackgroundSync(profile, SyncTrigger.initial, emit: emit);
      }
    } on GoogleSignInException catch (e) {
      if (e.code == GoogleSignInExceptionCode.canceled) {
        emit(state.copyWith(loading: false, clearFeedback: true));
      } else {
        emit(
          state.copyWith(
            loading: false,
            feedbackMessage:
                'No se pudo completar el inicio de sesión con Google (${e.code.name}). Verifica tu conexión o configuración.',
          ),
        );
      }
    } on AuthException catch (e) {
      emit(
        state.copyWith(
          loading: false,
          feedbackMessage:
              'No se pudo validar la sesión con Supabase: ${e.message}',
        ),
      );
    } catch (_) {
      emit(
        state.copyWith(
          loading: false,
          feedbackMessage: 'Error inesperado al iniciar sesión con Google. Inténtalo nuevamente.',
        ),
      );
    } finally {
      _isExplicitAuthInProgress = false;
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
    await _syncCoordinator.handleSessionChanged(null);
    await _syncPhotoCachesForSession(profile, forceClearDisk: true);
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
    if (_isExplicitAuthInProgress) return;
    _isExplicitAuthInProgress = true;
    try {
      _cancelSyncTimers();
      _queuedSyncTrigger = null;
      final signingOutUser = state.currentUser;
      if (isRemoteSyncEligibleUser(signingOutUser) &&
          _deviceRegistryGateway.canSync) {
        final tokenToDeactivate =
            (fcmDeviceToken != null && fcmDeviceToken!.isNotEmpty)
            ? fcmDeviceToken
            : await _store.getFcmToken(signingOutUser!.id);
        if (tokenToDeactivate != null && tokenToDeactivate.isNotEmpty) {
          try {
            await _deviceRegistryGateway.deactivateDevice(
              token: tokenToDeactivate,
            );
            debugPrint(
              '[FCM] Dispositivo desactivado remotamente al cerrar sesión.',
            );
          } catch (e) {
            debugPrint(
              '[FCM] Error no bloqueante al desactivar dispositivo (${e.runtimeType}).',
            );
          }
        }
      }
      _pendingRemoteDeviceSync = false;
      _lastSyncedUserId = null;
      _lastSyncedToken = null;
      await _authGateway.signOut();
      await _store.clearActiveSession();
      await _syncCoordinator.handleSessionChanged(null);
      await _syncPhotoCachesForSession(null, forceClearDisk: true);
      final items = _visibleItemsForUser(await _store.list(), null);
      final outboxMap = await _loadOutboxForItems(items, null);
      emit(
        LostFoundState(
          items: items,
          matches: findPotentialMatches(items),
          filter: state.filter,
          outboxByPublicationId: outboxMap,
          feedbackMessage: 'Sesión cerrada.',
          pendingNotificationRoute: null,
        ),
      );
    } finally {
      _isExplicitAuthInProgress = false;
    }
  }

  Future<void> _onExternalAuthStateChanged(
    _ExternalAuthStateChanged wrapper,
    Emitter<LostFoundState> emit,
  ) async {
    if (_isExplicitAuthInProgress) return;
    final event = wrapper.event;
    switch (event.type) {
      case AuthLifecycleType.signedOut:
        _cancelSyncTimers();
        _queuedSyncTrigger = null;
        _pendingRemoteDeviceSync = false;
        _lastSyncedUserId = null;
        _lastSyncedToken = null;
        await _syncCoordinator.handleSessionChanged(null);
        await _syncPhotoCachesForSession(null, forceClearDisk: true);
        if (state.currentUser?.authSource == 'google_oauth') {
          await _store.clearActiveSession();
          final items = _visibleItemsForUser(await _store.list(), null);
          final outboxMap = await _loadOutboxForItems(items, null);
          emit(
            LostFoundState(
              items: items,
              matches: findPotentialMatches(items),
              filter: state.filter,
              outboxByPublicationId: outboxMap,
              feedbackMessage: 'Tu sesión de Google expiró o se cerró. Inicia sesión nuevamente.',
              pendingNotificationRoute: null,
            ),
          );
        }
      case AuthLifecycleType.signedIn:
        final user = event.user;
        if (user == null || state.currentUser?.id == user.id) return;
        final prevUid = state.currentUser?.id.trim().toLowerCase();
        await _store.saveActiveProfile(user);
        await _syncCoordinator.handleSessionChanged(user);
        await _syncPhotoCachesForSession(
          user,
          forceClearDisk:
              prevUid != null && prevUid != user.id.trim().toLowerCase(),
        );
        String? previousToken;
        if (fcmDeviceToken != null) {
          previousToken = await _store.getFcmToken(user.id);
          await _store.saveFcmToken(user.id, fcmDeviceToken!);
        }
        await _reloadAll(emit, overrideUser: user);
        await _syncFcmDeviceForUser(user, previousToken: previousToken);
        if (_isRemotePublicationSyncActive(user)) {
          await _syncCoordinator.recoverInterruptedWork();
          _triggerBackgroundSync(user, SyncTrigger.initial, emit: emit);
        }
    }
  }

  void _onNotificationRouteQueued(
    NotificationRouteQueued event,
    Emitter<LostFoundState> emit,
  ) {
    final route = event.route.trim();
    if (!route.startsWith('/publication/') && !route.startsWith('/chat/')) {
      return;
    }
    if (state.pendingNotificationRoute == route) return;
    emit(state.copyWith(pendingNotificationRoute: route));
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
    final isRemoteEligible = isRemotePublicationSyncEligibleProfile(user);
    emit(state.copyWith(loading: true, clearFeedback: true));

    final itemId = const Uuid().v4();
    String? persistedPhoto;
    String? pendingRemotePhoto;

    if (event.rawPhotoPath != null && event.rawPhotoPath!.isNotEmpty) {
      if (isRemoteEligible) {
        final validation = await _store.validatePhotoFile(event.rawPhotoPath!);
        if (!validation.isValid || validation.format == null) {
          emit(
            state.copyWith(
              loading: false,
              feedbackMessage:
                  validation.errorMessage ??
                  'La fotografía seleccionada no es válida.',
            ),
          );
          return;
        }
        persistedPhoto = await _store.persistPhotoFile(event.rawPhotoPath!);
        pendingRemotePhoto = generateCanonicalStoragePhotoPath(
          ownerId: user.id,
          publicationId: itemId,
          photoId: const Uuid().v4(),
          format: validation.format!,
        );
      } else {
        persistedPhoto = await _store.persistPhotoFile(event.rawPhotoPath!);
      }
    }

    final now = DateTime.now();
    final item = LostFoundItem(
      id: itemId,
      ownerId: user.id,
      ownerName: user.name,
      ownerEmail: user.email,
      kind: event.kind,
      name: event.name.trim(),
      description: event.description.trim(),
      category: event.category.trim(),
      location: event.location.trim(),
      eventDate: event.eventDate,
      createdAt: now,
      updatedAt: now,
      status: PublicationStatus.pending,
      localPhotoPath: persistedPhoto,
      pendingRemotePhotoPath: pendingRemotePhoto,
      syncStatus: PublicationSyncStatus.pending,
      localRevision: 1,
      baseServerRevision: 0,
    );
    await _store.save(item);
    if (isRemoteEligible) {
      await _store.enqueueSyncOutbox(
        entityId: item.id,
        ownerId: user.id,
        ownerAuthSource: user.authSource,
        operation: SyncOutboxOperation.upsert,
        payload: item.toSyncPayloadMap(),
        localRevision: item.localRevision,
        baseServerRevision: item.baseServerRevision,
      );
    }
    await _reloadAll(emit, feedback: 'Publicación registrada correctamente.');
    if (isRemoteEligible) {
      _triggerBackgroundSync(user, SyncTrigger.manual, emit: emit);
    }
  }

  Future<void> _onEditOwn(
    EditOwnPublication event,
    Emitter<LostFoundState> emit,
  ) async {
    final user = state.currentUser;
    if (user == null) return;
    final isRemoteEligible = isRemotePublicationSyncEligibleProfile(user);
    try {
      String? nextLocalPhoto = event.original.localPhotoPath;
      String? nextPendingRemote = event.original.pendingRemotePhotoPath;
      var clearLocalPhoto = false;
      var clearPendingRemote = false;
      var clearRemotePhotoIntent = false;

      if (event.removePhoto) {
        clearLocalPhoto = true;
        clearPendingRemote = true;
        nextLocalPhoto = null;
        nextPendingRemote = null;
        clearRemotePhotoIntent = event.original.remotePhotoPath != null;
      } else if (event.rawPhotoPath != null &&
          event.rawPhotoPath!.isNotEmpty &&
          event.rawPhotoPath != event.original.localPhotoPath) {
        if (isRemoteEligible) {
          final validation = await _store.validatePhotoFile(
            event.rawPhotoPath!,
          );
          if (!validation.isValid || validation.format == null) {
            emit(
              state.copyWith(
                feedbackMessage:
                    validation.errorMessage ??
                    'La fotografía seleccionada no es válida.',
              ),
            );
            return;
          }
          nextLocalPhoto = await _store.persistPhotoFile(event.rawPhotoPath!);
          nextPendingRemote = generateCanonicalStoragePhotoPath(
            ownerId: user.id,
            publicationId: event.original.id,
            photoId: const Uuid().v4(),
            format: validation.format!,
          );
        } else {
          nextLocalPhoto = await _store.persistPhotoFile(event.rawPhotoPath!);
        }
      }

      final updated = event.original.copyWith(
        name: event.name.trim(),
        description: event.description.trim(),
        category: event.category.trim(),
        location: event.location.trim(),
        eventDate: event.eventDate,
        localPhotoPath: nextLocalPhoto,
        clearPhotoPath: clearLocalPhoto,
        pendingRemotePhotoPath: nextPendingRemote,
        clearPendingRemotePhotoPath: clearPendingRemote,
      );
      await _store.updateOwnedPublication(
        updated: updated,
        actorUserId: user.id,
      );

      if (isRemoteEligible) {
        final saved = await _store.getPublicationById(event.original.id);
        if (saved != null) {
          final payload = saved.toSyncPayloadMap();
          if (clearRemotePhotoIntent) {
            payload['clear_remote_photo'] = true;
          }
          await _store.enqueueSyncOutbox(
            entityId: saved.id,
            ownerId: user.id,
            ownerAuthSource: user.authSource,
            operation: SyncOutboxOperation.upsert,
            payload: payload,
            localRevision: saved.localRevision,
            baseServerRevision: saved.baseServerRevision,
          );
        }
      }

      await _reloadAll(emit, feedback: 'Publicación actualizada.');
      if (isRemoteEligible) {
        _triggerBackgroundSync(user, SyncTrigger.manual, emit: emit);
      }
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
    final isRemoteEligible = isRemotePublicationSyncEligibleProfile(user);
    try {
      await _store.updateStatus(
        id: event.id,
        status: event.status,
        actorUserId: user.id,
      );
      if (isRemoteEligible) {
        final existingOutbox = await _store.getOutboxEntry(entityId: event.id);
        final saved = await _store.getPublicationById(event.id);
        if (saved != null) {
          final payload = saved.toSyncPayloadMap();
          if (existingOutbox?.decodedPayload['clear_remote_photo'] == true &&
              saved.remotePhotoPath != null &&
              saved.pendingRemotePhotoPath == null) {
            payload['clear_remote_photo'] = true;
          }
          await _store.enqueueSyncOutbox(
            entityId: saved.id,
            ownerId: user.id,
            ownerAuthSource: user.authSource,
            operation: SyncOutboxOperation.upsert,
            payload: payload,
            localRevision: saved.localRevision,
            baseServerRevision: saved.baseServerRevision,
          );
        }
      }
      await _reloadAll(
        emit,
        feedback: 'Estado cambiado a ${event.status.label}.',
      );
      if (isRemoteEligible) {
        _triggerBackgroundSync(user, SyncTrigger.manual, emit: emit);
      }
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
    final isRemoteEligible = isRemotePublicationSyncEligibleProfile(user);
    try {
      var enqueuedRemote = false;
      if (isRemoteEligible) {
        enqueuedRemote = await _store.deleteOwnedForRemoteSync(
          id: event.id,
          actorUserId: user.id,
          ownerAuthSource: user.authSource,
        );
      } else {
        await _store.deleteOwned(id: event.id, actorUserId: user.id);
      }
      await _reloadAll(emit, feedback: 'Publicación eliminada.');
      if (isRemoteEligible && enqueuedRemote) {
        _triggerBackgroundSync(user, SyncTrigger.manual, emit: emit);
      }
    } catch (e) {
      emit(state.copyWith(feedbackMessage: e.toString()));
    }
  }

  void _clearFlutterImageCache() {
    try {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    } catch (_) {}
  }

  Future<void> _syncPhotoCachesForSession(
    UserProfile? nextUser, {
    required bool forceClearDisk,
  }) async {
    _photoService.clearForSessionChange(nextUser?.id);
    final nextNorm = (nextUser == null || nextUser.id.trim().isEmpty)
        ? null
        : nextUser.id.trim().toLowerCase();
    final lastOwner = await _store.getPhotoCacheOwnerId();
    final shouldClearDisk =
        forceClearDisk || (lastOwner != null && lastOwner != nextNorm);
    if (shouldClearDisk) {
      await _photoService.clearDiskCache();
      await _store.pruneSyncedLocalPhotosForSessionChange();
      _clearFlutterImageCache();
    }
    if (nextNorm == null) {
      if (lastOwner != null) {
        await _store.clearPhotoCacheOwnerId();
      }
    } else if (lastOwner != nextNorm) {
      await _store.savePhotoCacheOwnerId(nextNorm);
    }
  }

  List<LostFoundItem> _visibleItemsForUser(
    List<LostFoundItem> items,
    UserProfile? activeUser,
  ) {
    final activeId = activeUser?.id.trim().toLowerCase();
    return items
        .where(
          (item) =>
              item.baseServerRevision > 0 ||
              isLocalDevProfileOrId(userId: item.ownerId) ||
              (activeId != null &&
                  item.ownerId.trim().toLowerCase() == activeId),
        )
        .toList(growable: false);
  }

  Future<Map<String, SyncOutboxEntry>> _loadOutboxForItems(
    List<LostFoundItem> items,
    UserProfile? activeUser,
  ) async {
    if (activeUser == null) {
      return const <String, SyncOutboxEntry>{};
    }
    final activeId = activeUser.id.trim().toLowerCase();
    final isRemoteEligibleUser = isRemotePublicationSyncEligibleProfile(
      activeUser,
    );
    final hasOwnRemoteEligibleItems = items.any(
      (i) =>
          i.ownerId.trim().toLowerCase() == activeId &&
          !isLocalDevProfileOrId(userId: i.ownerId) &&
          isValidUuid(i.id),
    );
    if (!isRemoteEligibleUser && !hasOwnRemoteEligibleItems) {
      return const <String, SyncOutboxEntry>{};
    }
    final ownerByPubId = <String, String>{
      for (final i in items) i.id: i.ownerId.trim().toLowerCase(),
    };
    final entries = await _store.listOutboxEntries();
    return <String, SyncOutboxEntry>{
      for (final entry in entries)
        if (entry.entityType == 'publication' &&
            (ownerByPubId[entry.entityId] ??
                    (entry.decodedPayload['owner_id'] as String?)
                        ?.trim()
                        .toLowerCase()) ==
                activeId)
          entry.entityId: entry,
    };
  }

  Future<void> _reloadAll(
    Emitter<LostFoundState> emit, {
    UserProfile? overrideUser,
    String? feedback,
    bool? isSyncing,
    DateTime? lastSyncedAt,
    String? syncErrorBanner,
    bool clearSyncErrorBanner = false,
  }) async {
    final activeUser = overrideUser ?? state.currentUser;
    final items = _visibleItemsForUser(await _store.list(), activeUser);
    final matches = await _store.syncMatchNotifications();
    final isRemoteEligibleUser = isRemotePublicationSyncEligibleProfile(
      activeUser,
    );
    final outboxMap = await _loadOutboxForItems(items, activeUser);
    final cleanupTasks = isRemoteEligibleUser
        ? (await _store.listStorageCleanupTasks())
              .where((t) => t.ownerId == activeUser!.id.trim().toLowerCase())
              .length
        : 0;
    final threads = activeUser == null
        ? const <DirectThread>[]
        : await _store.listThreadsForUser(activeUser.id);
    final notifications = activeUser == null
        ? const <AppNotificationEvent>[]
        : await _store.listNotificationsForUser(activeUser.id);

    emit(
      LostFoundState(
        loading: false,
        isSyncing: isSyncing ?? _syncInFlight,
        currentUser: overrideUser ?? state.currentUser,
        items: items,
        filter: state.filter,
        matches: matches,
        threads: threads,
        notifications: notifications,
        outboxByPublicationId: outboxMap,
        pendingCleanupCount: cleanupTasks,
        lastSyncedAt: lastSyncedAt ?? state.lastSyncedAt,
        syncErrorBanner: clearSyncErrorBanner
            ? null
            : (syncErrorBanner ?? state.syncErrorBanner),
        feedbackMessage: feedback,
        pendingNotificationRoute: state.pendingNotificationRoute,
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

class _LostFoundHomeState extends State<LostFoundHome>
    with WidgetsBindingObserver {
  int _tabIndex = 0;
  String? _dispatchedPendingRoute;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _consumePendingNotificationRouteIfReady();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      context.read<LostFoundBloc>().add(const AppLifecycleResumed());
    }
  }

  void _consumePendingNotificationRouteIfReady() {
    final bloc = context.read<LostFoundBloc>();
    final state = bloc.state;
    if (!state.canNavigatePendingRoute) return;
    final route = state.pendingNotificationRoute!;
    if (_dispatchedPendingRoute == route) return;
    _dispatchedPendingRoute = route;
    bloc.add(const NotificationRouteConsumed());
    context.push(route);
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
      listenWhen: (p, c) {
        final feedbackChanged =
            c.feedbackMessage != null && c.feedbackMessage != p.feedbackMessage;
        final routeCleared =
            p.pendingNotificationRoute != null &&
            c.pendingNotificationRoute == null;
        final routeBecameReady =
            c.canNavigatePendingRoute &&
            (!p.canNavigatePendingRoute ||
                c.pendingNotificationRoute != p.pendingNotificationRoute);
        return feedbackChanged || routeCleared || routeBecameReady;
      },
      listener: (context, state) {
        if (state.feedbackMessage != null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(state.feedbackMessage!)));
        }
        if (state.pendingNotificationRoute == null) {
          _dispatchedPendingRoute = null;
        }
        if (state.canNavigatePendingRoute) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _consumePendingNotificationRouteIfReady();
          });
        }
      },
      builder: (context, state) {
        final user = state.currentUser;
        return Scaffold(
          appBar: AppBar(
            title: const Text('Objetos Perdidos y Encontrados'),
            actions: [
              if (isRemotePublicationSyncEligibleProfile(user))
                IconButton(
                  onPressed: state.isSyncing
                      ? null
                      : () => context.read<LostFoundBloc>().add(
                          const SyncPublicationsRequested(),
                        ),
                  tooltip: state.isSyncing
                      ? 'Sincronizando publicaciones...'
                      : 'Sincronizar publicaciones',
                  icon: state.isSyncing
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.sync),
                ),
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
              if (isRemotePublicationSyncEligibleProfile(user) &&
                  (state.isSyncing ||
                      state.pendingSyncCount > 0 ||
                      state.conflictCount > 0 ||
                      state.reconcileRequiredCount > 0 ||
                      state.recoverableErrorCount > 0 ||
                      state.syncErrorBanner != null))
                _SyncGlobalBanner(state: state),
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
                    state: state,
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
                    final badge = widget.state.badgeFor(item);
                    final isBlockedForEdit =
                        badge == PublicationUiSyncBadge.reconcileRequired;
                    return Card(
                      child: ListTile(
                        leading:
                            (item.localPhotoPath != null ||
                                item.remotePhotoPath != null)
                            ? ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: _PublicationPhotoView(
                                  item: item,
                                  width: 52,
                                  height: 52,
                                  compact: true,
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
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '${item.kind.label} · ${item.category}\n'
                              '${item.location} · ${item.eventDate.toLocal().toString().substring(0, 10)} · Por ${item.ownerName}',
                            ),
                            if (badge != PublicationUiSyncBadge.localOnly)
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: _SyncStatusChip(badge: badge),
                              ),
                          ],
                        ),
                        onTap: () => context.push(
                          '/publication/${Uri.encodeComponent(item.id)}',
                        ),
                        trailing: isMine
                            ? IconButton(
                                icon: const Icon(Icons.edit_outlined),
                                tooltip: isBlockedForEdit
                                    ? 'Requiere reconciliación antes de editar'
                                    : 'Editar mi publicación',
                                onPressed: isBlockedForEdit
                                    ? null
                                    : () => widget.onEditItem(item),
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
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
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
              if (kDebugMode)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        final token = fcmDeviceToken;
                        final messenger = ScaffoldMessenger.of(context);
                        if (token == null || token.isEmpty) {
                          messenger.showSnackBar(
                            const SnackBar(
                              content: Text(
                                'El token FCM todavía no está disponible.',
                              ),
                            ),
                          );
                          return;
                        }
                        await Clipboard.setData(ClipboardData(text: token));
                        if (!context.mounted) return;
                        messenger.showSnackBar(
                          const SnackBar(
                            content: Text('Token FCM copiado al portapapeles.'),
                          ),
                        );
                      },
                      icon: const Icon(Icons.copy, size: 18),
                      label: const Text('Copiar token FCM (Debug)'),
                    ),
                  ),
                ),
            ],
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
    required this.state,
    required this.onSignInTap,
  });

  final UserProfile? user;
  final List<LostFoundItem> allItems;
  final LostFoundState state;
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
          ...myItems.map((item) {
            final badge = state.badgeFor(item);
            return Card(
              child: ListTile(
                title: Text('${item.name} (${item.status.label})'),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '${item.kind.label} · Publicado: ${item.createdAt.toString().substring(0, 10)}'
                      '${item.resolvedAt != null ? " · Resuelto: ${item.resolvedAt!.toString().substring(0, 10)}" : ""}',
                    ),
                    if (badge != PublicationUiSyncBadge.localOnly)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: _SyncStatusChip(badge: badge),
                      ),
                  ],
                ),
                onTap: () => context.push(
                  '/publication/${Uri.encodeComponent(item.id)}',
                ),
              ),
            );
          }),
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
        final badge = state.badgeFor(item);
        final outboxEntry = state.outboxByPublicationId[item.id];
        final isBlockedForReconcile =
            badge == PublicationUiSyncBadge.reconcileRequired;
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
                if (item.localPhotoPath != null || item.remotePhotoPath != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: _PublicationPhotoView(
                        item: item,
                        height: 220,
                        showStatusFeedback: true,
                      ),
                    ),
                  ),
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
                    if (badge != PublicationUiSyncBadge.localOnly)
                      _SyncStatusChip(badge: badge),
                  ],
                ),
                if (badge == PublicationUiSyncBadge.conflictPaused ||
                    badge == PublicationUiSyncBadge.reconcileRequired) ...[
                  const SizedBox(height: 12),
                  _ConflictResolutionCard(
                    item: item,
                    outboxEntry: outboxEntry,
                    badge: badge,
                  ),
                ] else if (badge ==
                    PublicationUiSyncBadge.recoverableError) ...[
                  const SizedBox(height: 12),
                  Card(
                    color: Theme.of(context).colorScheme.errorContainer,
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            friendlySyncErrorMessage(outboxEntry),
                            style: TextStyle(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onErrorContainer,
                            ),
                          ),
                          const SizedBox(height: 8),
                          FilledButton.tonalIcon(
                            onPressed: state.isSyncing
                                ? null
                                : () => context.read<LostFoundBloc>().add(
                                    RetryPublicationSyncRequested(item.id),
                                  ),
                            icon: const Icon(Icons.refresh),
                            label: const Text('Reintentar sincronización'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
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
                          onPressed: isBlockedForReconcile
                              ? null
                              : () => context.read<LostFoundBloc>().add(
                                  ChangePublicationStatus(
                                    item.id,
                                    PublicationStatus.recovered,
                                  ),
                                ),
                          icon: const Icon(Icons.check_circle_outline),
                          label: const Text('Marcar recuperado'),
                        ),
                        FilledButton.tonalIcon(
                          onPressed: isBlockedForReconcile
                              ? null
                              : () => context.read<LostFoundBloc>().add(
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
                        onPressed: isBlockedForReconcile
                            ? null
                            : () {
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
  late String? _photoPath = widget.existing?.localPhotoPath;
  bool _removePhoto = false;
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
      final picked = await ImagePicker().pickImage(source: source);
      if (picked != null && mounted) {
        final validation = await widget.bloc.store.validatePhotoFile(
          picked.path,
        );
        if (!mounted) return;
        if (!validation.isValid) {
          setState(
            () => _photoError =
                validation.errorMessage ??
                'Solo se permiten imágenes JPEG, PNG o WEBP de hasta 5 MB.',
          );
          return;
        }
        setState(() {
          _photoPath = picked.path;
          _removePhoto = false;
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
                isExpanded: true,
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
              if (_photoPath != null ||
                  (!_removePhoto && existing?.remotePhotoPath != null)) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        _photoPath != null
                            ? 'Fotografía validada (JPEG/PNG/WEBP <= 5 MB)'
                            : 'Fotografía actual vinculada en el servidor',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () => setState(() {
                        _photoPath = null;
                        _removePhoto = true;
                        _photoError = null;
                      }),
                      icon: const Icon(Icons.delete_outline, size: 18),
                      label: const Text('Quitar'),
                    ),
                  ],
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
                  removePhoto: _removePhoto,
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

class _SyncGlobalBanner extends StatelessWidget {
  const _SyncGlobalBanner({required this.state});
  final LostFoundState state;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hasUrgent =
        state.conflictCount > 0 || state.reconcileRequiredCount > 0;
    final bgColor = hasUrgent
        ? scheme.errorContainer
        : scheme.secondaryContainer;
    final fgColor = hasUrgent
        ? scheme.onErrorContainer
        : scheme.onSecondaryContainer;

    final String summaryText;
    if (state.isSyncing) {
      summaryText = 'Sincronizando publicaciones y fotografías...';
    } else if (state.reconcileRequiredCount > 0) {
      summaryText =
          '${state.reconcileRequiredCount} publicación(es) requieren reconciliación con el servidor.';
    } else if (state.conflictCount > 0) {
      summaryText =
          '${state.conflictCount} conflicto(s) pendiente(s) de resolución.';
    } else if (state.syncErrorBanner != null) {
      summaryText = state.syncErrorBanner!;
    } else if (state.pendingSyncCount > 0) {
      summaryText =
          '${state.pendingSyncCount} publicación(es) pendientes de sincronización.';
    } else {
      summaryText = 'Sincronización al día.';
    }

    return Container(
      width: double.infinity,
      color: bgColor,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          Icon(
            state.isSyncing
                ? Icons.sync
                : hasUrgent
                ? Icons.warning_amber_rounded
                : Icons.cloud_queue,
            size: 16,
            color: fgColor,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              summaryText,
              style: TextStyle(fontSize: 12, color: fgColor),
            ),
          ),
          if (!state.isSyncing)
            TextButton(
              onPressed: () => context.read<LostFoundBloc>().add(
                const SyncPublicationsRequested(),
              ),
              child: const Text('Sincronizar'),
            ),
        ],
      ),
    );
  }
}

class _SyncStatusChip extends StatelessWidget {
  const _SyncStatusChip({required this.badge});
  final PublicationUiSyncBadge badge;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (IconData icon, Color bg, Color fg) = switch (badge) {
      PublicationUiSyncBadge.pending => (
        Icons.schedule,
        scheme.secondaryContainer,
        scheme.onSecondaryContainer,
      ),
      PublicationUiSyncBadge.syncing => (
        Icons.sync,
        scheme.primaryContainer,
        scheme.onPrimaryContainer,
      ),
      PublicationUiSyncBadge.synced => (
        Icons.cloud_done_outlined,
        Colors.green.shade50,
        Colors.green.shade900,
      ),
      PublicationUiSyncBadge.recoverableError => (
        Icons.cloud_off,
        Colors.orange.shade50,
        Colors.orange.shade900,
      ),
      PublicationUiSyncBadge.conflictPaused => (
        Icons.merge_type,
        scheme.errorContainer,
        scheme.onErrorContainer,
      ),
      PublicationUiSyncBadge.reconcileRequired => (
        Icons.rule_folder_outlined,
        scheme.errorContainer,
        scheme.onErrorContainer,
      ),
      PublicationUiSyncBadge.localOnly => (
        Icons.smartphone,
        scheme.surfaceContainerHighest,
        scheme.onSurfaceVariant,
      ),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: fg),
          const SizedBox(width: 4),
          Text(
            badge.label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: fg,
            ),
          ),
        ],
      ),
    );
  }
}

class _PublicationPhotoView extends StatefulWidget {
  const _PublicationPhotoView({
    required this.item,
    this.width,
    this.height,
    this.compact = false,
    this.showStatusFeedback = false,
  });

  final LostFoundItem item;
  final double? width;
  final double? height;
  final bool compact;
  final bool showStatusFeedback;

  @override
  State<_PublicationPhotoView> createState() => _PublicationPhotoViewState();
}

class _PublicationPhotoViewState extends State<_PublicationPhotoView> {
  Future<ResolvedPhotoResult>? _future;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _PublicationPhotoView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.id != widget.item.id ||
        oldWidget.item.localPhotoPath != widget.item.localPhotoPath ||
        oldWidget.item.remotePhotoPath != widget.item.remotePhotoPath ||
        oldWidget.item.baseServerRevision != widget.item.baseServerRevision) {
      _load();
    }
  }

  void _load() {
    final photoService = context.read<LostFoundBloc>().photoService;
    _future = photoService.resolvePhoto(widget.item);
  }

  void _retry() {
    setState(() {
      _load();
    });
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<ResolvedPhotoResult>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return SizedBox(
            width: widget.width,
            height: widget.height ?? 140,
            child: const Center(
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          );
        }
        final res =
            snapshot.data ??
            const ResolvedPhotoResult(status: ResolvedPhotoStatus.none);
        if (res.hasRenderableFile && res.file != null) {
          return Image.file(
            res.file!,
            width: widget.width,
            height: widget.height,
            fit: BoxFit.cover,
            errorBuilder: (_, _, _) => _buildFallback(
              context,
              icon: Icons.broken_image_outlined,
              label: 'No se pudo mostrar la fotografía.',
              allowRetry: true,
            ),
          );
        }

        final (
          IconData icon,
          String label,
          bool allowRetry,
        ) = switch (res.status) {
          ResolvedPhotoStatus.offlineUnavailable => (
            Icons.cloud_off_outlined,
            res.message ?? 'Fotografía disponible al recuperar conexión.',
            true,
          ),
          ResolvedPhotoStatus.missingRemote => (
            Icons.image_not_supported_outlined,
            res.message ?? 'Fotografía no disponible en el servidor.',
            false,
          ),
          ResolvedPhotoStatus.forbidden => (
            Icons.lock_outline,
            res.message ?? 'Sin permiso para acceder a esta fotografía.',
            false,
          ),
          ResolvedPhotoStatus.error => (
            Icons.broken_image_outlined,
            res.message ?? 'Error al cargar la fotografía.',
            true,
          ),
          ResolvedPhotoStatus.none ||
          ResolvedPhotoStatus.localFile ||
          ResolvedPhotoStatus.cachedFile => (
            Icons.image_outlined,
            'Sin fotografía',
            false,
          ),
        };

        return _buildFallback(
          context,
          icon: icon,
          label: label,
          allowRetry: allowRetry,
        );
      },
    );
  }

  Widget _buildFallback(
    BuildContext context, {
    required IconData icon,
    required String label,
    required bool allowRetry,
  }) {
    final bg = Theme.of(context).colorScheme.surfaceContainerHighest;
    if (widget.compact) {
      return Container(
        width: widget.width ?? 52,
        height: widget.height ?? 52,
        color: bg,
        alignment: Alignment.center,
        child: Icon(icon, size: 22),
      );
    }
    return Container(
      width: widget.width ?? double.infinity,
      height: widget.height ?? 160,
      color: bg,
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 32),
          if (widget.showStatusFeedback) ...[
            const SizedBox(height: 8),
            Text(
              label,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (allowRetry) ...[
              const SizedBox(height: 6),
              TextButton.icon(
                onPressed: _retry,
                icon: const Icon(Icons.refresh, size: 16),
                label: const Text('Reintentar carga'),
              ),
            ],
          ],
        ],
      ),
    );
  }
}

class _ConflictResolutionCard extends StatefulWidget {
  const _ConflictResolutionCard({
    required this.item,
    required this.outboxEntry,
    required this.badge,
  });

  final LostFoundItem item;
  final SyncOutboxEntry? outboxEntry;
  final PublicationUiSyncBadge badge;

  @override
  State<_ConflictResolutionCard> createState() =>
      _ConflictResolutionCardState();
}

class _ConflictResolutionCardState extends State<_ConflictResolutionCard> {
  RemotePublicationRecord? _remotePreview;
  bool _loadedPreview = false;

  @override
  void initState() {
    super.initState();
    _loadRemotePreview();
  }

  Future<void> _loadRemotePreview() async {
    try {
      final remote = await context
          .read<LostFoundBloc>()
          .syncCoordinator
          .fetchRemotePublicationForResolution(widget.item.id);
      if (mounted) {
        setState(() {
          _remotePreview = remote;
          _loadedPreview = true;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _loadedPreview = true);
      }
    }
  }

  Future<void> _confirmAndDispatch(
    BuildContext context, {
    required String title,
    required String body,
    required ExpiredReconciliationStrategy strategy,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogCtx, true),
            child: const Text('Confirmar'),
          ),
        ],
      ),
    );
    if (confirmed == true && context.mounted) {
      context.read<LostFoundBloc>().add(
        ResolvePublicationConflictRequested(
          publicationId: widget.item.id,
          strategy: strategy,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final rawError = (widget.outboxEntry?.lastError ?? '').toLowerCase();
    final isKnownRemoteDeleted =
        (_remotePreview != null && _remotePreview!.isDeleted) ||
        rawError.contains('tombstone_terminal') ||
        rawError.contains('conflict_deleted') ||
        rawError.contains('eliminada remotamente');
    final isReconcile =
        widget.badge == PublicationUiSyncBadge.reconcileRequired;

    return Card(
      color: scheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.warning_amber_rounded,
                  color: scheme.onErrorContainer,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    isReconcile
                        ? 'Reconciliación obligatoria'
                        : 'Conflicto de sincronización',
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      color: scheme.onErrorContainer,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              friendlySyncErrorMessage(widget.outboxEntry),
              style: TextStyle(color: scheme.onErrorContainer),
            ),
            if (_loadedPreview && _remotePreview != null) ...[
              const SizedBox(height: 6),
              Text(
                _remotePreview!.isDeleted
                    ? 'Estado en servidor: Publicación eliminada (rev. ${_remotePreview!.serverRevision}).'
                    : 'Versión en servidor: "${_remotePreview!.name}" · ${_remotePreview!.status.label} (rev. ${_remotePreview!.serverRevision}).',
                style: TextStyle(
                  fontSize: 12,
                  color: scheme.onErrorContainer,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (isReconcile)
                  FilledButton.tonalIcon(
                    onPressed: () => context.read<LostFoundBloc>().add(
                      ResolvePublicationConflictRequested(
                        publicationId: widget.item.id,
                        strategy: ExpiredReconciliationStrategy.autoSafe,
                      ),
                    ),
                    icon: const Icon(Icons.sync_problem),
                    label: const Text('Verificar estado en el servidor'),
                  ),
                FilledButton.icon(
                  onPressed: () => _confirmAndDispatch(
                    context,
                    title: 'Adoptar versión del servidor',
                    body: 'Se aplicará el estado confirmado en el servidor y se descartarán los cambios locales pendientes en este dispositivo. ¿Deseas continuar?',
                    strategy: ExpiredReconciliationStrategy.adoptServerState,
                  ),
                  icon: const Icon(Icons.cloud_download_outlined),
                  label: const Text('Usar versión del servidor'),
                ),
                if (!isKnownRemoteDeleted)
                  OutlinedButton.icon(
                    onPressed: () => _confirmAndDispatch(
                      context,
                      title: 'Reenviar cambios locales',
                      body: 'Se enviarán tus cambios locales sobre la revisión actual del servidor. Si la publicación fue eliminada en el servidor, no podrá reactivarse.',
                      strategy: ExpiredReconciliationStrategy
                          .reissueLocalOnRemoteBase,
                    ),
                    icon: const Icon(Icons.cloud_upload_outlined),
                    label: const Text('Reenviar mis cambios locales'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
