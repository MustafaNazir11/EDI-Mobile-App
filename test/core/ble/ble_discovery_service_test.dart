import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_discovery_service.dart';
import 'package:herp_mobile/core/ble/ble_peer_directory.dart';

import 'fake_gatt.dart';

void main() {
  late FakeScanner scanner;
  late BlePeerDirectory directory;
  late BleDiscoveryService discovery;

  void init(FakeAsync async) {
    final clock = async.getClock(DateTime.utc(2026, 12, 8));
    scanner = FakeScanner();
    directory = BlePeerDirectory(ownNodeId: nodeA, now: clock.now);
    discovery = BleDiscoveryService(
      scanner: scanner,
      directory: directory,
      maxScanDuration: const Duration(minutes: 1),
      now: clock.now,
    );
  }

  void finish(FakeAsync async) {
    discovery.stop();
    async.flushMicrotasks();
    expect(async.pendingTimers, isEmpty);
    expect(scanner.hasListener, isFalse);
  }

  test('fills the directory from scan results, once per peer', () {
    fakeAsync((async) {
      init(async);
      discovery.start();
      discovery.start();
      async.flushMicrotasks();
      expect(scanner.starts, 1);
      scanner.emit([
        herpAd(nodeB),
        herpAd(nodeB),
        herpAd(nodeA), // this phone
        const BleAdvertisement(
          remoteId: 'headphones',
          serviceUuids: [],
          manufacturerData: {
            0x004C: [1, 2],
          },
        ),
      ]);
      scanner.emit([herpAd(nodeB)]);
      async.flushMicrotasks();
      expect(directory.peers.map((p) => p.nodeId), [nodeB]);
      finish(async);
    });
  });

  test('accumulated scan batches expire departed peers', () {
    fakeAsync((async) {
      init(async);
      final clock = async.getClock(DateTime.utc(2026, 12, 8));
      discovery.start();
      async.flushMicrotasks();
      final bSeen = clock.now();
      scanner.emit([herpAd(nodeB, seenAt: bSeen)]);
      async.flushMicrotasks();
      expect(directory.peers.map((p) => p.nodeId), [nodeB]);

      // B leaves; every later batch still lists its last result.
      const nodeC = '33333333-3333-4333-8333-333333333333';
      for (var i = 0; i < 4; i++) {
        async.elapse(const Duration(seconds: 10));
        scanner.emit([
          herpAd(nodeB, seenAt: bSeen),
          herpAd(nodeC, remoteId: 'C', seenAt: clock.now()),
        ]);
        async.flushMicrotasks();
      }
      expect(directory.peers.map((p) => p.nodeId), [nodeC]);
      finish(async);
    });
  });

  test('scans without the Location check when Location is off', () {
    fakeAsync((async) {
      init(async);
      scanner.locationOff = true;
      discovery.start();
      async.flushMicrotasks();
      expect(scanner.checkLocationFlags, [true, false]);
      expect(scanner.isScanning, isTrue);
      expect(discovery.locationServicesOff, isTrue);
      expect(discovery.lastError, isNull);
      finish(async);
    });
  });

  test('reports a failed start and retries on the next watchdog tick', () {
    fakeAsync((async) {
      init(async);
      scanner.failNextStart = Exception('Bluetooth must be turned on');
      discovery.start();
      async.flushMicrotasks();
      expect(discovery.lastError, contains('Bluetooth must be turned on'));
      expect(scanner.isScanning, isFalse);
      async.elapse(const Duration(seconds: 15));
      expect(scanner.isScanning, isTrue);
      expect(discovery.lastError, isNull);
      finish(async);
    });
  });

  test('restarts a scan that something else stopped', () {
    fakeAsync((async) {
      init(async);
      discovery.start();
      async.flushMicrotasks();
      scanner.scanning = false; // e.g. a screen's dispose stopped the scan
      async.elapse(const Duration(seconds: 15));
      expect(scanner.starts, 2);
      expect(scanner.isScanning, isTrue);
      finish(async);
    });
  });

  test('restarts long scans and forgets stale peers', () {
    fakeAsync((async) {
      init(async);
      discovery.start();
      async.flushMicrotasks();
      scanner.emit([herpAd(nodeB)]);
      async.elapse(const Duration(seconds: 60));
      expect(scanner.stops, 1);
      expect(scanner.starts, 2);
      expect(directory.peers, isEmpty);
      expect(directory.prune(), 0, reason: 'already pruned by the watchdog');
      finish(async);
    });
  });

  test('stop releases the subscription, the timer and the scan', () {
    fakeAsync((async) {
      init(async);
      discovery.start();
      async.flushMicrotasks();
      expect(scanner.hasListener, isTrue);
      finish(async);
      expect(scanner.isScanning, isFalse);
      expect(discovery.isRunning, isFalse);
      // Results after stop change nothing.
      scanner.emit([herpAd(nodeB)]);
      async.flushMicrotasks();
      expect(directory.peers, isEmpty);
    });
  });
}
