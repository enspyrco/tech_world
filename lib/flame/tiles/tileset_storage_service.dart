import 'dart:typed_data';

import 'package:realm_core/realm_core.dart';
import 'package:realm_firebase/realm_firebase.dart';

/// Uploads and fetches custom tileset images through realm's [StorageProvider].
///
/// Custom tilesets are stored at `tilesets/{id}.png`. Content-hash-based IDs
/// make re-uploads idempotent — uploading the same image twice is a no-op.
class TilesetStorageService {
  TilesetStorageService({StorageProvider? storage})
      : _storage = storage ?? FirebaseStorageProvider();

  final StorageProvider _storage;

  static String _path(String tilesetId) => 'tilesets/$tilesetId.png';

  /// Uploads a tileset image to `tilesets/{tilesetId}.png`.
  Future<void> uploadTilesetImage({
    required String tilesetId,
    required Uint8List imageBytes,
  }) =>
      _storage.upload(
        imageBytes,
        path: _path(tilesetId),
        contentType: 'image/png',
      );

  /// Returns the tileset's PNG bytes, or `null` if none is stored.
  ///
  /// Callers treat a missing tileset as blank tiles.
  Future<Uint8List?> downloadTilesetImage(String tilesetId) =>
      _storage.download(
        BlobRef(backend: StorageBackendId.firebase, path: _path(tilesetId)),
      );
}
