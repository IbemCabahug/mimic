import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mimic/vault/export/mimic_v2_format.dart';

const _chunkSize = 64 * 1024;
const _payloadSize = 16 * _chunkSize;

void main() {
  test('export stops reading blobs when the destination stalls', () async {
    final destination = _PausedDestination();
    final sink = IOSink(destination);
    final writer = MimicV2Writer(sink);
    writer.writeHeader(0, Uint8List(0));
    var bytesRead = 0;

    Stream<List<int>> source() async* {
      while (bytesRead < _payloadSize) {
        bytesRead += _chunkSize;
        yield Uint8List(_chunkSize);
      }
    }

    final writing = writer.writeBlob('sample', _payloadSize, source());
    try {
      await destination.firstPayloadChunk;
      await Future<void>.delayed(Duration.zero);
      expect(bytesRead, _chunkSize);
    } finally {
      destination.resume();
      await writing;
      await writer.finish();
      await sink.close();
    }
    expect(destination.payloadBytes, _payloadSize);
  });

  test('restore stops reading blobs when the destination stalls', () async {
    final input = _GeneratedFile();
    final reader = MimicV2Reader(input);
    final destination = _PausedDestination();
    final sink = IOSink(destination);

    final copying = reader.copyBlobData(_payloadSize, sink);
    try {
      await destination.firstPayloadChunk;
      await Future<void>.delayed(Duration.zero);
      expect(input.bytesRead, _chunkSize);
    } finally {
      destination.resume();
      await copying;
      await sink.close();
    }
    expect(destination.payloadBytes, _payloadSize);
  });

  test('a destination write failure fails an in-progress backup', () async {
    final root = await Directory.systemTemp.createTemp('mimic_backup_io_test');
    addTearDown(() => root.delete(recursive: true));
    final sink = File('${root.path}/missing/backup.part').openWrite();
    sink.done.ignore();
    final writer = MimicV2Writer(sink);
    writer.writeHeader(0, Uint8List(0));

    await expectLater(
      writer.writeBlob('sample', 1, Stream.value([1])),
      throwsA(isA<FileSystemException>()),
    );
  });
}

class _PausedDestination implements StreamConsumer<List<int>> {
  final _firstPayloadChunk = Completer<void>();
  final _ready = Completer<void>();
  int payloadBytes = 0;

  Future<void> get firstPayloadChunk => _firstPayloadChunk.future;

  void resume() => _ready.complete();

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      if (chunk.length != _chunkSize) continue;
      payloadBytes += chunk.length;
      if (!_firstPayloadChunk.isCompleted) _firstPayloadChunk.complete();
      await _ready.future;
    }
  }

  @override
  Future<void> close() async {}
}

class _GeneratedFile implements RandomAccessFile {
  int bytesRead = 0;

  @override
  Future<Uint8List> read(int count) async {
    bytesRead += count;
    return Uint8List(count);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
