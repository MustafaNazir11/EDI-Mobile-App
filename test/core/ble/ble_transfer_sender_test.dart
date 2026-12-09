import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_transfer_sender.dart';
import 'package:herp_mobile/core/storage/partial_transfer_store.dart';

import 'fake_frame_link.dart';

/// Runs [send] under fake time until it settles, then checks no timer leaks.
TransferOutcome? settle(
  FakeAsync async,
  Future<TransferOutcome> Function() send,
) {
  TransferOutcome? outcome;
  send().then((value) => outcome = value);
  async.elapse(const Duration(seconds: 120));
  expect(async.pendingTimers, isEmpty, reason: 'no timer may outlive send');
  return outcome;
}

void main() {
  group('transferIdFor', () {
    final payload = bytesOf(testSos());

    test('is deterministic and never 0', () {
      final id = transferIdFor(sosId: testSosId, payload: payload);
      expect(transferIdFor(sosId: testSosId, payload: payload), id);
      expect(id, isNot(0));
      for (var i = 0; i < 2000; i++) {
        expect(
          transferIdFor(sosId: 'sos-$i', payload: [i & 0xFF]),
          inInclusiveRange(1, 0xFFFFFFFF),
        );
      }
    });

    test('changes with the route, the payload, the SOS id and the salt', () {
      final base = transferIdFor(sosId: testSosId, payload: payload);
      final ids = {
        base,
        transferIdFor(
          sosId: testSosId,
          payload: bytesOf(testSos(route: const ['node-a', 'node-b'])),
        ),
        transferIdFor(
          sosId: testSosId,
          payload: bytesOf(testSos(descriptionLength: 301)),
        ),
        transferIdFor(sosId: 'another', payload: payload),
        transferIdFor(sosId: testSosId, payload: payload, salt: 1),
        transferIdFor(sosId: testSosId, payload: payload, salt: 2),
      };
      expect(ids, hasLength(6));
    });

    test('rejects a salt outside 0-255', () {
      expect(
        () => transferIdFor(sosId: testSosId, payload: payload, salt: 256),
        throwsRangeError,
      );
    });
  });

  group('TransferSender failures', () {
    test(
      'no receiver answer: START tried 3 times, then RESUMEs, then failed',
      () {
        fakeAsync((async) {
          final server = FakeGattServer();
          final link = server.connect()..dropReply = (_) => true;
          final outcome = settle(
            async,
            () => TransferSender().send(
              link: link,
              sosId: testSosId,
              payload: bytesOf(testSos()),
            ),
          );
          expect(outcome, TransferOutcome.failed);
          expect(link.writes.whereType<StartFrame>(), hasLength(3));
          expect(link.writes.whereType<ResumeFrame>(), hasLength(5));
          expect(link.dataWrites, isEmpty);
        });
      },
    );

    test('overall deadline ends the send even with resyncs left', () {
      fakeAsync((async) {
        final server = FakeGattServer();
        final link = server.connect()..dropReply = (_) => true;
        TransferOutcome? outcome;
        TransferSender(
              timeouts: const SenderTimeouts(
                maxResyncs: 1000,
                overall: Duration(seconds: 10),
              ),
            )
            .send(link: link, sosId: testSosId, payload: bytesOf(testSos()))
            .then((value) => outcome = value);
        async.elapse(const Duration(seconds: 9));
        expect(outcome, isNull);
        async.elapse(const Duration(seconds: 1));
        expect(outcome, TransferOutcome.failed);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('disconnect mid-transfer fails without waiting for timeouts', () {
      fakeAsync((async) {
        final server = FakeGattServer();
        final link = server.connect(mtu: 64);
        link.afterWrite = (f) {
          if (f is DataFrame && f.index == 3) link.disconnect();
        };
        TransferOutcome? outcome;
        TransferSender()
            .send(link: link, sosId: testSosId, payload: bytesOf(testSos()))
            .then((value) => outcome = value);
        async.elapse(const Duration(milliseconds: 1));
        expect(outcome, TransferOutcome.failed);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('write failure fails the send', () {
      fakeAsync((async) {
        final server = FakeGattServer();
        final link = server.connect()..failWrites = true;
        final outcome = settle(
          async,
          () => TransferSender().send(
            link: link,
            sosId: testSosId,
            payload: bytesOf(testSos()),
          ),
        );
        expect(outcome, TransferOutcome.failed);
      });
    });

    test('rejected under every salt: rejected, with salts 0, 1 and 2', () {
      fakeAsync((async) {
        final store = InMemoryPartialTransferStore(
          limits: const PartialTransferLimits(maxTransfers: 1),
        );
        final server = FakeGattServer(store: store);
        // One protected transfer fills the store.
        final blocker = server.connect();
        TransferSender().send(
          link: blocker..dropReply = (_) => true,
          sosId: 'blocker',
          payload: bytesOf(testSos(id: 'blocker')),
        );
        async.flushMicrotasks();
        final link = server.connect();
        final payload = bytesOf(testSos());
        TransferOutcome? outcome;
        TransferSender()
            .send(link: link, sosId: testSosId, payload: payload)
            .then((value) => outcome = value);
        async.flushMicrotasks();
        expect(outcome, TransferOutcome.rejected);
        expect(link.writes.whereType<StartFrame>().map((s) => s.transferId), [
          for (var salt = 0; salt <= 2; salt++)
            transferIdFor(sosId: testSosId, payload: payload, salt: salt),
        ]);
        async.elapse(const Duration(seconds: 120));
      });
    });

    test('ignores replies addressed to other transfers', () {
      fakeAsync((async) {
        final server = FakeGattServer();
        final link = server.connect()..dropReply = (_) => true;
        TransferOutcome? outcome;
        TransferSender()
            .send(link: link, sosId: testSosId, payload: bytesOf(testSos()))
            .then((value) => outcome = value);
        async.flushMicrotasks();
        // Another sender's MESSAGE_ACK, broadcast to every link.
        link.dropReply = null;
        server.broadcast(
          encodeFrame(
            MessageAckFrame(transferId: 7, status: MessageAckStatus.stored),
          ),
        );
        async.elapse(const Duration(milliseconds: 100));
        expect(outcome, isNull);
        async.elapse(const Duration(seconds: 120));
      });
    });

    test(
      'a payload over the limit throws instead of retrying forever',
      () async {
        final server = FakeGattServer();
        await expectLater(
          TransferSender().send(
            link: server.connect(),
            sosId: testSosId,
            payload: Uint8List(5000),
          ),
          throwsArgumentError,
        );
      },
    );
  });
}
