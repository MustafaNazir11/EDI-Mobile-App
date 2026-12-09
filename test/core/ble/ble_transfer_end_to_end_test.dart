import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_transfer.dart';
import 'package:herp_mobile/core/ble/ble_transfer_sender.dart';
import 'package:herp_mobile/core/storage/partial_transfer_store.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

import 'ble_transfer_sender_test.dart' show settle;
import 'fake_frame_link.dart';

/// 1,128 bytes: the size of a fully filled report form measured in Phase 1.
final SosMessage fullForm = testSos(descriptionLength: 859);

int frameCountFor(Uint8List payload, int mtu) {
  final size = dataPayloadSize(
    negotiatedMtu: mtu,
    configuredMaxPayload: TransferConfig.normalFramePayload,
  );
  return (payload.length + size - 1) ~/ size;
}

void main() {
  late FakeGattServer server;
  late InMemoryPartialTransferStore store;

  // Called inside each fakeAsync zone: the receiver queue must run on fake
  // microtasks.
  void init() {
    store = InMemoryPartialTransferStore();
    server = FakeGattServer(store: store);
  }

  tearDown(() {
    expect(server.oversizedReplies, isEmpty, reason: 'replies must be <= 20 B');
  });

  TransferOutcome? sendOver(
    FakeAsync async,
    FakeFrameLink link, {
    SosMessage? sos,
    TransferSender? sender,
  }) {
    final message = sos ?? fullForm;
    return settle(
      async,
      () => (sender ?? TransferSender()).send(
        link: link,
        sosId: message.id,
        payload: bytesOf(message),
      ),
    );
  }

  void expectStoredOnce(SosMessage sos) {
    expect(server.storedSos, hasLength(1));
    expect(server.storedSos.single.encode(), sos.encode());
    expect(store.partialCount, 0);
  }

  for (final mtu in [23, 64, 185, 247]) {
    test('full form SOS arrives intact at MTU $mtu', () {
      fakeAsync((async) {
        init();
        final link = server.connect(mtu: mtu);
        expect(sendOver(async, link), TransferOutcome.delivered);
        expectStoredOnce(fullForm);
        final payload = bytesOf(fullForm);
        expect(link.dataWrites, hasLength(frameCountFor(payload, mtu)));
        // START (60 B) needs a long write only below MTU 63; DATA never does.
        expect(link.longWrites, mtu < 63 ? [isA<StartFrame>()] : isEmpty);
        expect(
          link.writes.whereType<StartFrame>().single.transferId,
          transferIdFor(sosId: fullForm.id, payload: payload),
          reason: 'the transfer ID does not depend on the MTU',
        );
      });
    });
  }

  test('frames 1,2,3,6,7 of 7 arrive: only frames 4 and 5 are re-sent', () {
    fakeAsync((async) {
      init();
      final link = server.connect();
      final payload = bytesOf(fullForm);
      expect(frameCountFor(payload, 247), 7);
      link.dropWrite = firstN(
        2,
        (f) => f is DataFrame && {3, 4}.contains(f.index),
      );
      expect(sendOver(async, link), TransferOutcome.delivered);
      final indices = link.dataWrites.map((f) => f.index).toList();
      expect(indices, hasLength(9));
      expect(indices.sublist(7), [3, 4]);
      expectStoredOnce(fullForm);
    });
  });

  test('duplicated and reordered DATA: stored once', () {
    fakeAsync((async) {
      init();
      final link = server.connect(mtu: 64)
        ..duplicateWrite = ((f) => f is DataFrame && f.index.isEven)
        ..deferWrite = firstN(3, (f) => f is DataFrame && f.index % 5 == 1);
      expect(sendOver(async, link), TransferOutcome.delivered);
      expectStoredOnce(fullForm);
    });
  });

  test('corrupted DATA frames are treated as lost and re-sent', () {
    fakeAsync((async) {
      init();
      final link = server.connect()..corruptWrite = firstN(2, isData);
      expect(sendOver(async, link), TransferOutcome.delivered);
      expectStoredOnce(fullForm);
    });
  });

  test('conflicting DATA: receiver cancels, sender restarts and completes', () {
    fakeAsync((async) {
      init();
      final link = server.connect();
      var injected = false;
      link.afterWrite = (f) {
        if (injected || f is! DataFrame || f.index != 1) return;
        injected = true;
        // Same transfer and index, different bytes: valid CRC, wrong content.
        final forged = DataFrame(
          transferId: f.transferId,
          index: 1,
          payload: Uint8List.fromList(f.payload.map((b) => b ^ 0xFF).toList()),
        );
        server.receiver.handle(encodeFrame(forged));
      };
      expect(sendOver(async, link), TransferOutcome.delivered);
      expect(
        server.replies.map(decodeFrame).whereType<CancelFrame>().first.reason,
        CancelReason.corrupt,
      );
      expect(link.writes.whereType<StartFrame>(), hasLength(2));
      expectStoredOnce(fullForm);
    });
  });

  test('lost START_ACK: START is repeated', () {
    fakeAsync((async) {
      init();
      final link = server.connect()
        ..dropReply = firstN(1, (f) => f is StartAckFrame);
      expect(sendOver(async, link), TransferOutcome.delivered);
      expect(link.writes.whereType<StartFrame>(), hasLength(2));
      expectStoredOnce(fullForm);
    });
  });

  test('lost FRAME_ACKs: RESUME recovers', () {
    fakeAsync((async) {
      init();
      final link = server.connect()
        ..dropReply = firstN(3, (f) => f is FrameAckFrame);
      expect(sendOver(async, link), TransferOutcome.delivered);
      expectStoredOnce(fullForm);
    });
  });

  test('lost MESSAGE_ACK: RESUME, then START, then alreadyDelivered', () {
    fakeAsync((async) {
      init();
      final link = server.connect()
        ..dropReply = firstN(1, (f) => f is MessageAckFrame);
      expect(sendOver(async, link), TransferOutcome.alreadyDelivered);
      expect(link.writes.whereType<ResumeFrame>(), hasLength(1));
      expectStoredOnce(fullForm);
    });
  });

  test('app restart mid-transfer: a new sender sends only missing frames', () {
    fakeAsync((async) {
      init();
      final payload = bytesOf(fullForm);
      final first = server.connect(mtu: 64);
      first.afterWrite = (f) {
        if (f is DataFrame && f.index == 10) first.disconnect();
      };
      expect(sendOver(async, first), TransferOutcome.failed);
      final id = transferIdFor(sosId: fullForm.id, payload: payload);
      late int held;
      store.load(id).then((t) => held = t!.receivedCount);
      async.flushMicrotasks();
      expect(held, greaterThan(0));

      final second = server.connect(mtu: 64);
      expect(
        sendOver(async, second, sender: TransferSender()),
        TransferOutcome.delivered,
      );
      expect(second.dataWrites, hasLength(frameCountFor(payload, 64) - held));
      expectStoredOnce(fullForm);
    });
  });

  test('reconnect with another MTU: receiver resets, transfer completes', () {
    fakeAsync((async) {
      init();
      final payload = bytesOf(fullForm);
      final first = server.connect();
      first.afterWrite = (f) {
        if (f is DataFrame && f.index == 2) first.disconnect();
      };
      final sender = TransferSender();
      expect(sendOver(async, first, sender: sender), TransferOutcome.failed);
      final second = server.connect(mtu: 64);
      expect(
        sendOver(async, second, sender: sender),
        TransferOutcome.delivered,
      );
      expect(second.dataWrites, hasLength(frameCountFor(payload, 64)));
      expect(
        second.writes.whereType<StartFrame>().first.transferId,
        first.writes.whereType<StartFrame>().first.transferId,
      );
      expectStoredOnce(fullForm);
    });
  });

  test('collision: rejected under salt 0, delivered under salt 1, '
      'the other transfer untouched', () {
    fakeAsync((async) {
      init();
      final payload = bytesOf(fullForm);
      final id0 = transferIdFor(sosId: fullForm.id, payload: payload);
      final squatter = OutgoingTransfer(
        transferId: id0,
        messageId: 'someone-else',
        message: Uint8List.fromList(List.filled(30, 7)),
        framePayloadSize: 10,
      );
      store
        ..begin(squatter.start, DateTime.now())
        ..addFrame(squatter.frames[0], DateTime.now());
      async.flushMicrotasks();

      final link = server.connect();
      expect(sendOver(async, link), TransferOutcome.delivered);
      expect(link.writes.whereType<StartFrame>().map((s) => s.transferId), [
        id0,
        transferIdFor(sosId: fullForm.id, payload: payload, salt: 1),
      ]);
      expect(server.storedSos.single.encode(), fullForm.encode());
      late int squatterFrames;
      store.load(id0).then((t) => squatterFrames = t!.receivedCount);
      async.flushMicrotasks();
      expect(squatterFrames, 1);
    });
  });

  test('two senders at once on one receiver: both delivered', () {
    fakeAsync((async) {
      init();
      final a = testSos(id: 'sos-a', descriptionLength: 600);
      final b = testSos(id: 'sos-b', descriptionLength: 700);
      final linkA = server.connect(mtu: 64);
      final linkB = server.connect(mtu: 185);
      TransferOutcome? outA;
      TransferOutcome? outB;
      TransferSender()
          .send(link: linkA, sosId: a.id, payload: bytesOf(a))
          .then((v) => outA = v);
      TransferSender()
          .send(link: linkB, sosId: b.id, payload: bytesOf(b))
          .then((v) => outB = v);
      async.elapse(const Duration(seconds: 120));
      expect(outA, TransferOutcome.delivered);
      expect(outB, TransferOutcome.delivered);
      expect(server.storedSos.map((s) => s.id).toSet(), {'sos-a', 'sos-b'});
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('same SOS from two relays at once: stored once, both succeed', () {
    fakeAsync((async) {
      init();
      final viaB = testSos(route: const ['node-a', 'node-b']);
      final viaC = testSos(route: const ['node-a', 'node-c']);
      final linkB = server.connect();
      final linkC = server.connect();
      TransferOutcome? outB;
      TransferOutcome? outC;
      TransferSender()
          .send(link: linkB, sosId: viaB.id, payload: bytesOf(viaB))
          .then((v) => outB = v);
      TransferSender()
          .send(link: linkC, sosId: viaC.id, payload: bytesOf(viaC))
          .then((v) => outC = v);
      async.elapse(const Duration(seconds: 120));
      const ok = [TransferOutcome.delivered, TransferOutcome.alreadyDelivered];
      expect(ok, contains(outB));
      expect(ok, contains(outC));
      expect(server.storedSos, hasLength(1));
      expect(store.partialCount, 0);
    });
  });

  test('an expired (seen) SOS is not sent again', () {
    fakeAsync((async) {
      init();
      store.seenSosIds.add(fullForm.id);
      final link = server.connect();
      expect(sendOver(async, link), TransferOutcome.alreadyDelivered);
      expect(link.dataWrites, isEmpty);
      expect(server.storedSos, isEmpty);
    });
  });
}
