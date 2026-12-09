import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_transfer.dart';
import 'package:herp_mobile/core/ble/ble_transfer_receiver.dart';
import 'package:herp_mobile/core/storage/partial_transfer_store.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

import 'fake_frame_link.dart';

/// A store whose operations can be made to fail, to prove no ACK is sent
/// for anything not stored.
class FailingStore extends InMemoryPartialTransferStore {
  bool failAddFrame = false;
  bool failComplete = false;

  @override
  Future<FrameStoreResult> addFrame(DataFrame frame, DateTime now) {
    if (failAddFrame) throw StateError('disk full');
    return super.addFrame(frame, now);
  }

  @override
  Future<bool> complete(SosMessage sos) {
    if (failComplete) throw StateError('disk full');
    return super.complete(sos);
  }
}

void main() {
  late FailingStore store;
  late List<BleFrame> replies;
  late List<SosMessage> stored;
  late List<Uint8List> rawReplies;
  late DateTime now;
  late TransferReceiver receiver;

  TransferReceiver build({TransferConfig config = const TransferConfig()}) =>
      TransferReceiver(
        store: store,
        notify: (bytes) async {
          rawReplies.add(bytes);
          replies.add(decodeFrame(bytes));
        },
        config: config,
        now: () => now,
        onSosStored: stored.add,
      );

  setUp(() {
    store = FailingStore();
    replies = [];
    rawReplies = [];
    stored = [];
    now = DateTime.utc(2026, 12, 8, 12);
    receiver = build();
  });

  tearDown(() {
    expect(
      rawReplies.where((r) => r.length > 20),
      isEmpty,
      reason: 'every reply must fit a 23-byte MTU',
    );
  });

  OutgoingTransfer outgoing(
    Uint8List message, {
    int id = 42,
    String messageId = testSosId,
    int frameSize = 50,
  }) => OutgoingTransfer(
    transferId: id,
    messageId: messageId,
    message: message,
    framePayloadSize: frameSize,
  );

  Future<BleFrame> send(BleFrame frame) async {
    final before = replies.length;
    await receiver.handle(encodeFrame(frame));
    expect(replies.length, before + 1, reason: 'one reply per frame');
    return replies.last;
  }

  Future<void> sendAllData(OutgoingTransfer t) async {
    for (final f in t.frames) {
      await receiver.handle(encodeFrame(f));
    }
  }

  test('full transfer: START_ACK, FRAME_ACKs, MESSAGE_ACK(stored)', () async {
    final sos = testSos();
    final t = outgoing(bytesOf(sos));
    final ack = await send(t.start);
    expect((ack as StartAckFrame).status, StartAckStatus.accepted);
    await sendAllData(t);
    expect(
      replies.whereType<FrameAckFrame>().map((f) => f.index),
      List.generate(t.frames.length, (i) => i),
    );
    final done = await send(EndFrame(transferId: 42));
    expect((done as MessageAckFrame).status, MessageAckStatus.stored);
    expect(stored.single.encode(), sos.encode());
    expect(store.storedSos.keys, [sos.id]);
    expect(store.partialCount, 0);
  });

  test('frames 1,2,3,6,7 of 7 received: NACK asks only for 4 and 5', () async {
    final t = outgoing(Uint8List.fromList(List.filled(70, 1)), frameSize: 10);
    await send(t.start);
    for (final i in [0, 1, 2, 5, 6]) {
      await send(t.frames[i]);
    }
    final nack = await send(EndFrame(transferId: 42)) as NackFrame;
    expect(nack.missing, [FrameRange(3, 2)]);
  });

  test('NACK lists at most 2 ranges and fits 20 bytes', () async {
    final t = outgoing(Uint8List.fromList(List.filled(100, 1)), frameSize: 10);
    await send(t.start);
    for (final i in [1, 3, 5, 7]) {
      await send(t.frames[i]);
    }
    final nack = await send(EndFrame(transferId: 42)) as NackFrame;
    expect(nack.missing, [FrameRange(0, 1), FrameRange(2, 1)]);
    expect(rawReplies.last.length, 20);
  });

  test('repeated START resumes with a NACK of the missing frames', () async {
    final t = outgoing(Uint8List.fromList(List.filled(40, 1)), frameSize: 10);
    await send(t.start);
    await send(t.frames[0]);
    await send(t.frames[1]);
    final nack = await send(t.start) as NackFrame;
    expect(nack.missing, [FrameRange(2, 2)]);
  });

  test('START with every frame already stored completes the message', () async {
    final t = outgoing(bytesOf(testSos()));
    await send(t.start);
    await sendAllData(t);
    // END was lost; the sender restarts with START.
    final reply = await send(t.start);
    expect((reply as MessageAckFrame).status, MessageAckStatus.stored);
  });

  test(
    'START for a stored or seen SOS: alreadyComplete and partials dropped',
    () async {
      final t = outgoing(bytesOf(testSos()));
      await send(t.start);
      await send(t.frames[0]);
      store.storedSos[testSosId] = testSos();
      final reply = await send(t.start) as StartAckFrame;
      expect(reply.status, StartAckStatus.alreadyComplete);
      expect(store.partialCount, 0);

      store = FailingStore()..seenSosIds.add(testSosId);
      receiver = build();
      final seen = await send(t.start) as StartAckFrame;
      expect(seen.status, StartAckStatus.alreadyComplete);
    },
  );

  test('collision: rejected and the stored transfer is untouched', () async {
    final a = outgoing(Uint8List.fromList(List.filled(40, 1)), frameSize: 10);
    await send(a.start);
    await send(a.frames[0]);
    final b = outgoing(bytesOf(testSos(id: 'other-sos')), messageId: 'other');
    final reply = await send(b.start) as StartAckFrame;
    expect(reply.status, StartAckStatus.rejected);
    expect((await store.load(42))!.receivedCount, 1);
  });

  test('same message with a new frame size resets and accepts', () async {
    final message = Uint8List.fromList(List.filled(40, 1));
    await send(outgoing(message, frameSize: 10).start);
    await send(outgoing(message, frameSize: 10).frames[0]);
    final reply = await send(outgoing(message, frameSize: 20).start);
    expect((reply as StartAckFrame).status, StartAckStatus.accepted);
    expect((await store.load(42))!.receivedCount, 0);
  });

  test(
    'duplicate DATA is acknowledged again; conflicting DATA cancels',
    () async {
      final t = outgoing(Uint8List.fromList(List.filled(40, 1)), frameSize: 10);
      await send(t.start);
      await send(t.frames[0]);
      final again = await send(t.frames[0]);
      expect((again as FrameAckFrame).index, 0);
      final other = outgoing(
        Uint8List.fromList(List.filled(40, 2)),
        frameSize: 10,
      ).frames[0];
      final cancel = await send(other) as CancelFrame;
      expect(cancel.reason, CancelReason.corrupt);
      expect(store.partialCount, 0);
    },
  );

  test(
    'DATA, END or RESUME for an unknown transfer: CANCEL(expired)',
    () async {
      final t = outgoing(Uint8List.fromList(List.filled(40, 1)), frameSize: 10);
      for (final frame in [
        t.frames[0],
        EndFrame(transferId: 42),
        ResumeFrame(transferId: 42),
      ]) {
        final reply = await send(frame) as CancelFrame;
        expect(reply.reason, CancelReason.expired);
      }
    },
  );

  test('message CRC mismatch: CANCEL(corrupt), nothing stored', () async {
    final message = bytesOf(testSos());
    final good = outgoing(message);
    final badStart = StartFrame(
      transferId: 42,
      messageId: testSosId,
      totalLength: good.start.totalLength,
      frameCount: good.start.frameCount,
      framePayloadSize: good.start.framePayloadSize,
      messageCrc: good.start.messageCrc ^ 1,
    );
    await send(badStart);
    await sendAllData(good);
    final reply = await send(EndFrame(transferId: 42)) as CancelFrame;
    expect(reply.reason, CancelReason.corrupt);
    expect(stored, isEmpty);
    expect(store.partialCount, 0);
  });

  test(
    'valid CRC but not a valid SOS: CANCEL(invalid), nothing stored',
    () async {
      for (final body in [
        'not json',
        '[1, 2]',
        jsonEncode({'id': testSosId}),
      ]) {
        final t = outgoing(Uint8List.fromList(utf8.encode(body)));
        await send(t.start);
        await sendAllData(t);
        final reply = await send(EndFrame(transferId: 42)) as CancelFrame;
        expect(reply.reason, CancelReason.invalid, reason: body);
      }
      expect(stored, isEmpty);
      expect(store.storedSos, isEmpty);
    },
  );

  test('SOS id differing from START message ID: CANCEL(invalid)', () async {
    final t = outgoing(bytesOf(testSos(id: 'real-id')), messageId: 'claimed');
    await send(t.start);
    await sendAllData(t);
    final reply = await send(EndFrame(transferId: 42)) as CancelFrame;
    expect(reply.reason, CancelReason.invalid);
    expect(store.storedSos, isEmpty);
  });

  test('START over the size limit: CANCEL(tooLarge)', () async {
    receiver = build(config: const TransferConfig(maxMessageBytes: 100));
    final t = outgoing(Uint8List.fromList(List.filled(200, 1)));
    final reply = await send(t.start) as CancelFrame;
    expect(reply.reason, CancelReason.tooLarge);
    expect(store.partialCount, 0);
  });

  test(
    'frame storage failure: no FRAME_ACK; a retry is acknowledged',
    () async {
      final t = outgoing(Uint8List.fromList(List.filled(40, 1)), frameSize: 10);
      await send(t.start);
      store.failAddFrame = true;
      await receiver.handle(encodeFrame(t.frames[0]));
      expect(replies.length, 1, reason: 'only the START_ACK');
      store.failAddFrame = false;
      expect(await send(t.frames[0]), isA<FrameAckFrame>());
    },
  );

  test(
    'SOS storage failure: no MESSAGE_ACK, partial kept, retry succeeds',
    () async {
      final t = outgoing(bytesOf(testSos()));
      await send(t.start);
      await sendAllData(t);
      store.failComplete = true;
      final before = replies.length;
      await receiver.handle(encodeFrame(EndFrame(transferId: 42)));
      expect(replies.length, before);
      expect(stored, isEmpty);
      expect((await store.load(42))!.isComplete, isTrue);
      store.failComplete = false;
      final reply = await send(ResumeFrame(transferId: 42));
      expect((reply as MessageAckFrame).status, MessageAckStatus.stored);
    },
  );

  test('SOS stored meanwhile by another relay: MESSAGE_ACK(duplicate), '
      'no relay callback', () async {
    final t = outgoing(bytesOf(testSos()));
    await send(t.start);
    await sendAllData(t);
    store.storedSos[testSosId] = testSos(route: const ['node-a', 'node-x']);
    final reply = await send(EndFrame(transferId: 42)) as MessageAckFrame;
    expect(reply.status, MessageAckStatus.duplicate);
    expect(stored, isEmpty);
    expect(store.storedSos[testSosId]!.route, ['node-a', 'node-x']);
    expect(store.partialCount, 0);
  });

  test(
    'evicted transfer: DATA gets CANCEL(expired), a new START recovers',
    () async {
      receiver = TransferReceiver(
        store: InMemoryPartialTransferStore(
          limits: const PartialTransferLimits(maxTransfers: 1),
        ),
        notify: (bytes) async => replies.add(decodeFrame(bytes)),
        now: () => now,
      );
      final a = outgoing(Uint8List.fromList(List.filled(40, 1)), frameSize: 10);
      final b = outgoing(
        Uint8List.fromList(List.filled(40, 2)),
        id: 43,
        messageId: 'other',
        frameSize: 10,
      );
      await send(a.start);
      await send(a.frames[0]);
      expect(
        (await send(b.start) as StartAckFrame).status,
        StartAckStatus.rejected,
        reason: 'A is protected',
      );
      now = now.add(const Duration(seconds: 16));
      expect(
        (await send(b.start) as StartAckFrame).status,
        StartAckStatus.accepted,
        reason: 'A is idle and evicted',
      );
      expect(
        (await send(a.frames[1]) as CancelFrame).reason,
        CancelReason.expired,
      );
      now = now.add(const Duration(seconds: 16));
      expect(
        (await send(a.start) as StartAckFrame).status,
        StartAckStatus.accepted,
      );
    },
  );

  test('malformed bytes are ignored and the queue keeps working', () async {
    await receiver.handle(Uint8List.fromList([1, 2, 3]));
    await receiver.handle(Uint8List(600));
    expect(replies, isEmpty);
    final t = outgoing(Uint8List.fromList(List.filled(40, 1)), frameSize: 10);
    expect(await send(t.start), isA<StartAckFrame>());
  });

  test('a failing notify does not break processing', () async {
    var calls = 0;
    receiver = TransferReceiver(
      store: store,
      notify: (_) async {
        calls++;
        throw StateError('SEND_FAILED');
      },
    );
    final t = outgoing(Uint8List.fromList(List.filled(40, 1)), frameSize: 10);
    await receiver.handle(encodeFrame(t.start));
    await receiver.handle(encodeFrame(t.frames[0]));
    expect(calls, 2);
    expect((await store.load(42))!.receivedCount, 1);
  });

  test('frames handed over without waiting are processed in order', () async {
    final sos = testSos();
    final t = outgoing(bytesOf(sos), frameSize: 20);
    final pending = [
      receiver.handle(encodeFrame(t.start)),
      for (final f in t.frames) receiver.handle(encodeFrame(f)),
      receiver.handle(encodeFrame(EndFrame(transferId: 42))),
    ];
    await Future.wait(pending);
    expect(replies.first, isA<StartAckFrame>());
    expect(replies.last, isA<MessageAckFrame>());
    expect(stored.single.id, sos.id);
  });
}
