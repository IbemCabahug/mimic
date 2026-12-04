// lib/vault/export/vault_exporter.dart

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:sqflite/sqflite.dart';
import '../services/vault_backup_status.dart';
import '../util/storage_space.dart';
import 'mimic_v2_format.dart';


/// Handles exporting and sharing the entire Mimic Vault as a single
/// `.mimic` binary backup file.
///
/// File format (v2):
/// ```
/// [4 bytes]     ASCII magic: M M I C
/// [1 byte]      Version: 0x02
/// [8 bytes]     Unix-millisecond timestamp, big-endian int64
/// [4 bytes]     Metadata-length N, big-endian uint32
/// [N bytes]     JSON metadata (UTF-8 encoded, NO media blobs)
/// [BLOB]*       Length-prefixed blob entries (streamed from disk)
/// [32 bytes]    SHA-256 trailer (incremental hash of everything above)
/// ```
class VaultExporter {
  static Future<void> _exportQueue = Future<void>.value();

  // ─── Secure-storage keys that hold vault data ─────────────────────
  static const List<String> _secureKeys = [
    // Photo metadata (JSON array of PhotoMeta maps)
    'vault_photos_meta',
    // Video metadata (JSON array of VideoMeta maps)
    'vault_videos_meta',
    // Document metadata (JSON array of DocumentMeta maps)
    'vault_documents_meta',
    // Notes (JSON array of Note maps – titles & encrypted bodies)
    'vault_notes',
    // Recovery phrase blob (base64-encoded AES-encrypted mnemonic)
    'recovery_blob',
    // Recovery phrase salt (base64-encoded salt used during recovery)
    'recovery_salt',
    // Secret unlock gesture record (salted PBKDF2 verifier)
    'vault_gesture_record',
    // SEC-02: vault_salt, vault_pin_hash, and master_key_wrapped are intentionally
    // EXCLUDED. Backups must only be restorable via the 12-word recovery phrase
    // (recovery_blob + recovery_salt). Exporting numeric PIN hashes/salts exposes
    // the user's PIN to offline brute-force / dictionary attacks.
  ];

  // ───────────────────────────────────────────────────────────────────
  //  buildExportFile
  // ───────────────────────────────────────────────────────────────────

  /// Reads all encrypted vault data from flutter_secure_storage, bundles it
  /// into a JSON payload, wraps it in the `.mimic` v2 binary container with
  /// streaming blob writes, and saves the result to the device's Downloads
  /// directory.
  ///
  /// Returns the written [File].
  static Future<File> buildExportFile(dynamic ref, {String? overwritePath}) {
    final export = _exportQueue.then((_) => _buildExportFile(overwritePath));
    _exportQueue = export.then<void>((_) {}, onError: (Object _) {});
    return export;
  }

  static Future<File> _buildExportFile(String? overwritePath) async {
    const storage = FlutterSecureStorage(
      aOptions: AndroidOptions(encryptedSharedPreferences: true),
    );

    // ── 1. Collect all secure-storage entries into a payload map ──────
    final Map<String, dynamic> payload = {};

    for (final key in _secureKeys) {
      final value = await storage.read(key: key);
      if (value != null && value.isNotEmpty) {
        payload[key] = value;
      }
    }

    // ── 1.5. If not web, populate payload with SQLite database records ──
    if (!kIsWeb) {
      // 1. Photos
      final photosDbPath = p.join(await getDatabasesPath(), 'vault_files.db');
      if (await File(photosDbPath).exists()) {
        final db = await openDatabase(photosDbPath);
        try {
          final maps = await db.query('photos');
          if (maps.isNotEmpty) {
            payload['vault_photos_meta'] = jsonEncode(maps);
          }
        } catch (_) {}
        await db.close();
      }

      // 2. Videos
      final videosDbPath = p.join(await getDatabasesPath(), 'vault_videos.db');
      if (await File(videosDbPath).exists()) {
        final db = await openDatabase(videosDbPath);
        try {
          final maps = await db.query('videos');
          if (maps.isNotEmpty) {
            payload['vault_videos_meta'] = jsonEncode(maps);
          }
        } catch (_) {}
        await db.close();
      }

      // 3. Notes
      final notesDbPath = p.join(await getDatabasesPath(), 'vault_notes.db');
      if (await File(notesDbPath).exists()) {
        final db = await openDatabase(notesDbPath);
        try {
          final maps = await db.query('notes');
          if (maps.isNotEmpty) {
            final noteList = maps.map((map) {
              return {
                'id': map['id'],
                'title': map['title'],
                'encryptedBody': map['encryptedBody'],
                'createdAt': map['created_at'],
                'updatedAt': map['updated_at'],
              };
            }).toList();
            payload['vault_notes'] = jsonEncode(noteList);
          }
        } catch (_) {}
        await db.close();
      }
    }

    // ── 2. Gather file IDs ───────────────────────────────────────────
    final appDir = await getApplicationDocumentsDirectory();

    final photoIds = _extractIds(payload['vault_photos_meta']);
    final videoIds = _extractIds(payload['vault_videos_meta']);
    final documentIds = _extractIds(payload['vault_documents_meta']);
    final noteIds = _extractIds(payload['vault_notes']);

    // Collect all media IDs that will become blobs
    final allMediaIds = <String>[...photoIds, ...videoIds, ...documentIds];

    // ── 3. Build the v2 metadata JSON (NO encrypted_files map) ───────
    // Include an authoritative list of file IDs that will be streamed.
    payload['blob_ids'] = allMediaIds;
    // Do NOT include 'encrypted_files' — blobs are streamed separately.
    payload.remove('encrypted_files');

    final jsonString = jsonEncode(payload);
    final Uint8List metadataBytes = Uint8List.fromList(utf8.encode(jsonString));

    // ── 4. Write v2 container to a temp file ─────────────────────────
    final int nowMs = DateTime.now().millisecondsSinceEpoch;

    final File outputFile;
    if (overwritePath != null) {
      outputFile = File(overwritePath);
    } else {
      final downloadsDir = await _getDownloadsDirectory();
      final fileName = 'backup_data_$nowMs.dat';
      outputFile = File('${downloadsDir.path}/$fileName');
    }

    final vaultFilesDir = p.normalize(p.join(appDir.path, 'vault_files'));
    final blobs = <({String id, File file, int length})>[];
    // The container has a 17-byte header and a 32-byte digest trailer.
    int requiredBytes = 17 + metadataBytes.length + 32;
    for (final id in allMediaIds) {
      if (!isValidBlobId(id)) {
        throw const FormatException('Invalid media ID in vault metadata.');
      }
      final blobPath = p.normalize(p.join(vaultFilesDir, id));
      if (!p.isWithin(vaultFilesDir, blobPath)) {
        throw const FormatException('Invalid media path in vault metadata.');
      }
      final blobFile = File(blobPath);
      final length = await blobFile.length();
      blobs.add((id: id, file: blobFile, length: length));
      // Each entry has a 14-byte prefix followed by its ASCII ID and payload.
      requiredBytes += 14 + id.length + length;
    }
    final targetDir = outputFile.parent.path;
    final tempFile = File('${outputFile.path}.part');
    // Reclaim space left by an interrupted attempt before checking capacity.
    try {
      await tempFile.delete();
    } on PathNotFoundException {
      // This is the first attempt at this output path.
    }
    final freeBytes = await StorageSpace.availableBytes(targetDir);
    if (freeBytes < requiredBytes) {
      final needMB = requiredBytes ~/ (1024 * 1024);
      final freeMB = freeBytes ~/ (1024 * 1024);
      throw Exception('Not enough free space to create this backup. About $needMB MB is required but only $freeMB MB is available. Free up space by deleting other files or apps — do NOT uninstall Mimic, as that will permanently erase your vault.');
    }

    await tempFile.create(exclusive: true);
    final sink = tempFile.openWrite();
    sink.done.ignore();

    try {
      final writer = MimicV2Writer(sink);

      writer.writeHeader(nowMs, metadataBytes);

      for (final blob in blobs) {
        await writer.writeBlob(blob.id, blob.length, blob.file.openRead());
      }

      await writer.finish();
      await sink.close();

      // Rename temp → final
      await tempFile.rename(outputFile.path);
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      try {
        await tempFile.delete();
      } catch (_) {}
      rethrow;
    }

    // ── 5. Record export status ──────────────────────────────────────
    final totalCount = photoIds.length + videoIds.length + documentIds.length + noteIds.length;
    final status = await VaultBackupStatus.init();
    await status.recordExport(totalCount, outputFile.path);

    return outputFile;
  }

  // ───────────────────────────────────────────────────────────────────
  //  shareFile
  // ───────────────────────────────────────────────────────────────────

  /// Opens the native Android share sheet for the given [file].
  static Future<void> shareFile(File file) async {
    await Share.shareXFiles(
      [XFile(file.path, mimeType: 'application/octet-stream')],
      subject: 'Mimic Vault Backup',
    );
  }

  // ───────────────────────────────────────────────────────────────────
  //  Private helpers
  // ───────────────────────────────────────────────────────────────────

  /// Attempts to resolve the device Downloads directory.
  /// Falls back to external storage root, then to app documents directory.
  static Future<Directory> _getDownloadsDirectory() async {
    // On Android, the public Downloads folder lives at
    // /storage/emulated/0/Download
    final downloadsPath = Directory('/storage/emulated/0/Download');
    if (await downloadsPath.exists()) {
      return downloadsPath;
    }

    // Fallback: external storage directory (may be null on some devices,
    // and throws UnsupportedError on non-Android platforms)
    try {
      final extDir = await getExternalStorageDirectory();
      if (extDir != null) {
        return extDir;
      }
    } catch (_) {
      // Not on Android – fall through to app documents directory
    }

    // Last resort: application documents directory
    return await getApplicationDocumentsDirectory();
  }

  /// Parses a JSON-encoded list of metadata maps and extracts each entry's
  /// `'id'` field. Returns an empty list if [rawJson] is `null` or invalid.
  static List<String> _extractIds(String? rawJson) {
    if (rawJson == null || rawJson.isEmpty) return [];
    try {
      final List<dynamic> decoded = jsonDecode(rawJson);
      return decoded
          .map((e) => (e as Map<String, dynamic>)['id'] as String?)
          .whereType<String>()
          .toList();
    } catch (_) {
      return [];
    }
  }
}
