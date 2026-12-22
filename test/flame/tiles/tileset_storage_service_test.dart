import 'dart:async';
import 'dart:typed_data';

import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:realm_core/realm_core.dart';
import 'package:realm_firebase/realm_firebase.dart';
import 'package:tech_world/flame/tiles/tileset_storage_service.dart';

class MockFirebaseStorage extends Mock implements FirebaseStorage {}

class MockReference extends Mock implements Reference {}

class _FakeUploadTask extends Fake implements UploadTask {
  @override
  Future<S> then<S>(FutureOr<S> Function(TaskSnapshot) onValue,
          {Function? onError}) =>
      Future<TaskSnapshot>.value(_FakeTaskSnapshot()).then(onValue);
}

class _FakeTaskSnapshot extends Fake implements TaskSnapshot {}

final _png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47]);

FirebaseException _firebaseError(String code) =>
    FirebaseException(plugin: 'firebase_storage', code: code);

void main() {
  late MockFirebaseStorage storage;
  late MockReference ref;
  late TilesetStorageService service;

  setUpAll(() {
    registerFallbackValue(SettableMetadata());
    registerFallbackValue(Uint8List(0));
  });

  // The real realm provider over a mocked Firebase SDK, so these tests cover
  // realm's not-found mapping as well as this service.
  setUp(() {
    storage = MockFirebaseStorage();
    ref = MockReference();
    service = TilesetStorageService(
      storage: FirebaseStorageProvider(storage: storage),
    );
  });

  group('uploadTilesetImage', () {
    test('writes PNG bytes to tilesets/{id}.png', () async {
      when(() => storage.ref('tilesets/custom_abc123.png')).thenReturn(ref);
      when(() => ref.putData(any(), any()))
          .thenAnswer((_) => _FakeUploadTask());

      await service.uploadTilesetImage(
        tilesetId: 'custom_abc123',
        imageBytes: _png,
      );

      expect(
        verify(() => ref.putData(_png, captureAny())).captured.single,
        isA<SettableMetadata>()
            .having((m) => m.contentType, 'contentType', 'image/png'),
      );
    });
  });

  group('downloadTilesetImage', () {
    test('returns the bytes at tilesets/{id}.png', () async {
      when(() => storage.ref('tilesets/custom_abc123.png')).thenReturn(ref);
      when(() => ref.getData()).thenAnswer((_) async => _png);

      expect(await service.downloadTilesetImage('custom_abc123'), _png);
    });

    test('returns null when the SDK reports object-not-found', () async {
      when(() => storage.ref('tilesets/missing.png')).thenReturn(ref);
      when(() => ref.getData()).thenThrow(_firebaseError('object-not-found'));

      expect(await service.downloadTilesetImage('missing'), isNull);
    });

    test('lets any other storage error through', () async {
      when(() => storage.ref('tilesets/error.png')).thenReturn(ref);
      when(() => ref.getData()).thenThrow(_firebaseError('unauthorized'));

      await expectLater(
        service.downloadTilesetImage('error'),
        throwsA(isA<FirebaseException>()
            .having((e) => e.code, 'code', 'unauthorized')),
      );
    });

    test('works with any StorageProvider', () async {
      final service = TilesetStorageService(storage: _MemoryStorage());

      expect(await service.downloadTilesetImage('absent'), isNull);
      await service.uploadTilesetImage(tilesetId: 'a', imageBytes: _png);
      expect(await service.downloadTilesetImage('a'), _png);
    });
  });
}

class _MemoryStorage implements StorageProvider {
  final _blobs = <String, Uint8List>{};

  @override
  Future<BlobRef> upload(Uint8List bytes,
      {required String path, String? contentType}) async {
    _blobs[path] = bytes;
    return BlobRef(backend: StorageBackendId.firebase, path: path);
  }

  @override
  BlobRef refAt(String path) =>
      BlobRef(backend: StorageBackendId.firebase, path: path);

  @override
  Future<Uint8List?> download(BlobRef ref) async => _blobs[ref.path];

  @override
  Future<Uri?> publicUrl(BlobRef ref) async => null;

  @override
  Future<void> delete(BlobRef ref) async => _blobs.remove(ref.path);
}
