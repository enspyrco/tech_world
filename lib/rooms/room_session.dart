import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';
import 'package:realm_core/realm_core.dart' show BearerCredential, LiveKitTokenEndpoint;
import 'package:tech_world/chat/chat_message_repository.dart';
import 'package:tech_world/chat/chat_service.dart';
import 'package:tech_world/config/realm_token_config.dart';
import 'package:tech_world/livekit/livekit_service.dart';
import 'package:tech_world/livekit/realm_token_source.dart';
import 'package:tech_world/rooms/presence_service.dart';
import 'package:tech_world/rooms/room_data.dart';
import 'package:tech_world/services/dreamfinder_client.dart';
import 'package:tech_world/events/dispatch.dart';
import 'package:tech_world/events/types.dart';
import 'package:tech_world/spellbook/oracle_service.dart';
import 'package:tech_world/timer/timer_service.dart';
import 'package:tech_world/utils/locator.dart';

final _log = Logger('RoomSession');

/// Encapsulates the lifecycle of a room session: service creation, LiveKit
/// connection, reconnection on failure, and teardown.
///
/// Replaces the 10+ nullable fields and 3 lifecycle methods that previously
/// lived in `_MyAppState`. Owned as a single `RoomSession? _session` field.
///
/// Usage:
/// ```dart
/// _session = RoomSession.create(room: room, userId: userId, ...);
/// final result = await _session!.connect();
/// if (result == ConnectionResult.connected) { ... }
/// // Later:
/// await _session?.leave();
/// _session = null;
/// ```
class RoomSession {
  RoomSession._({
    required this.liveKitService,
    required this.chatService,
    required this.chatMessageRepository,
    required this.timerService,
    required this.room,
    required this.userId,
    required this.displayName,
    required this.avatarId,
    required FirebaseFirestore firestore,
    required PresenceService presenceService,
    required void Function() onStateChanged,
    required Future<void> Function() onReconnectWorld,
    required void Function() onRoomDeleted,
    List<Duration>? reconnectDelays,
    Duration? heartbeatInterval,
    RealmTokenSource? realmTokenSource,
  })  : _firestore = firestore,
        _realmTokenSource = realmTokenSource,
        _presenceService = presenceService,
        _onStateChanged = onStateChanged,
        _onReconnectWorld = onReconnectWorld,
        _onRoomDeleted = onRoomDeleted,
        _reconnectDelays = reconnectDelays ?? _defaultReconnectDelays,
        _heartbeatInterval =
            heartbeatInterval ?? PresenceService.heartbeatInterval;

  // --- Final fields (set at construction) ---

  final LiveKitService liveKitService;
  final ChatService chatService;
  final ChatMessageRepository chatMessageRepository;

  /// Controller for the shared room countdown timer (publish/subscribe +
  /// countdown + alarm). Registered in the [Locator] for the UI to drive.
  final TimerService timerService;
  final RoomData room;
  final String userId;
  final String displayName;

  /// The user's chosen avatar id, denormalized into the presence document so
  /// the room browser can render occupant avatars without a profile lookup.
  final String avatarId;
  final FirebaseFirestore _firestore;

  /// The realm-backed LiveKit token source, or `null` for a test-injected
  /// [LiveKitService]. Owned here: disposed in [leave] (closes its mint HTTP
  /// client and, since it built one, the Firebase auth provider).
  final RealmTokenSource? _realmTokenSource;

  /// Writes/clears this user's presence in the shared-world `/presence`
  /// collection across the connection lifecycle.
  final PresenceService _presenceService;

  // --- Callbacks ---

  /// Triggers `setState` in the owning widget so the UI rebuilds.
  final void Function() _onStateChanged;

  /// Re-wires TechWorld's LiveKit subscriptions after a successful reconnect.
  /// Called with `await` so the game world is ready before media re-enables.
  final Future<void> Function() _onReconnectWorld;

  /// Fires when the Firestore room document goes from existing to
  /// non-existing — i.e. the host deleted the room while the user is in it.
  /// The owning widget is expected to surface a notice and call its leave
  /// flow; [leave] will cancel this subscription.
  final void Function() _onRoomDeleted;

  // --- Connection state (observable by UI) ---

  /// Whether the LiveKit connection has failed or been lost.
  final connectionFailed = ValueNotifier<bool>(false);

  /// Human-readable connection failure/reconnection message, or null.
  final connectionMessage = ValueNotifier<String?>(null);

  // --- Internal state ---

  bool _isReconnecting = false;
  StreamSubscription<String?>? _connectionLostSub;

  /// Refreshes presence while connected. Running ⇔ this session counts as
  /// present: started by every [_enterPresence], stopped on connection loss and
  /// on [leave]. A stopped heartbeat lets the doc go stale, so readers hide it.
  Timer? _heartbeat;
  final Duration _heartbeatInterval;
  StreamSubscription<DocumentSnapshot>? _roomDeletionSub;
  OracleService? _oracleService;

  /// Set by [leave]; read after every `await` in [_handleConnectionLost] so
  /// a delayed reconnection that races with the user leaving the room can't
  /// mutate disposed services or notifiers.
  bool _disposed = false;

  /// Lazily-created oracle service for bot-mediated generation (voice cast,
  /// spell combos). Cached for the session so the request-sequence counter
  /// (`_seq`) disambiguates microsecond collisions across rebuilds.
  OracleService get oracleService =>
      _oracleService ??= OracleService(liveKit: liveKitService);

  // ---------------------------------------------------------------------------
  // Factory
  // ---------------------------------------------------------------------------

  /// Create services for a room and register them in the [Locator].
  ///
  /// Does not connect to LiveKit — call [connect] next. This separation lets
  /// callers interleave wire-state tracking between creation and connection
  /// (the overlay join path).
  static RoomSession create({
    required RoomData room,
    required String userId,
    required String displayName,
    required String avatarId,
    required void Function() onStateChanged,
    required Future<void> Function() onReconnectWorld,
    required void Function() onRoomDeleted,
    @visibleForTesting ChatMessageRepository? chatMessageRepository,
    @visibleForTesting LiveKitService? liveKitService,
    @visibleForTesting FirebaseFirestore? firestore,
    @visibleForTesting PresenceService? presenceService,
    @visibleForTesting List<Duration>? reconnectDelays,
    @visibleForTesting Duration? heartbeatInterval,
  }) {
    // Build the realm-backed token path for the production LiveKitService: the
    // strangler-fig cutover from the (now deleted) retrieveLiveKitToken CF. A
    // test-injected [liveKitService] brings its own token seam, so skip it.
    // The source builds its Firebase auth provider lazily at first fetch, so
    // this stays Firebase-free at construction (tests build create() without
    // Firebase.initializeApp).
    RealmTokenSource? realmTokenSource;
    final LiveKitService liveKit;
    if (liveKitService != null) {
      liveKit = liveKitService;
    } else {
      realmTokenSource = RealmTokenSource.firebase(
        exchangeEndpoint: realmExchangeEndpoint,
        endpoint: LiveKitTokenEndpoint(
          url: realmLiveKitTokenEndpoint,
          authStrategy: const BearerCredential(),
        ),
        roomName: room.id,
      );
      liveKit = LiveKitService(
        userId: userId,
        displayName: displayName,
        roomName: room.id,
        tokenSource: realmTokenSource.fetch,
      );
    }
    final chatRepo = chatMessageRepository ?? ChatMessageRepository();
    final chat = ChatService(
      liveKitService: liveKit,
      repository: chatRepo,
      dreamfinderClient: DreamfinderClient(
        baseUrl: 'https://dreamfinder.imagineering.cc',
        apiKey: const String.fromEnvironment('DREAMFINDER_API_KEY'),
      ),
    );
    final timer = TimerService(liveKitService: liveKit);

    Locator.add<LiveKitService>(liveKit);
    Locator.add<ChatService>(chat);
    Locator.add<TimerService>(timer);

    final fs = firestore ?? FirebaseFirestore.instance;

    return RoomSession._(
      liveKitService: liveKit,
      chatService: chat,
      chatMessageRepository: chatRepo,
      timerService: timer,
      room: room,
      userId: userId,
      displayName: displayName,
      avatarId: avatarId,
      firestore: fs,
      presenceService: presenceService ?? PresenceService(firestore: fs),
      onStateChanged: onStateChanged,
      onReconnectWorld: onReconnectWorld,
      onRoomDeleted: onRoomDeleted,
      reconnectDelays: reconnectDelays,
      heartbeatInterval: heartbeatInterval,
      realmTokenSource: realmTokenSource,
    );
  }

  // ---------------------------------------------------------------------------
  // Connection
  // ---------------------------------------------------------------------------

  /// Connect to LiveKit and start listening for connection loss.
  ///
  /// On failure, sets [connectionFailed] and [connectionMessage] so the UI
  /// can show a banner. Returns the [ConnectionResult] so callers can act on
  /// it (e.g. skip camera/mic setup on failure).
  Future<ConnectionResult> connect() async {
    _listenForRoomDeletion();
    final result = await liveKitService.connect();
    _log.info('LiveKit connection result for room ${room.id}: $result');

    if (result == ConnectionResult.connected) {
      _listenForConnectionLoss();
      _enterPresence();
    } else if (result == ConnectionResult.alreadyConnected) {
      _enterPresence();
    } else {
      connectionFailed.value = true;
      connectionMessage.value = failureMessageFor(result);
    }
    return result;
  }

  /// The TAIL of the serialized presence-write chain. Every [_enterPresence]
  /// chains onto this, and [leave] awaits it before deleting — so the delete is
  /// the last writer even across MULTIPLE overlapping enters (e.g. an initial
  /// connect write still in flight when a reconnect fires a second one). A
  /// single-slot "latest future" would let an earlier enter land after the
  /// delete and resurrect a ghost; the chain closes that window.
  Future<void>? _pendingEnter;

  /// Announce this user's presence in the room. Best-effort: a presence-write
  /// failure must never break the connection flow, so errors are logged and
  /// swallowed. The write STARTS synchronously (in flight immediately), and the
  /// tail accumulates every in-flight write via `Future.wait` so [leave] awaits
  /// ALL of them before deleting — even multiple overlapping enters (connect +
  /// reconnect) — guaranteeing the delete is the last writer.
  void _enterPresence() {
    if (_disposed) return;
    final enterFuture = _presenceService
        .enter(
          userId: userId,
          displayName: displayName,
          avatarId: avatarId,
          roomId: room.id,
        )
        .catchError((Object e) =>
            _log.warning('Failed to write presence for room ${room.id}: $e'));
    final prior = _pendingEnter;
    _pendingEnter =
        prior == null ? enterFuture : Future.wait([prior, enterFuture]);
    _startHeartbeat();
  }

  /// (Re)start the presence heartbeat. Idempotent — an enter on reconnect
  /// replaces the timer rather than stacking a second one.
  void _startHeartbeat() {
    if (_disposed) return;
    _heartbeat?.cancel();
    _heartbeat = Timer.periodic(_heartbeatInterval, (_) {
      if (_disposed) return;
      // Best-effort, like enter. heartbeat() is an `update`, so a tick racing
      // leave()'s delete fails instead of resurrecting the doc.
      _presenceService.heartbeat(userId).catchError((Object e) =>
          _log.fine('Presence heartbeat failed for room ${room.id}: $e'));
    });
  }

  void _stopHeartbeat() {
    _heartbeat?.cancel();
    _heartbeat = null;
  }

  /// Whether the presence heartbeat timer is live. Exposed so tests can see a
  /// leaked timer, which the `_disposed` guard would otherwise make silent.
  @visibleForTesting
  bool get isHeartbeating => _heartbeat?.isActive ?? false;

  /// Listen to the Firestore room document; fire [_onRoomDeleted] when the
  /// document disappears (host deleted the room while the user is inside).
  void _listenForRoomDeletion() {
    _roomDeletionSub?.cancel();
    _roomDeletionSub = _firestore
        .collection('rooms')
        .doc(room.id)
        .snapshots()
        .listen((snapshot) {
      if (!snapshot.exists) {
        _log.info('Room ${room.id} was deleted');
        _onRoomDeleted();
      }
    });
  }

  /// Enable camera AND microphone on room entry.
  ///
  /// Join-unmuted, reversing the previous Zoom-style join-muted default at
  /// Nick's request (2026-08-30). The world is meant to be a place you walk
  /// into and talk in; making speech opt-in each time taxed the thing the room
  /// is FOR, and proximity already scopes who hears you.
  ///
  /// The original rationale is preserved because it names a real hazard, not a
  /// hypothetical one: several co-located devices with live mics and speakers
  /// in one room is an audio-feedback loop. That risk is now carried by the
  /// operator of a co-located demo, who mutes via the toolbar toggle
  /// (`_MicMuteButton`, main.dart), rather than by every remote player every
  /// time they enter.
  Future<void> enableMedia() async {
    // Settle BOTH tracks independently rather than `Future.wait`ing on the
    // raw futures.
    //
    // `Future.wait` rejects on the FIRST error without cancelling its
    // sibling. Under the old join-muted default that was near-cosmetic: a
    // camera failure propagated while the microphone had never been asked to
    // turn on. Join-unmuted changes the failure mode into a privacy one — the
    // mic can publish successfully, the camera can fail, and the throw then
    // skips the `MediaEnabled` dispatch and surfaces to the caller as
    // "Camera/mic setup failed" (main.dart Wire C) while the user is live on
    // mic and has been told the opposite.
    final outcomes = await Future.wait([
      _settle('camera on', liveKitService.setCameraEnabled(true)),
      _settle('microphone on', liveKitService.setMicrophoneEnabled(true)),
    ]);
    final cameraOn = outcomes[0];
    final micOn = outcomes[1];

    if (cameraOn && micOn) {
      dispatch([MediaEnabled()]);
      return;
    }

    // PARTIAL FAILURE — FAIL CLOSED: roll the surviving track back off.
    //
    // An earlier revision of this fix only made the ERROR MESSAGE honest and
    // left the successful track publishing. That fixed the reporting half and
    // left the behaviour half in place: with join-unmuted, a camera failure
    // plus a microphone success meant the caller logged "Camera/mic setup
    // failed" (main.dart Wire C) while a live mic broadcast to the room. The
    // user is told setup failed; the correct meaning of that sentence is that
    // nothing is publishing.
    //
    // Media the user has been told is off must not be on. Rollback is
    // best-effort — if it also fails there is nothing further this layer can
    // do — so its outcome is named in the error rather than swallowed.
    final rolledBack = <String>[];
    final rollbackFailed = <String>[];
    if (cameraOn) {
      (await _settle('camera rollback', liveKitService.setCameraEnabled(false)))
          ? rolledBack.add('camera')
          : rollbackFailed.add('camera');
    }
    if (micOn) {
      (await _settle('microphone rollback', liveKitService.setMicrophoneEnabled(false)))
          ? rolledBack.add('microphone')
          : rollbackFailed.add('microphone');
    }

    // No MediaEnabled dispatch on this path: nothing is (intentionally) live,
    // so recording "media enabled" would put a false statement in the log.
    throw StateError(
      'enableMedia failed: camera=${cameraOn ? 'ok' : 'FAILED'}, '
      'microphone=${micOn ? 'ok' : 'FAILED'}'
      '${rolledBack.isEmpty ? '' : '; rolled back ${rolledBack.join(" + ")}'}'
      '${rollbackFailed.isEmpty ? '' : '; ROLLBACK FAILED for '
          '${rollbackFailed.join(" + ")} — may still be publishing'}',
    );
  }

  /// Run [op] and report whether it landed, never rethrowing.
  ///
  /// Exists so one track's failure cannot mask the other's success — see
  /// [enableMedia].
  ///
  /// [what] names the leg so the CAUSE survives the collapse to a boolean. The
  /// `StateError` this feeds says WHICH leg failed and cannot say why: a
  /// permission denial, a device already in use and a disposed-room error are
  /// one `false` by the time it is thrown. Join-unmuted has never yet failed in
  /// a logged room, so the first real failure is the one that will most need
  /// the reason, and it only exists here.
  static Future<bool> _settle(String what, Future<void> op) => op.then(
        (_) => true,
        onError: (Object e, StackTrace st) {
          _log.warning('$what failed', e, st);
          return false;
        },
      );

  // ---------------------------------------------------------------------------
  // Reconnection
  // ---------------------------------------------------------------------------

  void _listenForConnectionLoss() {
    _connectionLostSub?.cancel();
    _connectionLostSub =
        liveKitService.connectionLost.listen(_handleConnectionLost);
  }

  // Backoff schedule: 2s, 4s, 8s. Loop bound derived from list length.
  static const _defaultReconnectDelays = [
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
  ];

  final List<Duration> _reconnectDelays;

  Future<void> _handleConnectionLost(String? reason) async {
    _log.warning('LiveKit connection lost: $reason');
    if (_isReconnecting || _disposed) return;
    _isReconnecting = true;
    // Disconnected is not present: let the doc go stale. A successful
    // reconnect re-enters, which restarts the heartbeat.
    _stopHeartbeat();

    // Show failure banner and reset bot status.
    connectionFailed.value = true;
    chatService.markBotAbsent();

    // TechWorld's own connectionLost listener calls disconnectFromLiveKit(),
    // which clears its subscriptions and nulls its service reference. That
    // enables re-initialization when connectToLiveKit() is called again.

    try {
      final maxAttempts = _reconnectDelays.length;
      for (int attempt = 0; attempt < maxAttempts; attempt++) {
        final delay = _reconnectDelays[attempt];
        _log.info('Reconnect attempt ${attempt + 1}/$maxAttempts '
            'in ${delay.inSeconds}s');
        connectionMessage.value = 'Connection lost — reconnecting '
            '(${attempt + 1}/$maxAttempts)…';
        _onStateChanged();

        await Future.delayed(delay);
        // Bail if the user left during the delay — services and notifiers
        // are disposed and any further work would be use-after-free.
        if (_disposed) return;

        final result = await liveKitService.connect();
        if (_disposed) return;
        _log.info('Reconnection attempt ${attempt + 1} result: $result');

        if (result == ConnectionResult.connected) {
          await _onReconnectWorld();
          if (_disposed) return;
          _listenForConnectionLoss();
          // Re-announce presence: the prior doc may have been reaped (or never
          // written if the first connect failed).
          _enterPresence();
          await enableMedia();
          if (_disposed) return;

          connectionFailed.value = false;
          connectionMessage.value = null;
          _log.info('Reconnected successfully on attempt ${attempt + 1}');
          _onStateChanged();
          return;
        }

        // Non-retryable results stop reconnection immediately: tokenAuthError
        // (needs re-sign-in) and tokenUnknownError (permanent 4xx / malformed
        // response — won't succeed unchanged). Only tokenNetworkError is
        // genuinely transient, so only it keeps walking the backoff schedule.
        // This makes RealmTokenSource's classification real end-to-end rather
        // than mapping 4xx→unknown and then retrying it anyway.
        if (result == ConnectionResult.tokenAuthError ||
            result == ConnectionResult.tokenUnknownError) {
          _log.warning('Non-retryable token result ($result) — aborting reconnection');
          connectionMessage.value = failureMessageFor(result);
          _onStateChanged();
          return;
        }

        // Network errors may be transient — keep retrying.
      }

      // All attempts exhausted.
      connectionMessage.value =
          'Video & chat unavailable — connection lost';
      _onStateChanged();
    } finally {
      _isReconnecting = false;
    }
  }

  // ---------------------------------------------------------------------------
  // Error messages
  // ---------------------------------------------------------------------------

  /// Map a [ConnectionResult] to a human-readable failure message.
  static String failureMessageFor(ConnectionResult result) => switch (result) {
        ConnectionResult.tokenAuthError =>
          'Session expired — please sign in again',
        ConnectionResult.tokenNetworkError =>
          'Could not reach server — check your connection',
        ConnectionResult.roomFailed =>
          'Room connection failed — try again later',
        _ => 'Video & chat unavailable — connection failed',
      };

  // ---------------------------------------------------------------------------
  // Teardown
  // ---------------------------------------------------------------------------

  /// Leave the room — dispose services in dependency order.
  ///
  /// Disposal order: cancel reconnection listener, then consumers before
  /// producers (ChatService → TimerService → LiveKitService).
  Future<void> leave() async {
    _disposed = true;
    _stopHeartbeat();

    // Serialize the delete AFTER any in-flight enter() so a fast connect→leave
    // can't let the write land after the delete (which would resurrect a ghost).
    // The enter future already swallows its own errors via catchError.
    final pendingEnter = _pendingEnter;
    if (pendingEnter != null) {
      await pendingEnter;
    }

    // Clear presence so the user vanishes from the foyer promptly.
    // Best-effort — a delete failure must not block teardown.
    await _presenceService
        .leave(userId)
        .catchError((Object e) => _log.warning('Failed to clear presence: $e'));

    _roomDeletionSub?.cancel();
    _roomDeletionSub = null;
    _connectionLostSub?.cancel();
    _connectionLostSub = null;
    _isReconnecting = false;

    chatService.dispose();
    timerService.dispose();
    await liveKitService.dispose();
    // Close the token-path resources (HTTP client + lazily-built Firebase auth
    // provider). No-op when a test injected the LiveKitService (null then).
    _realmTokenSource?.dispose();
    _oracleService = null;

    connectionFailed.dispose();
    connectionMessage.dispose();

    Locator.remove<LiveKitService>();
    Locator.remove<ChatService>();
    Locator.remove<TimerService>();
  }
}
