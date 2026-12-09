import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_transfer.dart';
import 'package:herp_mobile/core/ble/ble_transfer_sender.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/core/storage/sqlite_partial_transfer_store.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_frame_link.dart';

/// Real time, real SQLite file: sqflite I/O does not run under fake_async.
/// No loss is injected, so no sender timeout ever has to fire.
void main() {
  late Directory tempDir;
  final sos = testSos(descriptionLength: 859); // 1,128 bytes
  final payload = bytesOf(sos);
  final transferId = transferIdFor(sosId: sos.id, payload: payload);

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDir = Directory.systemTemp.createTempSync('herp_ble_restart_');
  });

  tearDownAll(() => tempDir.deleteSync(recursive: true));

  int frameCount(int mtu) {
    final size = dataPayloadSize(
      negotiatedMtu: mtu,
      configuredMaxPayload: TransferConfig.normalFramePayload,
    );
    return (payload.length + size - 1) ~/ size;
  }

  test('receiver app killed mid-transfer: after restart only the missing '
      'frames are sent, and the SOS is stored once', () async {
    final path = p.join(tempDir.path, 'restart.db');

    // First run: the link drops after frame 10 is written.
    final db1 = DatabaseService.withPath(path);
    final server1 = FakeGattServer(
      store: SqlitePartialTransferStore(database: db1),
    );
    final link1 = server1.connect(mtu: 64);
    link1.afterWrite = (f) {
      if (f is DataFrame && f.index == 10) link1.disconnect();
    };
    expect(
      await TransferSender().send(link: link1, sosId: sos.id, payload: payload),
      TransferOutcome.failed,
    );
    await server1.receiver.handle(Uint8List(0)); // let queued writes finish
    await db1.closeDatabase(); // receiver app killed

    // Second run: new database connection, store, receiver and sender.
    final db2 = DatabaseService.withPath(path);
    final store2 = SqlitePartialTransferStore(database: db2);
    final held = (await store2.load(transferId))!.receivedCount;
    expect(held, greaterThan(0));
    final server2 = FakeGattServer(store: store2);
    final link2 = server2.connect(mtu: 64);
    expect(
      await TransferSender().send(link: link2, sosId: sos.id, payload: payload),
      TransferOutcome.delivered,
    );
    expect(link2.dataWrites, hasLength(frameCount(64) - held));
    expect(server2.storedSos.single.encode(), sos.encode());
    expect((await db2.getSosById(sos.id))!['payload'], sos.encode());
    final db = await db2.database;
    expect(await db.query('partial_transfers'), isEmpty);
    expect(await db.query('partial_frames'), isEmpty);
    expect(server2.oversizedReplies, isEmpty);
    await db2.closeDatabase();
  });

  test('SOS insert fails: no MESSAGE_ACK and nothing forwarded; '
      'a retry after recovery stores it', () async {
    final service = DatabaseService.withPath(p.join(tempDir.path, 'fail.db'));
    final server = FakeGattServer(
      store: SqlitePartialTransferStore(database: service),
    );
    final db = await service.database;
    await db.execute(
      'CREATE TEMP TRIGGER fail_sos BEFORE INSERT ON sos '
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );
    final t = OutgoingTransfer(
      transferId: transferId,
      messageId: sos.id,
      message: payload,
      framePayloadSize: 180,
    );
    for (final f in [t.start, ...t.frames, EndFrame(transferId: transferId)]) {
      await server.receiver.handle(encodeFrame(f));
    }
    final replies = server.replies.map(decodeFrame).toList();
    expect(replies.whereType<MessageAckFrame>(), isEmpty);
    expect(server.storedSos, isEmpty, reason: 'nothing to forward');
    expect(await db.query('partial_frames'), hasLength(t.frames.length));

    await db.execute('DROP TRIGGER fail_sos');
    await server.receiver.handle(
      encodeFrame(ResumeFrame(transferId: transferId)),
    );
    final ack = decodeFrame(server.replies.last) as MessageAckFrame;
    expect(ack.status, MessageAckStatus.stored);
    expect(server.storedSos.single.id, sos.id);
    expect(await db.query('partial_transfers'), isEmpty);
    await service.closeDatabase();
  });
}
