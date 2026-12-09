import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_frame_link.dart';
import 'package:herp_mobile/core/ble/ble_transfer_sender.dart';
import 'package:herp_mobile/core/ble/ble_transport_service.dart';
import 'package:herp_mobile/core/storage/partial_transfer_store.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

import 'fake_frame_link.dart' show bytesOf, testSos;
import 'fake_gatt.dart';

/// A remote sender connected to this phone's GATT server. Like a real link,
/// it ends when the server is restarted or stopped.
class ServerLink implements FrameLink {
  ServerLink(this.server) : _replies = server.notifications;

  final FakeServerPort server;
  final StreamController<Uint8List> _replies;

  @override
  int get mtu => 185;

  @override
  Stream<Uint8List> get incoming => _replies.stream;

  @override
  Future<void> write(Uint8List frame, {bool long = false}) async {
    if (_replies.isClosed) throw StateError('GATT error: disconnected');
    server.writesController.add(frame);
  }

  @override
  Future<void> close() async {}
}

void main() {
  late FakeServerPort server;
  late FakeScanner scanner;
  late StreamController<bool> bluetooth;
  late List<SosMessage> stored;
  late BleTransportService transport;

  void init({
    int maxPendingWrites = 256,
    Future<String> Function()? nodeId,
    Future<String?> Function({required bool request})? permissions,
  }) {
    server = FakeServerPort();
    scanner = FakeScanner();
    bluetooth = StreamController.broadcast();
    stored = [];
    transport = BleTransportService(
      server: server,
      scanner: scanner,
      connector: FakeGattConnector((_, _) => throw StateError('unused')),
      store: InMemoryPartialTransferStore(),
      nodeId: nodeId ?? () async => nodeA,
      bluetoothOn: bluetooth.stream,
      maxPendingWrites: maxPendingWrites,
      onSosStored: stored.add,
      permissions: permissions,
    );
  }

  void stop(FakeAsync async) {
    transport.stop();
    async.flushMicrotasks();
    expect(async.pendingTimers, isEmpty);
    expect(transport.status.value.state, BleTransportState.stopped);
    expect(server.hasWriteListener, isFalse);
    expect(scanner.hasListener, isFalse);
    expect(bluetooth.hasListener, isFalse);
    expect(server.advertising, isFalse);
    expect(scanner.isScanning, isFalse);
  }

  test('starts advertising its node ID and scanning', () {
    fakeAsync((async) {
      init();
      transport.start();
      async.flushMicrotasks();
      expect(transport.status.value.state, BleTransportState.running);
      expect(transport.status.value.problems, isEmpty);
      expect(server.startedWith, [nodeA]);
      expect(scanner.isScanning, isTrue);
      expect(transport.directory, isNotNull);
      expect(transport.peers, isNotNull);
      stop(async);
    });
  });

  test('stores an SOS written by a peer and acknowledges it', () {
    fakeAsync((async) {
      init();
      transport.start();
      async.flushMicrotasks();
      final sos = testSos(descriptionLength: 859);
      TransferOutcome? outcome;
      TransferSender()
          .send(link: ServerLink(server), sosId: sos.id, payload: bytesOf(sos))
          .then((value) => outcome = value);
      async.elapse(const Duration(seconds: 30));
      expect(outcome, TransferOutcome.delivered);
      expect(stored.single.encode(), sos.encode());
      expect(server.replies.whereType<MessageAckFrame>(), hasLength(1));
      expect(transport.droppedWrites, 0);
      stop(async);
    });
  });

  test('is not running while it cannot be reached; retries on a timer', () {
    fakeAsync((async) {
      init();
      server.startError = 'BLE advertising failed: GATT failure';
      transport.start();
      async.flushMicrotasks();
      // Scanning works, but no phone can send to this one.
      expect(transport.status.value.state, BleTransportState.failed);
      expect(transport.status.value.problems, [
        'BLE advertising failed: GATT failure',
      ]);

      async.elapse(const Duration(seconds: 15));
      expect(transport.status.value.state, BleTransportState.failed);

      server.startError = null;
      async.elapse(const Duration(seconds: 15));
      expect(transport.status.value.state, BleTransportState.running);
      expect(transport.status.value.problems, isEmpty);
      expect(server.rebuilds, 1);
      stop(async);
    });
  });

  test('Bluetooth off is reported; on rebuilds the server once', () {
    fakeAsync((async) {
      init();
      transport.start();
      async.flushMicrotasks();
      bluetooth.add(true); // the adapter's current state: no restart
      async.flushMicrotasks();
      expect(server.rebuilds, 1);

      bluetooth.add(false);
      server.advertising = false; // Android drops it with the radio
      scanner.scanning = false;
      async.flushMicrotasks();
      expect(transport.status.value.state, BleTransportState.failed);
      expect(
        transport.status.value.problems.first,
        contains('Bluetooth is off'),
      );
      final startsWhileOff = server.startedWith.length;
      async.elapse(const Duration(seconds: 45));
      expect(
        server.startedWith,
        hasLength(startsWhileOff),
        reason: 'no advertising attempts while Bluetooth is off',
      );
      expect(transport.status.value.state, BleTransportState.failed);

      bluetooth.add(true);
      async.flushMicrotasks();
      expect(server.restartFlags.last, isTrue, reason: 'forced rebuild');
      expect(server.rebuilds, 2);
      expect(server.advertising, isTrue);
      expect(transport.status.value.state, BleTransportState.running);

      async.elapse(const Duration(seconds: 15));
      expect(server.rebuilds, 2, reason: 'a healthy server is left alone');
      expect(scanner.isScanning, isTrue);
      stop(async);
    });
  });

  test('a failed rebuild after Bluetooth returns is reported and retried', () {
    fakeAsync((async) {
      init();
      transport.start();
      async.flushMicrotasks();
      bluetooth.add(false);
      async.flushMicrotasks();
      server.startError = 'BLE advertising failed: GATT failure';
      bluetooth.add(true);
      async.flushMicrotasks();
      expect(transport.status.value.state, BleTransportState.failed);
      expect(
        transport.status.value.problems,
        contains('BLE advertising failed: GATT failure'),
      );

      server.startError = null;
      async.elapse(const Duration(seconds: 15));
      expect(transport.status.value.state, BleTransportState.running);
      expect(server.rebuilds, 2);
      stop(async);
    });
  });

  test('a restart mid-transfer is not delivery; the resend completes it', () {
    fakeAsync((async) {
      init();
      transport.start();
      async.flushMicrotasks();
      final sos = testSos(descriptionLength: 859);
      final sender = TransferSender();

      // The GATT server is rebuilt after START and two DATA frames.
      var frames = 0;
      final cut = server.writesController.stream.listen((_) {
        if (++frames == 3) {
          bluetooth
            ..add(false)
            ..add(true);
        }
      });
      TransferOutcome? first;
      sender
          .send(link: ServerLink(server), sosId: sos.id, payload: bytesOf(sos))
          .then((value) => first = value);
      async.elapse(const Duration(seconds: 90));
      cut.cancel();
      expect(first, TransferOutcome.failed);
      expect(stored, isEmpty);
      expect(server.replies.whereType<MessageAckFrame>(), isEmpty);

      TransferOutcome? second;
      sender
          .send(link: ServerLink(server), sosId: sos.id, payload: bytesOf(sos))
          .then((value) => second = value);
      async.elapse(const Duration(seconds: 90));
      expect(second, TransferOutcome.delivered);
      expect(stored.single.encode(), sos.encode());
      stop(async);
    });
  });

  test('an identity failure is reported, not thrown', () {
    fakeAsync((async) {
      init(nodeId: () async => throw StateError('no identity'));
      transport.start();
      async.flushMicrotasks();
      expect(transport.status.value.state, BleTransportState.failed);
      expect(transport.status.value.problems.single, contains('no identity'));
      stop(async);
    });
  });

  test('re-advertises when something else stopped advertising', () {
    fakeAsync((async) {
      init();
      transport.start();
      async.flushMicrotasks();
      server.advertising = false; // stopped outside the transport
      async.elapse(const Duration(seconds: 15));
      expect(server.rebuilds, 2);
      expect(server.advertising, isTrue);
      async.elapse(const Duration(seconds: 30));
      expect(server.rebuilds, 2, reason: 'no restarts while healthy');
      stop(async);
    });
  });

  test('repeated starts set up once', () {
    fakeAsync((async) {
      init();
      transport
        ..start()
        ..start()
        ..start();
      async.flushMicrotasks();
      expect(server.rebuilds, 1);
      expect(scanner.starts, 1);
      expect(transport.status.value.state, BleTransportState.running);
      stop(async);
    });
  });

  test('the receive backlog is bounded and drops are counted', () {
    fakeAsync((async) {
      init(maxPendingWrites: 2);
      transport.start();
      async.flushMicrotasks();
      final end = encodeFrame(EndFrame(transferId: 7));
      for (var i = 0; i < 5; i++) {
        server.writesController.add(end);
      }
      expect(transport.droppedWrites, 3);
      async.flushMicrotasks();
      server.writesController.add(end);
      expect(transport.droppedWrites, 3, reason: 'backlog drained');
      stop(async);
    });
  });

  test('stop then start brings everything back', () {
    fakeAsync((async) {
      init();
      transport.start();
      async.flushMicrotasks();
      stop(async);
      transport.start();
      async.flushMicrotasks();
      expect(transport.status.value.state, BleTransportState.running);
      expect(server.hasWriteListener, isTrue);
      expect(scanner.isScanning, isTrue);
      stop(async);
    });
  });

  test('nearbyPeers follows discovery and empties on stop', () {
    fakeAsync((async) {
      init();
      final seen = <List<String>>[];
      transport.nearbyPeers.addListener(
        () => seen.add([for (final p in transport.nearbyPeers.value) p.nodeId]),
      );
      transport.start();
      async.flushMicrotasks();
      scanner.emit([herpAd(nodeB), herpAd(nodeA)]); // nodeA is this phone
      async.flushMicrotasks();
      expect(transport.nearbyPeers.value.single.nodeId, nodeB);
      expect(
        transport.peers!.directory.peer(nodeB),
        isNotNull,
        reason: 'the screen and the connector read the same directory',
      );
      stop(async);
      expect(transport.nearbyPeers.value, isEmpty);
      expect(seen.first, [nodeB]);
    });
  });

  test('missing permissions block start; prompts once, then only checks', () {
    fakeAsync((async) {
      final requests = <bool>[];
      String? denial = 'Bluetooth permissions were denied.';
      init(
        permissions: ({required bool request}) async {
          requests.add(request);
          return denial;
        },
      );
      transport.start();
      async.flushMicrotasks();
      expect(transport.status.value.state, BleTransportState.failed);
      expect(transport.status.value.problems, [denial]);
      expect(server.startedWith, isEmpty, reason: 'nothing starts unasked');
      expect(scanner.starts, 0);

      async.elapse(const Duration(seconds: 15));
      expect(requests, [true, false], reason: 'a refusal is not re-prompted');

      denial = null; // granted in Settings
      async.elapse(const Duration(seconds: 15));
      expect(transport.status.value.state, BleTransportState.running);
      expect(scanner.isScanning, isTrue);
      stop(async);
    });
  });
}
