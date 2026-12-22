import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:realm_core/realm_core.dart';
import 'package:tech_world/flame/maps/game_map.dart';
import 'package:tech_world/rooms/room_data.dart';

void main() {
  group('RoomData', () {
    const testMap = GameMap(
      id: 'test_map',
      name: 'Test Map',
      barriers: [Point(1, 2), Point(3, 4)],
      spawnPoint: Point(10, 15),
      terminals: [Point(5, 5)],
    );

    test('canEdit returns true for owner', () {
      const room = RoomData(
        id: 'room-1',
        name: 'Test Room',
        ownerId: 'owner-uid',
        ownerDisplayName: 'Nick',
        mapData: testMap,
      );
      expect(room.canEdit('owner-uid'), isTrue);
    });

    test('canEdit returns true for editor', () {
      const room = RoomData(
        id: 'room-1',
        name: 'Test Room',
        ownerId: 'owner-uid',
        ownerDisplayName: 'Nick',
        editorIds: ['editor-1', 'editor-2'],
        mapData: testMap,
      );
      expect(room.canEdit('editor-1'), isTrue);
      expect(room.canEdit('editor-2'), isTrue);
    });

    test('canEdit returns false for non-owner non-editor', () {
      const room = RoomData(
        id: 'room-1',
        name: 'Test Room',
        ownerId: 'owner-uid',
        ownerDisplayName: 'Nick',
        editorIds: ['editor-1'],
        mapData: testMap,
      );
      expect(room.canEdit('random-user'), isFalse);
    });

    test('isOwner returns true for owner', () {
      const room = RoomData(
        id: 'room-1',
        name: 'Test Room',
        ownerId: 'owner-uid',
        ownerDisplayName: 'Nick',
        mapData: testMap,
      );
      expect(room.isOwner('owner-uid'), isTrue);
      expect(room.isOwner('someone-else'), isFalse);
    });

    test('copyWith preserves unchanged fields', () {
      const original = RoomData(
        id: 'room-1',
        name: 'Original',
        ownerId: 'owner-uid',
        ownerDisplayName: 'Nick',
        editorIds: ['editor-1'],
        isPublic: true,
        mapData: testMap,
      );

      final copy = original.copyWith(name: 'Updated');

      expect(copy.id, equals('room-1'));
      expect(copy.name, equals('Updated'));
      expect(copy.ownerId, equals('owner-uid'));
      expect(copy.editorIds, equals(['editor-1']));
      expect(copy.isPublic, isTrue);
    });

    test('mapDataJson leaves the id and name to the room', () {
      final json = RoomData.mapDataJson(testMap);

      expect(json.containsKey('id'), isFalse);
      expect(json.containsKey('name'), isFalse);
      expect(json['spawnPoint'], equals({'x': 10, 'y': 15}));
      expect(json['barriers'], hasLength(2));
    });

    RoomDescriptor descriptor(Map<String, Object?> worldConfig,
            {String? ownerDisplayName = 'Nick'}) =>
        RoomDescriptor(
          id: const RoomId('room-abc'),
          displayName: 'Test Room',
          worldType: WorldTypeRegistry().register('tech_world', (_) {
            throw UnimplementedError();
          }),
          visibility: RoomVisibility.private,
          ownerId: const UserId('owner-uid'),
          ownerDisplayName: ownerDisplayName,
          editorIds: const [UserId('editor-1')],
          worldConfig: worldConfig,
        );

    test('fromDescriptor reads every field and the map', () {
      final restored = RoomData.fromDescriptor(
          descriptor({RoomData.mapDataKey: RoomData.mapDataJson(testMap)}));

      expect(restored.id, equals('room-abc'));
      expect(restored.name, equals('Test Room'));
      expect(restored.ownerId, equals('owner-uid'));
      expect(restored.ownerDisplayName, equals('Nick'));
      expect(restored.editorIds, equals(['editor-1']));
      expect(restored.isPublic, isFalse);
      expect(restored.mapData.id, equals('room-abc'));
      expect(restored.mapData.name, equals('Test Room'));
      expect(restored.mapData.barriers, hasLength(2));
      expect(restored.mapData.spawnPoint, equals(const Point(10, 15)));
      expect(restored.mapData.terminals, hasLength(1));
    });

    test('fromDescriptor gives a missing owner name as empty', () {
      final restored = RoomData.fromDescriptor(descriptor(
          {RoomData.mapDataKey: RoomData.mapDataJson(testMap)},
          ownerDisplayName: null));
      expect(restored.ownerDisplayName, isEmpty);
    });

    test('fromDescriptor rejects a room with no map', () {
      expect(
          () => RoomData.fromDescriptor(descriptor({})), throwsFormatException);
      expect(
          () => RoomData.fromDescriptor(
              descriptor({RoomData.mapDataKey: 'not a map'})),
          throwsFormatException);
    });
  });
}
