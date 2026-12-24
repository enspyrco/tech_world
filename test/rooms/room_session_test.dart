import 'dart:async';
import 'dart:math';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:tech_world/chat/chat_message_repository.dart';
import 'package:tech_world/chat/chat_service.dart';
import 'package:tech_world/events/dispatch.dart';
import 'package:tech_world/events/types.dart';
import 'package:tech_world/flame/maps/game_map.dart';
import 'package:tech_world/livekit/livekit_service.dart';
import 'package:tech_world/rooms/presence_service.dart';
import 'package:tech_world/rooms/room_data.dart';
import 'package:tech_world/rooms/room_session.dart';
import 'package:tech_world/timer/timer_service.dart';
import 'package:tech_world/utils/locator.dart';

class _FakeLiveKit extends Mock implements LiveKitService {}

class _MockLocalParticipant extends Mock implements LocalParticipant {}

/// A real [LiveKitService] whose only stand-in is the SDK participant, so the
/// real toggles decide what a device failure looks like to [RoomSession].
class _JoinedLiveKit extends LiveKitService {
  _JoinedLiveKit(this.localParticipant)
      : super(userId: 'user-1', displayName: 'User 1');

  @override
  final LocalParticipant localParticipant;

  final lost = StreamController<String?>.broadcast();

  @override
  Stream<String?> get connectionLost => lost.stream;

  @override
  Future<ConnectionResult> connect() async => ConnectionResult.connected;
}

/// Records presence lifecycle calls without touching Firestore — verifies that
/// [RoomSession] calls [PresenceService.enter]/[leave] at the right moments.
/// The Firestore behaviour itself is covered by `presence_service_test.dart`.
class _SpyPresence extends PresenceService {
  _SpyPresence({this.enterGate}) : super(firestore: FakeFirebaseFirestore());

  /// When set, `enter` does not complete until this completes — lets a test
  /// hold an enter() in flight and prove `leave` serializes after it.
  final Future<void>? enterGate;

  final List<String> enteredRooms = [];
  final List<String> enteredAvatars = [];
  final List<String> leftUsers = [];
  int heartbeats = 0;

  /// Ordered log of completed operations: `enter:<room>` / `leave:<user>`.
  final List<String> order = [];

  @override
  Future<void> enter({
    required String userId,
    required String displayName,
    required String avatarId,
    required String roomId,
  }) async {
    enteredRooms.add(roomId);
    enteredAvatars.add(avatarId);
    if (enterGate != null) await enterGate;
    order.add('enter:$roomId');
  }

  @override
  Future<void> leave(String userId) async {
    leftUsers.add(userId);
    order.add('leave:$userId');
  }

  @override
  Future<void> heartbeat(String userId) async => heartbeats++;
}

/// Stub the LiveKitService surface that ChatService and RoomSession touch
/// during construction. Returns the live-stream controllers so callers can
/// inject events post-setup.
({StreamController<String?> connectionLost,}) _stubLiveKit(_FakeLiveKit fake) {
  final lostCtrl = StreamController<String?>.broadcast();
  when(() => fake.connectionLost).thenAnswer((_) => lostCtrl.stream);
  when(() => fake.dataReceived).thenAnswer((_) => const Stream.empty());
  when(() => fake.roomTimerReceived).thenAnswer((_) => const Stream.empty());
  when(() => fake.participantJoined).thenAnswer((_) => const Stream.empty());
  when(() => fake.participantLeft).thenAnswer((_) => const Stream.empty());
  when(() => fake.remoteParticipants).thenReturn({});
  when(() => fake.userId).thenReturn('user-1');
  when(fake.dispose).thenAnswer((_) async {});
  when(() => fake.setCameraEnabled(any())).thenAnswer((_) async => true);
  when(() => fake.setMicrophoneEnabled(any())).thenAnswer((_) async => true);
  return (connectionLost: lostCtrl,);
}

const _testMap = GameMap(
  id: 'test_map',
  name: 'Test Map',
  barriers: [Point(1, 2)],
);

const _testRoom = RoomData(
  id: 'test-room',
  name: 'Test Room',
  ownerId: 'user-1',
  ownerDisplayName: 'User 1',
  mapData: _testMap,
);

/// Create a [RoomSession] with a fake Firestore-backed [ChatMessageRepository]
/// to avoid Firebase initialization in tests.
RoomSession _createSession({
  RoomData room = _testRoom,
  String userId = 'user-1',
  String displayName = 'User 1',
  void Function()? onStateChanged,
  Future<void> Function()? onReconnectWorld,
  void Function()? onRoomDeleted,
  LiveKitService? liveKitService,
  List<Duration>? reconnectDelays,
}) {
  return RoomSession.create(
    liveKitService: liveKitService,
    reconnectDelays: reconnectDelays,
    room: room,
    userId: userId,
    displayName: displayName,
    avatarId: 'npc11',
    onStateChanged: onStateChanged ?? () {},
    onReconnectWorld: onReconnectWorld ?? () async {},
    onRoomDeleted: onRoomDeleted ?? () {},
    chatMessageRepository:
        ChatMessageRepository(firestore: FakeFirebaseFirestore()),
    firestore: FakeFirebaseFirestore(),
  );
}

void main() {
  tearDown(() {
    Locator.remove<LiveKitService>();
    Locator.remove<ChatService>();
  });

  group('RoomSession.create', () {
    test('registers LiveKitService, ChatService, TimerService in Locator', () {
      final session = _createSession();

      expect(Locator.maybeLocate<LiveKitService>(), isNotNull);
      expect(Locator.maybeLocate<ChatService>(), isNotNull);
      expect(Locator.maybeLocate<TimerService>(), isNotNull);
      expect(
          session.liveKitService, same(Locator.maybeLocate<LiveKitService>()));
      expect(session.chatService, same(Locator.maybeLocate<ChatService>()));
      expect(session.timerService, same(Locator.maybeLocate<TimerService>()));

      session.chatService.dispose();
    });

    test('sets room, userId, displayName', () {
      final session = _createSession();

      expect(session.room.id, 'test-room');
      expect(session.userId, 'user-1');
      expect(session.displayName, 'User 1');

      session.chatService.dispose();
    });

    test('creates LiveKitService with correct roomName', () {
      final session = _createSession();

      expect(session.liveKitService.roomName, 'test-room');

      session.chatService.dispose();
    });

  });

  group('failureMessageFor', () {
    test('maps tokenAuthError to session-expired message', () {
      expect(
        RoomSession.failureMessageFor(ConnectionResult.tokenAuthError),
        contains('Session expired'),
      );
    });

    test('maps tokenNetworkError to connection message', () {
      expect(
        RoomSession.failureMessageFor(ConnectionResult.tokenNetworkError),
        contains('connection'),
      );
    });

    test('maps roomFailed to room-specific message', () {
      expect(
        RoomSession.failureMessageFor(ConnectionResult.roomFailed),
        contains('Room connection failed'),
      );
    });

    test('maps unknown result to generic message', () {
      expect(
        RoomSession.failureMessageFor(ConnectionResult.tokenUnknownError),
        contains('connection failed'),
      );
    });
  });

  group('oracleService', () {
    test('creates lazily on first access and returns same instance', () {
      final session = _createSession();

      final oracle1 = session.oracleService;
      final oracle2 = session.oracleService;
      expect(oracle1, same(oracle2));

      session.chatService.dispose();
    });
  });

  group('leave', () {
    test('removes all three services from Locator', () async {
      final session = _createSession();

      expect(Locator.maybeLocate<LiveKitService>(), isNotNull);
      expect(Locator.maybeLocate<ChatService>(), isNotNull);
      expect(Locator.maybeLocate<TimerService>(), isNotNull);

      await session.leave();

      expect(Locator.maybeLocate<LiveKitService>(), isNull);
      expect(Locator.maybeLocate<ChatService>(), isNull);
      expect(Locator.maybeLocate<TimerService>(), isNull);
    });
  });

  group('connectionFailed', () {
    test('starts as false with null message', () {
      final session = _createSession();

      expect(session.connectionFailed.value, isFalse);
      expect(session.connectionMessage.value, isNull);

      session.chatService.dispose();
    });
  });

  group('room deletion listener', () {
    test('fires onRoomDeleted when the room doc is deleted', () async {
      final firestore = FakeFirebaseFirestore();
      await firestore.collection('rooms').doc(_testRoom.id).set({
        'name': _testRoom.name,
        'ownerId': _testRoom.ownerId,
      });

      final liveKit = _FakeLiveKit();
      _stubLiveKit(liveKit);
      when(liveKit.connect)
          .thenAnswer((_) async => ConnectionResult.tokenAuthError);

      var deletedCount = 0;
      final session = RoomSession.create(
        room: _testRoom,
        userId: 'user-1',
        displayName: 'User 1',
        avatarId: 'npc11',
        onStateChanged: () {},
        onReconnectWorld: () async {},
        onRoomDeleted: () => deletedCount++,
        chatMessageRepository:
            ChatMessageRepository(firestore: FakeFirebaseFirestore()),
        liveKitService: liveKit,
        firestore: firestore,
      );

      await session.connect();
      // Listener subscribes synchronously; let the initial snapshot drain.
      await Future<void>.delayed(Duration.zero);
      expect(deletedCount, 0, reason: 'doc still exists');

      await firestore.collection('rooms').doc(_testRoom.id).delete();
      await Future<void>.delayed(Duration.zero);

      expect(deletedCount, 1);

      await session.leave();
    });
  });

  group('presence lifecycle', () {
    test('connect writes presence for the room; leave clears it', () async {
      final liveKit = _FakeLiveKit();
      _stubLiveKit(liveKit);
      when(liveKit.connect)
          .thenAnswer((_) async => ConnectionResult.connected);

      final spy = _SpyPresence();
      final session = RoomSession.create(
        room: _testRoom,
        userId: 'user-1',
        displayName: 'User 1',
        avatarId: 'npc12',
        onStateChanged: () {},
        onReconnectWorld: () async {},
        onRoomDeleted: () {},
        chatMessageRepository:
            ChatMessageRepository(firestore: FakeFirebaseFirestore()),
        liveKitService: liveKit,
        firestore: FakeFirebaseFirestore(),
        presenceService: spy,
      );

      await session.connect();
      expect(spy.enteredRooms, [_testRoom.id]);
      expect(spy.enteredAvatars, ['npc12'],
          reason: 'the chosen avatar rides the presence doc');
      expect(spy.leftUsers, isEmpty);

      await session.leave();
      expect(spy.leftUsers, ['user-1']);
    });

    test('leave awaits an in-flight enter so the delete is the last writer',
        () async {
      // Regression for the connect→leave race: a fire-and-forget enter() that
      // resolves AFTER leave()'s delete would resurrect a ghost doc. leave()
      // must serialize the delete after the pending enter.
      final liveKit = _FakeLiveKit();
      _stubLiveKit(liveKit);
      when(liveKit.connect)
          .thenAnswer((_) async => ConnectionResult.connected);

      final gate = Completer<void>();
      final spy = _SpyPresence(enterGate: gate.future);
      final session = RoomSession.create(
        room: _testRoom,
        userId: 'user-1',
        displayName: 'User 1',
        avatarId: 'npc12',
        onStateChanged: () {},
        onReconnectWorld: () async {},
        onRoomDeleted: () {},
        chatMessageRepository:
            ChatMessageRepository(firestore: FakeFirebaseFirestore()),
        liveKitService: liveKit,
        firestore: FakeFirebaseFirestore(),
        presenceService: spy,
      );

      await session.connect(); // enter() starts but blocks on the gate
      final leaveFuture = session.leave();

      // leave must NOT have deleted yet — the enter is still in flight.
      await Future<void>.delayed(Duration.zero);
      expect(spy.order, isEmpty, reason: 'leave is waiting on the pending enter');

      gate.complete(); // let enter() resolve
      await leaveFuture;

      expect(spy.order, ['enter:test-room', 'leave:user-1'],
          reason: 'delete must land after the enter write');
    });

    RoomSession heartbeatSession(_FakeLiveKit liveKit, _SpyPresence spy) =>
        RoomSession.create(
          room: _testRoom,
          userId: 'user-1',
          displayName: 'User 1',
          avatarId: 'npc12',
          onStateChanged: () {},
          onReconnectWorld: () async {},
          onRoomDeleted: () {},
          chatMessageRepository:
              ChatMessageRepository(firestore: FakeFirebaseFirestore()),
          liveKitService: liveKit,
          firestore: FakeFirebaseFirestore(),
          presenceService: spy,
          reconnectDelays: const [Duration.zero],
          heartbeatInterval: const Duration(milliseconds: 10),
        );

    test('heartbeats while connected and stops for good on leave', () async {
      final liveKit = _FakeLiveKit();
      _stubLiveKit(liveKit);
      when(liveKit.connect).thenAnswer((_) async => ConnectionResult.connected);
      final spy = _SpyPresence();
      final session = heartbeatSession(liveKit, spy);

      await session.connect();
      await Future<void>.delayed(const Duration(milliseconds: 55));
      expect(spy.heartbeats, greaterThanOrEqualTo(3));

      await session.leave();
      final atLeave = spy.heartbeats;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(spy.heartbeats, atLeave,
          reason: 'no heartbeat after leave — the doc must be allowed to die');
      expect(session.isHeartbeating, isFalse, reason: 'timer cancelled, not leaked');
    });

    test('connection loss stops the heartbeat; a successful reconnect restarts '
        'it', () async {
      final liveKit = _FakeLiveKit();
      final stubs = _stubLiveKit(liveKit);
      final reconnect = Completer<ConnectionResult>();
      var calls = 0;
      when(liveKit.connect).thenAnswer((_) {
        calls++;
        return calls == 1
            ? Future.value(ConnectionResult.connected)
            : reconnect.future;
      });
      final spy = _SpyPresence();
      final session = heartbeatSession(liveKit, spy);

      await session.connect();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(spy.heartbeats, greaterThan(0));

      stubs.connectionLost.add('peer-disconnected');
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final atLoss = spy.heartbeats;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(spy.heartbeats, atLoss,
          reason: 'disconnected is not present — no heartbeat while '
              'reconnecting');
      expect(session.isHeartbeating, isFalse);

      reconnect.complete(ConnectionResult.connected);
      await Future<void>.delayed(const Duration(milliseconds: 55));
      expect(spy.heartbeats, greaterThan(atLoss),
          reason: 'reconnect re-enters, which restarts the heartbeat');
      expect(session.isHeartbeating, isTrue);
      expect(spy.enteredRooms.length, 2, reason: 'connect + reconnect');

      await session.leave();
      await stubs.connectionLost.close();
    });

    test('a loss arriving mid-reconnect, after re-enter, stops the heartbeat',
        () async {
      final liveKit = _FakeLiveKit();
      final stubs = _stubLiveKit(liveKit);
      when(liveKit.connect).thenAnswer((_) async => ConnectionResult.connected);
      final spy = _SpyPresence();
      final session = heartbeatSession(liveKit, spy);
      await session.connect();

      // Hold the reconnect inside enableMedia, which runs after re-enter has
      // restarted the heartbeat and while the loop still counts as running.
      final mediaGate = Completer<bool>();
      when(() => liveKit.setCameraEnabled(any()))
          .thenAnswer((_) => mediaGate.future);

      stubs.connectionLost.add('first-drop');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(session.isHeartbeating, isTrue,
          reason: 'precondition: re-enter restarted the heartbeat');

      stubs.connectionLost.add('second-drop');
      await Future<void>.delayed(Duration.zero);
      mediaGate.complete(true);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(session.isHeartbeating, isFalse,
          reason: 'the second loss means not present, even mid-reconnect');

      await session.leave();
      await stubs.connectionLost.close();
    });

    test('a failed connect does not write presence', () async {
      final liveKit = _FakeLiveKit();
      _stubLiveKit(liveKit);
      when(liveKit.connect)
          .thenAnswer((_) async => ConnectionResult.tokenAuthError);

      final spy = _SpyPresence();
      final session = RoomSession.create(
        room: _testRoom,
        userId: 'user-1',
        displayName: 'User 1',
        avatarId: 'npc12',
        onStateChanged: () {},
        onReconnectWorld: () async {},
        onRoomDeleted: () {},
        chatMessageRepository:
            ChatMessageRepository(firestore: FakeFirebaseFirestore()),
        liveKitService: liveKit,
        firestore: FakeFirebaseFirestore(),
        presenceService: spy,
      );

      await session.connect();
      expect(spy.enteredRooms, isEmpty,
          reason: 'no presence on a failed connection');

      await session.leave();
    });
  });

  group('reconnection use-after-dispose guard', () {
    test('leave during reconnect delay does not mutate disposed services',
        () async {
      final liveKit = _FakeLiveKit();
      final stubs = _stubLiveKit(liveKit);
      final lostCtrl = stubs.connectionLost;
      var connectCalls = 0;
      when(liveKit.connect).thenAnswer((_) async {
        connectCalls++;
        return ConnectionResult.connected;
      });

      var reconnectWorldCalls = 0;
      final session = RoomSession.create(
        room: _testRoom,
        userId: 'user-1',
        displayName: 'User 1',
        avatarId: 'npc11',
        onStateChanged: () {},
        onReconnectWorld: () async => reconnectWorldCalls++,
        onRoomDeleted: () {},
        chatMessageRepository:
            ChatMessageRepository(firestore: FakeFirebaseFirestore()),
        liveKitService: liveKit,
        firestore: FakeFirebaseFirestore(),
      );

      await session.connect();
      expect(connectCalls, 1, reason: 'initial connect happened');

      // Fire connection loss; _handleConnectionLost begins its 2s delay.
      lostCtrl.add('peer-disconnected');
      await Future<void>.delayed(Duration.zero);

      // Leave during the delay — _disposed flips to true, services dispose.
      await session.leave();

      // Wait past the 2s reconnect delay, then verify the continuation
      // bailed out without touching disposed state.
      await Future<void>.delayed(const Duration(seconds: 3));

      expect(connectCalls, 1,
          reason: 'reconnection must not call connect() after leave()');
      expect(reconnectWorldCalls, 0,
          reason: 'onReconnectWorld must not run post-dispose');

      await lostCtrl.close();
    });
  });

  group('reconnection backoff', () {
    // Zero-duration delays for fast testing.
    const zeroDelays = [Duration.zero, Duration.zero, Duration.zero];

    test('retries up to 3 times then shows failure message', () async {
      final liveKit = _FakeLiveKit();
      final stubs = _stubLiveKit(liveKit);
      final lostCtrl = stubs.connectionLost;
      var connectCalls = 0;
      var initialConnectDone = false;
      when(liveKit.connect).thenAnswer((_) async {
        connectCalls++;
        // First call is the initial connect — succeed so the loss listener
        // is wired up. All subsequent calls (reconnection) fail.
        if (!initialConnectDone) {
          initialConnectDone = true;
          return ConnectionResult.connected;
        }
        return ConnectionResult.tokenNetworkError;
      });

      final session = RoomSession.create(
        room: _testRoom,
        userId: 'user-1',
        displayName: 'User 1',
        avatarId: 'npc11',
        onStateChanged: () {},
        onReconnectWorld: () async {},
        onRoomDeleted: () {},
        chatMessageRepository:
            ChatMessageRepository(firestore: FakeFirebaseFirestore()),
        liveKitService: liveKit,
        firestore: FakeFirebaseFirestore(),
        reconnectDelays: zeroDelays,
      );

      await session.connect();
      expect(connectCalls, 1, reason: 'initial connect');
      connectCalls = 0;

      // Fire connection loss and let the handler run to completion.
      lostCtrl.add('peer-disconnected');
      // Give async handler time to run all 3 zero-delay attempts.
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(connectCalls, 3, reason: 'should attempt 3 reconnections');
      expect(session.connectionFailed.value, isTrue);
      expect(session.connectionMessage.value, contains('connection lost'));

      await session.leave();
      await lostCtrl.close();
    });

    test('aborts immediately on tokenAuthError with session-expired message',
        () async {
      final liveKit = _FakeLiveKit();
      final stubs = _stubLiveKit(liveKit);
      final lostCtrl = stubs.connectionLost;
      var connectCalls = 0;
      var initialConnectDone = false;
      when(liveKit.connect).thenAnswer((_) async {
        connectCalls++;
        if (!initialConnectDone) {
          initialConnectDone = true;
          return ConnectionResult.connected;
        }
        return ConnectionResult.tokenAuthError;
      });

      final session = RoomSession.create(
        room: _testRoom,
        userId: 'user-1',
        displayName: 'User 1',
        avatarId: 'npc11',
        onStateChanged: () {},
        onReconnectWorld: () async {},
        onRoomDeleted: () {},
        chatMessageRepository:
            ChatMessageRepository(firestore: FakeFirebaseFirestore()),
        liveKitService: liveKit,
        firestore: FakeFirebaseFirestore(),
        reconnectDelays: zeroDelays,
      );

      await session.connect();
      connectCalls = 0;

      lostCtrl.add('auth-expired');
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(connectCalls, 1, reason: 'auth error should abort after 1 try');
      expect(session.connectionMessage.value, contains('Session expired'));

      await session.leave();
      await lostCtrl.close();
    });

    test('aborts immediately on tokenUnknownError (permanent, not retryable)',
        () async {
      final liveKit = _FakeLiveKit();
      final stubs = _stubLiveKit(liveKit);
      final lostCtrl = stubs.connectionLost;
      var connectCalls = 0;
      var initialConnectDone = false;
      when(liveKit.connect).thenAnswer((_) async {
        connectCalls++;
        if (!initialConnectDone) {
          initialConnectDone = true;
          return ConnectionResult.connected;
        }
        return ConnectionResult.tokenUnknownError;
      });

      final session = RoomSession.create(
        room: _testRoom,
        userId: 'user-1',
        displayName: 'User 1',
        avatarId: 'npc11',
        onStateChanged: () {},
        onReconnectWorld: () async {},
        onRoomDeleted: () {},
        chatMessageRepository:
            ChatMessageRepository(firestore: FakeFirebaseFirestore()),
        liveKitService: liveKit,
        firestore: FakeFirebaseFirestore(),
        reconnectDelays: zeroDelays,
      );

      await session.connect();
      connectCalls = 0;

      lostCtrl.add('permanent-error');
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(connectCalls, 1,
          reason: 'unknown/permanent error should abort after 1 try');

      await session.leave();
      await lostCtrl.close();
    });

    test('succeeds on second attempt and clears failure state', () async {
      final liveKit = _FakeLiveKit();
      final stubs = _stubLiveKit(liveKit);
      final lostCtrl = stubs.connectionLost;
      var connectCalls = 0;
      var initialConnectDone = false;
      var reconnectAttempts = 0;
      when(liveKit.connect).thenAnswer((_) async {
        connectCalls++;
        if (!initialConnectDone) {
          initialConnectDone = true;
          return ConnectionResult.connected;
        }
        reconnectAttempts++;
        // First reconnect attempt fails, second succeeds.
        if (reconnectAttempts == 1) return ConnectionResult.tokenNetworkError;
        return ConnectionResult.connected;
      });

      var reconnectWorldCalls = 0;
      final session = RoomSession.create(
        room: _testRoom,
        userId: 'user-1',
        displayName: 'User 1',
        avatarId: 'npc11',
        onStateChanged: () {},
        onReconnectWorld: () async => reconnectWorldCalls++,
        onRoomDeleted: () {},
        chatMessageRepository:
            ChatMessageRepository(firestore: FakeFirebaseFirestore()),
        liveKitService: liveKit,
        firestore: FakeFirebaseFirestore(),
        reconnectDelays: zeroDelays,
      );

      await session.connect();
      connectCalls = 0;

      lostCtrl.add('network-blip');
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(connectCalls, 2, reason: 'should try twice');
      expect(reconnectWorldCalls, 1);
      expect(session.connectionFailed.value, isFalse);
      expect(session.connectionMessage.value, isNull);

      await session.leave();
      await lostCtrl.close();
    });
  });

  group('enableMedia', () {
    late _MockLocalParticipant participant;
    late _JoinedLiveKit liveKit;
    late RoomSession session;
    late List<AppEvent> captured;
    late void Function(AppEvent) sink;

    setUp(() {
      participant = _MockLocalParticipant();
      when(() => participant.setCameraEnabled(any()))
          .thenAnswer((_) async => null);
      when(() => participant.setMicrophoneEnabled(any()))
          .thenAnswer((_) async => null);
      liveKit = _JoinedLiveKit(participant);
      session = _createSession(
        liveKitService: liveKit,
        reconnectDelays: const [Duration.zero],
      );
      captured = [];
      sink = captured.add;
      registerSink(sink);
    });
    tearDown(() async {
      unregisterSink(sink);
      await session.leave();
    });

    void cameraFails() => when(() => participant.setCameraEnabled(true))
        .thenAnswer((_) async => throw StateError('no camera'));
    void micFails() => when(() => participant.setMicrophoneEnabled(true))
        .thenAnswer((_) async => throw StateError('no mic'));
    List<(bool, bool)> mediaEvents() => [
          for (final e in captured.whereType<MediaEnabled>())
            (e.camera, e.microphone),
        ];

    test('both work: both on, recorded once', () async {
      expect(await session.enableMedia(), (camera: true, microphone: true));
      expect(liveKit.cameraEnabled.value, isTrue);
      expect(liveKit.micEnabled.value, isTrue);
      expect(mediaEvents(), [(true, true)]);
    });

    test('camera fails: the mic stays on and the failure is reported',
        () async {
      cameraFails();
      expect(await session.enableMedia(), (camera: false, microphone: true));
      expect(liveKit.cameraEnabled.value, isFalse);
      expect(liveKit.micEnabled.value, isTrue);
      verifyNever(() => participant.setMicrophoneEnabled(false));
      expect(mediaEvents(), [(false, true)]);
    });

    test('mic fails: the camera stays on and the failure is reported',
        () async {
      micFails();
      expect(await session.enableMedia(), (camera: true, microphone: false));
      expect(liveKit.cameraEnabled.value, isTrue);
      expect(liveKit.micEnabled.value, isFalse);
      verifyNever(() => participant.setCameraEnabled(false));
      expect(mediaEvents(), [(true, false)]);
    });

    test('both fail: nothing on, nothing recorded, no throw', () async {
      cameraFails();
      micFails();
      expect(await session.enableMedia(), (camera: false, microphone: false));
      expect(mediaEvents(), isEmpty);
    });

    test('camera fails during a reconnect: the banner still clears', () async {
      cameraFails();
      await session.connect();
      liveKit.lost.add('peer-disconnected');
      await pumpEventQueue();

      expect(mediaEvents(), [(false, true)]);
      expect(session.connectionFailed.value, isFalse);
      expect(session.connectionMessage.value, isNull);
    });
  });
}
