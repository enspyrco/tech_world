import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:logging/logging.dart';
import 'package:realm_core/realm_core.dart';
import 'package:realm_firebase/realm_firebase.dart';
import 'package:tech_world/flame/maps/game_map.dart';
import 'package:tech_world/flame/maps/predefined_maps.dart';
import 'package:tech_world/rooms/room_data.dart';

final _log = Logger('RoomService');

/// The world-config key holding the Wizard's Tower map version.
const _mapVersionKey = 'mapVersion';

const _wizardsTowerName = "The Wizard's Tower";

/// Tech World's room operations, written through realm's [RoomConfigStore].
class RoomService {
  RoomService({required RoomConfigStore store, required WorldTypeId worldType})
      : _store = store,
        _worldType = worldType;

  /// A service over the Firestore `rooms` collection, or [collection] in tests.
  factory RoomService.firestore({
    CollectionReference<Map<String, Object?>>? collection,
  }) {
    final registry = WorldTypeRegistry();
    final techWorld = registry.register(
      'tech_world',
      // Tech World builds its own world; it never asks the registry for one.
      (_) => throw UnsupportedError(
          'Tech World rooms are not instantiated through the registry'),
    );
    return RoomService(
      store: FirestoreRoomConfigStore(
        worldTypeRegistry: registry,
        collection: collection,
      ),
      worldType: techWorld,
    );
  }

  final RoomConfigStore _store;
  final WorldTypeId _worldType;

  /// Creates a public room and returns it with its assigned ID.
  ///
  /// Public because the lobby lists only public rooms; realm's default is
  /// private.
  Future<RoomData> createRoom({
    required String name,
    required String ownerId,
    required String ownerDisplayName,
    required GameMap map,
  }) async {
    final room = await _store.createRoom(NewRoomSpec(
      displayName: name,
      worldType: _worldType,
      ownerId: UserId(ownerId),
      ownerDisplayName: ownerDisplayName,
      visibility: RoomVisibility.public,
      worldConfig: {RoomData.mapDataKey: RoomData.mapDataJson(map)},
    ));
    return RoomData.fromDescriptor(room);
  }

  /// Saves the map and the name together, in one write.
  Future<void> updateRoomMapAndName(
    String roomId,
    GameMap map,
    String name,
  ) =>
      _store.updateRoomMetadata(
        RoomId(roomId),
        RoomMetadataPatch(displayName: name),
        worldConfig: {RoomData.mapDataKey: RoomData.mapDataJson(map)},
      );

  /// Deletes a room. Only the owner should call this.
  Future<void> deleteRoom(String roomId) => _store.deleteRoom(RoomId(roomId));

  /// Every public room, sorted by name.
  Future<List<RoomData>> listPublicRooms() =>
      _list(minVisibility: RoomVisibility.public);

  /// Rooms owned by [userId], sorted by name.
  Future<List<RoomData>> listMyRooms(String userId) =>
      _list(ownedBy: UserId(userId));

  Future<List<RoomData>> _list({
    UserId? ownedBy,
    RoomVisibility? minVisibility,
  }) async {
    final rooms = await _store.listRooms(
      ownedBy: ownedBy,
      minVisibility: minVisibility,
    );
    return [for (final room in rooms) RoomData.fromDescriptor(room)]
      ..sort((a, b) => a.name.compareTo(b.name));
  }

  /// Grants [userId] edit rights on the room.
  Future<void> addEditor(String roomId, String userId) =>
      _store.addEditor(RoomId(roomId), UserId(userId));

  /// Revokes [userId]'s edit rights on the room.
  Future<void> removeEditor(String roomId, String userId) =>
      _store.removeEditor(RoomId(roomId), UserId(userId));

  /// Ensures the Wizard's Tower public room exists with current map data.
  ///
  /// The room stores the map version it was written with, so an unchanged
  /// layout costs no write. Bump [wizardsTowerVersion] in `predefined_maps.dart`
  /// whenever the tower layout changes.
  Future<void> seedWizardsTower({
    required String ownerId,
    required String ownerDisplayName,
  }) async {
    final rooms = await _store.listRooms(minVisibility: RoomVisibility.public);
    final tower = rooms
        .where((room) => room.displayName == _wizardsTowerName)
        .firstOrNull;
    final towerConfig = {
      RoomData.mapDataKey: RoomData.mapDataJson(wizardsTower),
      _mapVersionKey: wizardsTowerVersion,
    };

    if (tower == null) {
      _log.info('Seeding "$_wizardsTowerName" room');
      await _store.createRoom(NewRoomSpec(
        displayName: _wizardsTowerName,
        worldType: _worldType,
        ownerId: UserId(ownerId),
        ownerDisplayName: ownerDisplayName,
        visibility: RoomVisibility.public,
        worldConfig: towerConfig,
      ));
      return;
    }

    final storedVersion = switch (tower.worldConfig[_mapVersionKey]) {
      final String version => version,
      _ => null,
    };
    if (storedVersion == wizardsTowerVersion) return;
    _log.info("Updating Wizard's Tower: $storedVersion → $wizardsTowerVersion");
    await _store.updateRoomConfig(tower.id, towerConfig);
  }
}
