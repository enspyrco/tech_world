import 'package:realm_core/realm_core.dart';
import 'package:tech_world/flame/maps/game_map.dart';
import 'package:tech_world/flame/maps/tile_map_format.dart';

/// A room in Tech World — a persistent map with ownership and access control.
///
/// Read from and written through realm's [RoomConfigStore]: the engine owns the
/// name, owner, editors and visibility, and the map rides in the room's opaque
/// world config under [mapDataKey].
class RoomData {
  const RoomData({
    required this.id,
    required this.name,
    required this.ownerId,
    required this.ownerDisplayName,
    this.editorIds = const [],
    this.isPublic = true,
    required this.mapData,
  });

  /// Builds a room from realm's record of it.
  ///
  /// Throws [FormatException] if the world config holds no map.
  factory RoomData.fromDescriptor(RoomDescriptor room) {
    final mapJson = switch (room.worldConfig[mapDataKey]) {
      final Map<String, dynamic> json => json,
      final other => throw FormatException(
          'room ${room.id.value}: "$mapDataKey" must be a map, '
          'got ${other.runtimeType}'),
    };
    return RoomData(
      id: room.id.value,
      name: room.displayName,
      ownerId: room.ownerId.value,
      ownerDisplayName: room.ownerDisplayName ?? '',
      editorIds: [for (final editor in room.editorIds) editor.value],
      isPublic: room.visibility == RoomVisibility.public,
      // The map id and name are stored at the room level, not inside mapData.
      mapData: TileMapFormat.fromJson({
        ...mapJson,
        'id': room.id.value,
        'name': room.displayName,
      }),
    );
  }

  /// The world-config key the room's map is stored under.
  static const mapDataKey = 'mapData';

  /// [map] as stored in the world config: its id and name live on the room.
  static Map<String, dynamic> mapDataJson(GameMap map) =>
      TileMapFormat.toJson(map)
        ..remove('id')
        ..remove('name');

  /// Firestore document ID.
  final String id;

  /// Display name of the room.
  final String name;

  /// Firebase UID of the room creator. Has full control (delete, rename, etc).
  final String ownerId;

  /// Display name of the owner (denormalized for listing without extra lookups).
  final String ownerDisplayName;

  /// Firebase UIDs of invited editors who can modify the map.
  final List<String> editorIds;

  /// Whether this room is visible in the public room browser.
  final bool isPublic;

  /// The full map definition for this room.
  final GameMap mapData;

  /// Whether the given user can edit this room's map.
  bool canEdit(String userId) =>
      userId == ownerId || editorIds.contains(userId);

  /// Whether the given user is the owner.
  bool isOwner(String userId) => userId == ownerId;

  /// Create a copy with updated fields.
  RoomData copyWith({
    String? name,
    List<String>? editorIds,
    bool? isPublic,
    GameMap? mapData,
  }) {
    return RoomData(
      id: id,
      name: name ?? this.name,
      ownerId: ownerId,
      ownerDisplayName: ownerDisplayName,
      editorIds: editorIds ?? this.editorIds,
      isPublic: isPublic ?? this.isPublic,
      mapData: mapData ?? this.mapData,
    );
  }
}
