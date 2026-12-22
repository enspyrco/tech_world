import 'dart:math';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tech_world/flame/maps/game_map.dart';
import 'package:tech_world/flame/maps/predefined_maps.dart';
import 'package:tech_world/rooms/room_data.dart';
import 'package:tech_world/rooms/room_service.dart';

void main() {
  group('RoomService', () {
    late FakeFirebaseFirestore fakeFirestore;
    late RoomService service;

    const testMap = GameMap(
      id: 'test_map',
      name: 'Test Map',
      barriers: [Point(1, 2), Point(3, 4)],
      spawnPoint: Point(10, 15),
      terminals: [Point(5, 5)],
    );

    setUp(() {
      fakeFirestore = FakeFirebaseFirestore();
      service = RoomService.firestore(
        collection: fakeFirestore.collection('rooms'),
      );
    });

    Future<RoomData?> fetch(String ownerId, String roomId) async =>
        (await service.listMyRooms(ownerId))
            .where((room) => room.id == roomId)
            .firstOrNull;

    Future<RoomData> create(String name, {String ownerId = 'user-1'}) =>
        service.createRoom(
          name: name,
          ownerId: ownerId,
          ownerDisplayName: 'Nick',
          map: testMap,
        );

    group('createRoom', () {
      test('creates a room and returns it with Firestore ID', () async {
        final room = await create('My Room', ownerId: 'user-123');

        expect(room.id, isNotEmpty);
        expect(room.name, equals('My Room'));
        expect(room.ownerId, equals('user-123'));
        expect(room.ownerDisplayName, equals('Nick'));
        expect(room.isPublic, isTrue);
        expect(room.mapData.barriers, hasLength(2));
      });

      test('writes the existing document shape plus a world type', () async {
        final room = await create('Persistent Room', ownerId: 'user-456');

        final data =
            (await fakeFirestore.collection('rooms').doc(room.id).get())
                .data()!;
        expect(data['name'], 'Persistent Room');
        expect(data['ownerId'], 'user-456');
        expect(data['ownerDisplayName'], 'Nick');
        expect(data['isPublic'], isTrue);
        expect(data['worldType'], 'tech_world');
        expect(data['mapData'], isA<Map<String, dynamic>>());
        expect((data['mapData'] as Map).containsKey('id'), isFalse);
      });

      test('a new room appears in the lobby listing', () async {
        final room = await create('Fresh Room');

        final listed = await service.listPublicRooms();
        expect(listed.map((r) => r.id), contains(room.id));
      });
    });

    test('reads a document written before the move (no worldType)', () async {
      final ref = await fakeFirestore.collection('rooms').add({
        'name': 'Old Room',
        'ownerId': 'user-1',
        'ownerDisplayName': 'Nick',
        'editorIds': ['user-2'],
        'isPublic': true,
        'mapData': RoomData.mapDataJson(testMap),
      });

      final room = (await service.listPublicRooms()).single;
      expect(room.id, ref.id);
      expect(room.name, 'Old Room');
      expect(room.editorIds, ['user-2']);
      expect(room.mapData.barriers, hasLength(2));
    });

    test('updateRoomMapAndName saves both', () async {
      final created = await create('Old Name');
      const updatedMap = GameMap(
        id: 'doesnt_matter',
        name: 'Ignored Name',
        barriers: [Point(10, 10)],
        spawnPoint: Point(20, 20),
      );

      await service.updateRoomMapAndName(created.id, updatedMap, 'New Name');

      final fetched = await fetch('user-1', created.id);
      expect(fetched!.name, 'New Name');
      expect(fetched.mapData.barriers, hasLength(1));
      expect(fetched.mapData.spawnPoint, const Point(20, 20));
    });

    test('deleteRoom deletes the room', () async {
      final created = await create('To Delete');

      await service.deleteRoom(created.id);

      expect(await fetch('user-1', created.id), isNull);
    });

    group('listPublicRooms', () {
      test('returns only public rooms', () async {
        await create('Public Room');
        await fakeFirestore.collection('rooms').add({
          'name': 'Private Room',
          'ownerId': 'user-2',
          'isPublic': false,
          'mapData': RoomData.mapDataJson(testMap),
        });

        final publicRooms = await service.listPublicRooms();
        expect(publicRooms.map((r) => r.name), ['Public Room']);
      });

      test('sorts by name', () async {
        await create('Charlie');
        await create('Alpha');
        await create('Bravo');

        final names = [for (final r in await service.listPublicRooms()) r.name];
        expect(names, ['Alpha', 'Bravo', 'Charlie']);
      });
    });

    test('listMyRooms returns only rooms owned by user', () async {
      await create('My Room', ownerId: 'user-1');
      await create('Someone Else Room', ownerId: 'user-2');

      final myRooms = await service.listMyRooms('user-1');
      expect(myRooms.map((r) => r.name), ['My Room']);
    });

    group('editor management', () {
      test('addEditor adds user to editor list', () async {
        final created = await create('Editor Test');

        await service.addEditor(created.id, 'user-editor');

        final fetched = await fetch('user-1', created.id);
        expect(fetched!.editorIds, contains('user-editor'));
      });

      test('removeEditor removes user from editor list', () async {
        final created = await create('Editor Test');

        await service.addEditor(created.id, 'user-editor');
        await service.removeEditor(created.id, 'user-editor');

        final fetched = await fetch('user-1', created.id);
        expect(fetched!.editorIds, isNot(contains('user-editor')));
      });
    });

    group('seedWizardsTower', () {
      Future<List<Map<String, dynamic>>> towers() async => [
            for (final doc
                in (await fakeFirestore.collection('rooms').get()).docs)
              if (doc.data()['name'] == "The Wizard's Tower") doc.data()
          ];

      test('creates the tower once, public, with its map version', () async {
        await service.seedWizardsTower(ownerId: 'u', ownerDisplayName: 'N');
        await service.seedWizardsTower(ownerId: 'u', ownerDisplayName: 'N');

        final docs = await towers();
        expect(docs, hasLength(1));
        expect(docs.single['isPublic'], isTrue);
        expect(docs.single['mapVersion'], wizardsTowerVersion);
      });

      test('rewrites the map when the stored version is stale', () async {
        await fakeFirestore.collection('rooms').add({
          'name': "The Wizard's Tower",
          'ownerId': 'u',
          'isPublic': true,
          'mapVersion': 'old',
          'mapData': RoomData.mapDataJson(testMap),
        });

        await service.seedWizardsTower(ownerId: 'u', ownerDisplayName: 'N');

        final docs = await towers();
        expect(docs, hasLength(1));
        expect(docs.single['mapVersion'], wizardsTowerVersion);
        expect(docs.single['mapData'], RoomData.mapDataJson(wizardsTower));
      });
    });
  });
}
