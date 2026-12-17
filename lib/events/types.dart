import 'package:tech_world/editor/challenge.dart';
import 'package:tech_world/events/pii_policy.dart';
import 'package:tech_world/prompt/prompt_challenge.dart';
import 'package:tech_world/spellbook/word_of_power.dart';

export 'package:tech_world/events/pii_policy.dart';

/// Return type for business functions that produce events alongside a result.
typedef WithEvents<T> = (T, List<AppEvent>);

/// Sealed wrapper for the union of code and prompt challenge identifiers.
///
/// Both [CodeChallengeId] and [PromptChallengeId] serialize to disjoint
/// wire names in the same Firestore `completedChallenges` array
/// (disjointness pinned by `code_challenge_id_test.dart`). The sealed
/// wrapper lets event consumers pattern-match on which kind they have
/// instead of stringly-comparing wire names.
///
/// Wire format unchanged — serialize via [wireName].
sealed class ChallengeRef {
  const ChallengeRef();
  String get wireName;

  /// Parse a wire-format challenge ID. Tries code first (23 entries) then
  /// prompt (18). Returns null for unknown wire values — caller decides
  /// whether to drop, log, or treat as a soft error.
  static ChallengeRef? parse(String wire) {
    final code = CodeChallengeId.parse(wire);
    if (code != null) return CodeRef(code);
    final prompt = PromptChallengeId.parse(wire);
    if (prompt != null) return PromptRef(prompt);
    return null;
  }
}

final class CodeRef extends ChallengeRef {
  const CodeRef(this.id);
  final CodeChallengeId id;
  @override
  String get wireName => id.wireName;
  @override
  bool operator ==(Object other) => other is CodeRef && other.id == id;
  @override
  int get hashCode => Object.hash('CodeRef', id);
  @override
  String toString() => 'CodeRef(${id.name})';
}

final class PromptRef extends ChallengeRef {
  const PromptRef(this.id);
  final PromptChallengeId id;
  @override
  String get wireName => id.wireName;
  @override
  bool operator ==(Object other) => other is PromptRef && other.id == id;
  @override
  int get hashCode => Object.hash('PromptRef', id);
  @override
  String toString() => 'PromptRef(${id.name})';
}

/// Base type for all application events — sealed for exhaustive matching
/// in sinks.
///
/// Events are past tense (facts about what happened), immutable, and carry
/// only the data needed for sinks to act. The dispatch system fans each
/// event to all registered sinks; sinks filter by type via pattern matching.
sealed class AppEvent {
  DateTime get timestamp;

  /// Serialize to JSON for JSONL file sinks. Each subclass contributes
  /// its own fields; the `type` and `timestamp` are always present.
  Map<String, dynamic> toJson();

  /// Classification of this event for sink-routing purposes — whether it
  /// carries personally-identifiable information (user identifiers,
  /// display names, raw transcripts, free-form user content, bot reply
  /// text, etc.).
  ///
  /// **Abstract on purpose.** There is no default — every subclass must
  /// declare its classification explicitly. A default-[PiiPolicy.none]
  /// getter would mean a new event subtype silently opts out of the gate;
  /// an abstract getter forces the author to think and the analyzer to
  /// fail the build if they don't. This is the type-system gate used
  /// by [registerRemoteSink] (see `lib/events/dispatch.dart`) to drop
  /// PII events before they reach any off-device sink (Crashlytics,
  /// analytics, telemetry).
  ///
  /// **Why an enum, not a bool.** Per `feedback_typed_primitives_at_boundary`:
  /// closed-set values should be named, not primitive. A bool is a
  /// 2-element closed set masquerading as a primitive. When a second
  /// axis lands (`redact`, `offDeviceAllowed`, retention-tier), a new
  /// [PiiPolicy] case becomes a one-line change here and a compile
  /// error at every exhaustive switch in the dispatch layer. The bool
  /// path would have touched every callsite.
  ///
  /// Be conservative: when in doubt, return [PiiPolicy.pii]. The cost
  /// of marking a non-PII event as PII is a missing remote-sink line;
  /// the cost of missing a PII event is a leak.
  ///
  /// Invariant: every subtype's classification is pinned by an
  /// exhaustive sealed-class switch in `test/events/pii_marker_test.dart`
  /// (dual control — compiler-enforced exhaustiveness AND value asserts).
  PiiPolicy get piiPolicy;
}

// ---------------------------------------------------------------------------
// Cast / spellbook events
// ---------------------------------------------------------------------------

/// A player earned a word of power by completing a prompt challenge.
final class WordLearned extends AppEvent {
  WordLearned({
    required this.wordId,
    required this.challengeId,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final WordId wordId;
  final PromptChallengeId challengeId;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'word_learned',
        'wordId': wordId.name,
        'challengeId': challengeId.wireName,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// A player completed a challenge (code or prompt).
final class ChallengeCompleted extends AppEvent {
  ChallengeCompleted({
    required this.challengeId,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  /// Typed challenge ID. Serializes to wire name (matches Firestore
  /// `completedChallenges` array) — the union of [CodeChallengeId] and
  /// [PromptChallengeId] is expressed via [ChallengeRef], not String.
  final ChallengeRef challengeId;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'challenge_completed',
        'challengeId': challengeId.wireName,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// Reason a door-cast failed.
enum CastFailureReason { noMatch, notLearned, wrongDoor }

/// A voice-cast at a door failed.
///
/// Note: [transcript] contains STT output of what the user spoke.
/// Marked [PiiPolicy.pii] — `registerRemoteSink` will drop this event
/// before it reaches any off-device sink.
final class SpellCastFailed extends AppEvent {
  SpellCastFailed({
    required this.reason,
    this.transcript,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final CastFailureReason reason;
  final String? transcript;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'spell_cast_failed',
        'reason': reason.name,
        if (transcript != null) 'transcript': transcript,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: raw STT transcript of what the user spoke.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

// ---------------------------------------------------------------------------
// Game world events
// ---------------------------------------------------------------------------

/// A door was unlocked (all required challenges satisfied).
final class DoorUnlocked extends AppEvent {
  DoorUnlocked({
    required this.doorX,
    required this.doorY,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final int doorX;
  final int doorY;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'door_unlocked',
        'doorX': doorX,
        'doorY': doorY,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// Player clicked to move to a destination.
final class PlayerMoved extends AppEvent {
  PlayerMoved({
    required this.destX,
    required this.destY,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final int destX;
  final int destY;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'player_moved',
        'destX': destX,
        'destY': destY,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// A remote participant moved — a peer, a bot, or Dreamfinder.
///
/// Separate from [PlayerMoved], which covers ONLY the local player: that event
/// is dispatched from `movePlayerToCell`, the local move-intent path, so a log
/// containing it is silent about everyone else in the room. Reading that silence
/// as "nobody moved" cost three days of suspicion aimed at innocent code
/// (claude-tasks#4302), and the remote motion was only recoverable afterwards by
/// inferring it from the `distance` field riding along on audio-gate telemetry.
///
/// Carries the playerId, so it is [PiiPolicy.pii] — matching every other event
/// here that names a participant. [PlayerMoved] is `none` precisely because it
/// names nobody.
///
/// Volume is the same order as [PlayerMoved]: remote positions arrive once per
/// published PATH, not per frame, so this is one event per peer move-intent.
final class RemotePlayerMoved extends AppEvent {
  RemotePlayerMoved({
    required this.playerId,
    required this.destX,
    required this.destY,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final String playerId;
  final int destX;
  final int destY;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'remote_player_moved',
        'playerId': playerId,
        'destX': destX,
        'destY': destY,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// Player opened a code or prompt terminal.
final class TerminalOpened extends AppEvent {
  TerminalOpened({
    required this.challengeId,
    required this.terminalX,
    required this.terminalY,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final ChallengeRef challengeId;
  final int terminalX;
  final int terminalY;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'terminal_opened',
        'challengeId': challengeId.wireName,
        'terminalX': terminalX,
        'terminalY': terminalY,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// Player closed the terminal editor.
final class TerminalClosed extends AppEvent {
  TerminalClosed({DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'terminal_closed',
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

// ---------------------------------------------------------------------------
// Room events
// ---------------------------------------------------------------------------

/// Player joined a room.
final class RoomJoined extends AppEvent {
  RoomJoined({
    required this.roomId,
    required this.roomName,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final String roomId;
  final String roomName;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'room_joined',
        'roomId': roomId,
        'roomName': roomName,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: room names are user-typed free text.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// Player left a room.
final class RoomLeft extends AppEvent {
  RoomLeft({this.roomId, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String? roomId;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'room_left',
        if (roomId != null) 'roomId': roomId,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

// ---------------------------------------------------------------------------
// Auth events
// ---------------------------------------------------------------------------

/// User signed in.
final class UserSignedIn extends AppEvent {
  UserSignedIn({
    required this.userId,
    required this.displayName,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final String userId;
  final String displayName;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'user_signed_in',
        'userId': userId,
        'displayName': displayName,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: user identifier + display name.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// User signed out.
final class UserSignedOut extends AppEvent {
  UserSignedOut({DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'user_signed_out',
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// User updated their profile (display name or picture).
final class ProfileUpdated extends AppEvent {
  ProfileUpdated({required this.displayName, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String displayName;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'profile_updated',
        'displayName': displayName,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: display name.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

// ---------------------------------------------------------------------------
// Map editor events
// ---------------------------------------------------------------------------

/// The kind of map edit operation performed.
enum MapEditAction {
  paintTile,
  paintWall,
  eraseWall,
  paintTerrain,
  eraseTerrain,
  paintTileRef,
  undo,
  redo,
}

/// Player edited the map via the CRDT editor.
final class MapEdited extends AppEvent {
  MapEdited({
    required this.action,
    required this.x,
    required this.y,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final MapEditAction action;
  final int x;
  final int y;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'map_edited',
        'action': action.name,
        'x': x,
        'y': y,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

// ---------------------------------------------------------------------------
// Multiplayer events
// ---------------------------------------------------------------------------

/// Another player entered proximity range.
final class PlayerEnteredProximity extends AppEvent {
  PlayerEnteredProximity({required this.playerId, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String playerId;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'player_entered_proximity',
        'playerId': playerId,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: player identifier.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// Another player left proximity range.
final class PlayerLeftProximity extends AppEvent {
  PlayerLeftProximity({required this.playerId, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String playerId;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'player_left_proximity',
        'playerId': playerId,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: player identifier.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// Two or more video bubbles were drawn as a single merged surface.
///
/// Emitted on TRANSITION only — when the merge group forms or its membership
/// changes — never per frame. The merge pass runs every frame; a per-frame
/// event would fill the log at frame rate and destroy the very instrument it
/// exists to provide.
///
/// Emitted at the point [MergedVideoBubbleComponent] is actually built, not
/// where the geometry says a merge is due. That distinction is the whole
/// value: a shader that failed to load degrades silently to "no merge
/// effect", so an event fired off geometry alone would report success for a
/// merge nobody can see.
final class BubblesMerged extends AppEvent {
  BubblesMerged({required this.participantIds, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  /// The participants drawn through the shared surface, in merge-group order.
  final List<String> participantIds;

  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'bubbles_merged',
        'participantIds': participantIds,
        'count': participantIds.length,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: participant identifiers.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// A merged bubble group broke apart; each bubble draws itself again.
final class BubblesUnmerged extends AppEvent {
  BubblesUnmerged({required this.participantIds, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  /// The participants that had been merged, so a reader can pair this with
  /// the [BubblesMerged] it closes without holding frame state.
  final List<String> participantIds;

  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'bubbles_unmerged',
        'participantIds': participantIds,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: participant identifiers.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// A bot joined the room.
final class BotJoined extends AppEvent {
  BotJoined({required this.identity, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String identity;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'bot_joined',
        'identity': identity,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// All bots left the room.
final class BotLeft extends AppEvent {
  BotLeft({DateTime? timestamp}) : timestamp = timestamp ?? DateTime.now();

  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'bot_left',
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// One or more players were named with `@mention` in group chat.
///
/// Dispatched by [ChatService] after it has parsed the structured `mentions`
/// UID list defensively from a chat payload. The world consumes this to bloom
/// the named avatars and draw the light arc from the mentioner.
///
/// Trust boundary: [mentionerUid] is the LiveKit transport-verified sender of
/// the chat message, NEVER the payload's self-reported `senderId`. The
/// [mentionedUids] are the structured list (display-only `@Name` text is not a
/// trust anchor). Marked [PiiPolicy.pii] — these are user identifiers, so the
/// remote-sink gate drops the event (consistent with [DmSent] / chat events).
final class PlayersMentioned extends AppEvent {
  PlayersMentioned({
    required this.mentionedUids,
    required this.mentionerUid,
    required this.messageId,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  /// UIDs of the named players (structured wire list, transport-independent).
  final List<String> mentionedUids;

  /// UID of the player who sent the mention — transport-verified `senderId`.
  final String mentionerUid;

  /// Stable ID of the originating chat message, so a `mention-ack` matches the
  /// right mention and concurrent mentions don't cross-cancel.
  final String messageId;

  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'players_mentioned',
        'mentionedUids': mentionedUids,
        'mentionerUid': mentionerUid,
        'messageId': messageId,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// Player toggled screen sharing.
final class ScreenShareToggled extends AppEvent {
  ScreenShareToggled({required this.started, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final bool started;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'screen_share_toggled',
        'started': started,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// Player selected an avatar.
final class AvatarSelected extends AppEvent {
  AvatarSelected({required this.avatarId, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String avatarId;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'avatar_selected',
        'avatarId': avatarId,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// Player entered the map editor.
final class MapEditorEntered extends AppEvent {
  MapEditorEntered({required this.mapId, required this.mapName, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String mapId;
  final String mapName;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'map_editor_entered',
        'mapId': mapId,
        'mapName': mapName,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: map names are user-typed free text.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// Player exited the map editor.
final class MapEditorExited extends AppEvent {
  MapEditorExited({required this.applied, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  /// Whether changes were applied (`true`) or discarded (`false`).
  final bool applied;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'map_editor_exited',
        'applied': applied,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// A room was created in Firestore.
final class RoomCreated extends AppEvent {
  RoomCreated({required this.roomId, required this.roomName, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String roomId;
  final String roomName;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'room_created',
        'roomId': roomId,
        'roomName': roomName,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: room names are user-typed free text.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// A room's map was saved to Firestore.
final class RoomMapSaved extends AppEvent {
  RoomMapSaved({required this.roomId, required this.roomName, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String roomId;
  final String roomName;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'room_map_saved',
        'roomId': roomId,
        'roomName': roomName,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: room names are user-typed free text.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// A room was deleted by its owner.
final class RoomDeleted extends AppEvent {
  RoomDeleted({required this.roomId, required this.roomName, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String roomId;
  final String roomName;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'room_deleted',
        'roomId': roomId,
        'roomName': roomName,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: room names are user-typed free text.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// Outcome of a code submission evaluation.
enum CodeSubmitResult {
  pass,
  fail,
  timeout;

  /// Parse a bot response string into a typed result. Case-insensitive
  /// at the boundary — the bot's exact casing has shifted historically.
  static CodeSubmitResult fromWire(String? wire) => switch (wire?.toLowerCase()) {
        'pass' => CodeSubmitResult.pass,
        'fail' => CodeSubmitResult.fail,
        _ => CodeSubmitResult.timeout,
      };
}

/// Player submitted code for a challenge.
///
/// [challengeId] is [CodeChallengeId] (not [ChallengeRef]) because code
/// submission is strictly a code-challenge concern — prompt challenges
/// fire [ChallengeCompleted] from `cast_effects`, never this event.
final class CodeSubmitted extends AppEvent {
  CodeSubmitted({
    required this.challengeId,
    required this.result,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final CodeChallengeId challengeId;
  final CodeSubmitResult result;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'code_submitted',
        'challengeId': challengeId.wireName,
        'result': result.name,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// LiveKit connected to a room.
final class LiveKitConnected extends AppEvent {
  LiveKitConnected({required this.roomName, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String roomName;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'livekit_connected',
        'roomName': roomName,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: room names are user-typed free text.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// LiveKit disconnected from a room.
final class LiveKitDisconnected extends AppEvent {
  LiveKitDisconnected({this.reason, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String? reason;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'livekit_disconnected',
        if (reason != null) 'reason': reason,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

// ---------------------------------------------------------------------------
// Chat events
// ---------------------------------------------------------------------------

/// The bot produced speech (TTS was invoked or should be invoked).
final class BotSpoke extends AppEvent {
  BotSpoke({
    required this.text,
    required this.context,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final String text;

  /// Where this speech originated: `group` for chat-response, `help` for
  /// help-response.
  final BotSpokeContext context;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'bot_spoke',
        'text': text,
        'context': context.name,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: free-form bot reply text (may quote or reference user input).
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// Player requested a hint from Clawd.
final class HelpRequested extends AppEvent {
  HelpRequested({required this.challengeId, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final ChallengeRef challengeId;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'help_requested',
        'challengeId': challengeId.wireName,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// The camera, the microphone or both came on at room entry.
final class MediaEnabled extends AppEvent {
  MediaEnabled({
    required this.camera,
    required this.microphone,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final bool camera;
  final bool microphone;

  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'media_enabled',
        'camera': camera,
        'microphone': microphone,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// Another player unlocked a door (received via LiveKit).
final class RemoteDoorUnlocked extends AppEvent {
  RemoteDoorUnlocked({
    required this.doorX,
    required this.doorY,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final int doorX;
  final int doorY;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'remote_door_unlocked',
        'doorX': doorX,
        'doorY': doorY,
        'timestamp': timestamp.toIso8601String(),
      };

  @override
  PiiPolicy get piiPolicy => PiiPolicy.none;
}

/// Player sent a group chat message.
final class GroupMessageSent extends AppEvent {
  GroupMessageSent({
    required this.messageId,
    this.challengeId,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final String messageId;

  /// Non-null when this message is a challenge submission.
  final ChallengeRef? challengeId;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'group_message_sent',
        'messageId': messageId,
        if (challengeId != null) 'challengeId': challengeId!.wireName,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: references a user-authored chat message (and the sender).
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// Player sent a DM to another player.
///
/// Note: [peerId] and [conversationId] are written to the local JSONL log.
/// Marked [PiiPolicy.pii] — `registerRemoteSink` will drop this event
/// before it reaches any off-device sink.
final class DmSent extends AppEvent {
  DmSent({
    required this.peerId,
    required this.conversationId,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final String peerId;
  final String conversationId;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'dm_sent',
        'peerId': peerId,
        'conversationId': conversationId,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: peer identifier and conversation identifier.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// Discriminator for [BotSpoke] origin.
enum BotSpokeContext { group, help }

// ---------------------------------------------------------------------------
// AV pipeline diagnostic events
// ---------------------------------------------------------------------------

/// How a video frame is being captured for a participant's bubble.
enum AvCaptureMethod {
  /// macOS FFI shared-memory capture via RTCVideoRenderer.
  ffi,

  /// Chrome MediaStreamTrackProcessor (fast, no DOM).
  directTrack,

  /// HTMLVideoElement fallback (all browsers).
  videoElement,

  /// Three.js iframe canvas capture (Dreamfinder avatar).
  canvasCapture,
}

/// The type of proximity bubble rendered for a participant.
enum AvBubbleType {
  /// Video feed bubble (VideoBubbleComponent).
  video,

  /// Avatar-initial placeholder (PlayerBubbleComponent).
  player,

  /// Bot character bubble (BotBubbleComponent).
  bot,

  /// Fallback for an unrecognised `PositionComponent` subclass — the
  /// switch arms in `BubbleManager` enumerate the three known bubble
  /// component types; anything else flows here. Previously [player] was
  /// reused as the catch-all, which made AV diagnostic snapshots
  /// (`AvPipelineSnapshot`, `AvBubbleCreated`) lie about what was on
  /// screen for unknown subclasses. Explicit modelling per
  /// `feedback_typed_primitives_at_boundary` — closed sets get named
  /// values, not silent reuse of an unrelated one.
  unknown,
}

/// Periodic per-participant pipeline state snapshot.
///
/// Dispatched every ~5 seconds by [BubbleManager] for each remote participant
/// (and the local player when they have a bubble). This is the single most
/// important diagnostic event — it tells you exactly where each participant
/// sits in the AV pipeline at a glance.
final class AvPipelineSnapshot extends AppEvent {
  AvPipelineSnapshot({
    required this.participant,
    required this.hasVideoTrack,
    required this.captureMethod,
    required this.captureRetryCount,
    required this.framesCaptured,
    required this.framesDropped,
    required this.bubbleType,
    required this.audioEnabled,
    required this.distance,
    required this.isLocal,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final String participant;
  final bool hasVideoTrack;

  /// Null when capture not yet initialized.
  final AvCaptureMethod? captureMethod;
  final int captureRetryCount;
  final int framesCaptured;
  final int framesDropped;

  /// Null when no bubble exists for this participant.
  final AvBubbleType? bubbleType;
  final bool audioEnabled;

  /// Chebyshev grid distance, or -1 if unknown.
  final int distance;
  final bool isLocal;

  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'av_pipeline_snapshot',
        'participant': participant,
        'hasVideoTrack': hasVideoTrack,
        if (captureMethod != null) 'captureMethod': captureMethod!.name,
        'captureRetryCount': captureRetryCount,
        'framesCaptured': framesCaptured,
        'framesDropped': framesDropped,
        if (bubbleType != null) 'bubbleType': bubbleType!.name,
        'audioEnabled': audioEnabled,
        'distance': distance,
        'isLocal': isLocal,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: participant identity.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// A video track was subscribed from LiveKit for a participant.
final class AvTrackSubscribed extends AppEvent {
  AvTrackSubscribed({required this.participant, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String participant;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'av_track_subscribed',
        'participant': participant,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: participant identity.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// A video track was unsubscribed (lost) for a participant.
final class AvTrackUnsubscribed extends AppEvent {
  AvTrackUnsubscribed({required this.participant, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String participant;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'av_track_unsubscribed',
        'participant': participant,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: participant identity.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// Video frame capture was successfully initialized for a participant.
final class AvCaptureInitialized extends AppEvent {
  AvCaptureInitialized({
    required this.participant,
    required this.method,
    required this.retryCount,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final String participant;
  final AvCaptureMethod method;
  final int retryCount;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'av_capture_initialized',
        'participant': participant,
        'method': method.name,
        'retryCount': retryCount,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: participant identity.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// Video frame capture exhausted all retries for a participant.
final class AvCaptureInitFailed extends AppEvent {
  AvCaptureInitFailed({
    required this.participant,
    required this.maxRetries,
    this.lastError,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final String participant;
  final int maxRetries;
  final String? lastError;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'av_capture_init_failed',
        'participant': participant,
        'maxRetries': maxRetries,
        if (lastError != null) 'lastError': lastError,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: participant identity.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// A proximity bubble was created for a participant.
final class AvBubbleCreated extends AppEvent {
  AvBubbleCreated({
    required this.participant,
    required this.bubbleType,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final String participant;
  final AvBubbleType bubbleType;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'av_bubble_created',
        'participant': participant,
        'bubbleType': bubbleType.name,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: participant identity.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// A proximity bubble was removed for a participant.
final class AvBubbleRemoved extends AppEvent {
  AvBubbleRemoved({required this.participant, DateTime? timestamp})
      : timestamp = timestamp ?? DateTime.now();

  final String participant;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'av_bubble_removed',
        'participant': participant,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: participant identity.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// Audio gating changed for a participant (proximity crossed audio threshold).
final class AvAudioGateChanged extends AppEvent {
  AvAudioGateChanged({
    required this.participant,
    required this.enabled,
    required this.distance,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final String participant;
  final bool enabled;
  final int distance;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'av_audio_gate_changed',
        'participant': participant,
        'enabled': enabled,
        'distance': distance,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: participant identity.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// A video frame failed to decode.
final class AvFrameDecodeError extends AppEvent {
  AvFrameDecodeError({
    required this.participant,
    required this.error,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final String participant;
  final String error;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'av_frame_decode_error',
        'participant': participant,
        'error': error,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: participant identity. Platform exception messages from WebRTC
  /// can contain SDP fragments or stream IDs. Conservative per CLAUDE.md:
  /// "when in doubt, mark pii."
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

/// Speaker detection state changed for a participant.
final class AvSpeakingChanged extends AppEvent {
  AvSpeakingChanged({
    required this.participant,
    required this.speaking,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final String participant;
  final bool speaking;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'av_speaking_changed',
        'participant': participant,
        'speaking': speaking,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: participant identity.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}

// ---------------------------------------------------------------------------
// Log bridge events
// ---------------------------------------------------------------------------

/// Severity levels for log records routed through the event system.
///
/// **Invariant:** `AppLogRecord` is, by construction, an info-or-above
/// record. FINE-level records are dropped at the
/// `Logger.root.onRecord` → `AppLogRecord` bridge
/// (`lib/events/logger_bridge.dart`) BEFORE construction, because
/// FINE-level call sites carry PII (raw STT transcripts, oracle
/// replies). There is no `LogSeverity.fine` value — the type system
/// enforces that no persistent sink can ever receive a fine-level
/// log record. See PR #436 (cage-match origin), PR #459 (containsPii bool
/// gate), PR #461 (bridge-level filter).
enum LogSeverity {
  /// [Level.INFO] — normal operational messages.
  info,

  /// [Level.WARNING] — recoverable problems.
  warning,

  /// [Level.SEVERE] and above — errors that need attention.
  severe;
}

/// A log record from the `logging` package, routed through the event
/// system so it reaches all registered sinks (JSONL file, Crashlytics,
/// console).
///
/// This bridges the existing `_log.info/warning/severe` calls to the
/// event-sink pipeline without requiring every log site to be rewritten.
final class AppLogRecord extends AppEvent {
  AppLogRecord({
    required this.loggerName,
    required this.severity,
    required this.message,
    this.error,
    this.stackTrace,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  final String loggerName;
  final LogSeverity severity;
  final String message;
  final String? error;
  final String? stackTrace;
  @override
  final DateTime timestamp;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'log',
        'logger': loggerName,
        'severity': severity.name,
        'message': message,
        if (error != null) 'error': error,
        if (stackTrace != null) 'stackTrace': stackTrace,
        'timestamp': timestamp.toIso8601String(),
      };

  /// PII: free-form log message may contain transcripts, oracle replies,
  /// user names, or anything else a `_log.*` call passes in. Mark all log
  /// records as PII conservatively — remote sinks must scrub or route
  /// through Crashlytics' own redaction layer, not the JSONL pipeline.
  @override
  PiiPolicy get piiPolicy => PiiPolicy.pii;
}
