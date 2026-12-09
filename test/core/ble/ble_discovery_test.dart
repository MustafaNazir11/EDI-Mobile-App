import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_advertise_service.dart';
import 'package:herp_mobile/core/ble/ble_constants.dart';
import 'package:herp_mobile/core/ble/ble_permissions.dart';
import 'package:herp_mobile/core/ble/ble_scan_service.dart';
import 'package:herp_mobile/core/ble/discovered_herp_device.dart';
import 'package:herp_mobile/core/device/device_identity.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePermissionGateway implements BlePermissionGateway {
  _FakePermissionGateway({
    this.sdkInt = 34,
    this.locationEnabled = true,
    Map<Permission, PermissionStatus>? initialStatuses,
  }) : statuses =
           initialStatuses ??
           {
             Permission.bluetoothScan: PermissionStatus.granted,
             Permission.bluetoothConnect: PermissionStatus.granted,
             Permission.bluetoothAdvertise: PermissionStatus.granted,
             Permission.locationWhenInUse: PermissionStatus.granted,
           };

  int sdkInt;
  bool locationEnabled;
  Map<Permission, PermissionStatus> statuses;
  final List<List<Permission>> requestedBatches = [];
  bool openedSettings = false;

  @override
  bool get isAndroid => true;

  @override
  Future<int?> getAndroidSdkInt() async => sdkInt;

  @override
  Future<Map<Permission, PermissionStatus>> checkStatuses(
    List<Permission> permissions,
  ) async {
    return {
      for (final p in permissions) p: statuses[p] ?? PermissionStatus.denied,
    };
  }

  @override
  Future<Map<Permission, PermissionStatus>> requestPermissions(
    List<Permission> permissions,
  ) async {
    requestedBatches.add(List<Permission>.from(permissions));
    return {
      for (final p in permissions) p: statuses[p] ?? PermissionStatus.denied,
    };
  }

  @override
  Future<bool> isLocationServiceEnabled() async => locationEnabled;

  @override
  Future<bool> openAppSettingsPage() async {
    openedSettings = true;
    return true;
  }
}

class _FakeScannerGateway implements BleScannerGateway {
  final StreamController<List<BleScanObservation>> resultsController =
      StreamController<List<BleScanObservation>>.broadcast();
  final StreamController<bool> scanningController =
      StreamController<bool>.broadcast();
  final StreamController<BluetoothAdapterState> adapterController =
      StreamController<BluetoothAdapterState>.broadcast();

  final Map<String, String?> remoteIdToVerifiedNodeId = {};
  final List<String> verifyCalls = [];
  int startScanCalls = 0;
  int stopScanCalls = 0;
  bool? lastAndroidCheckLocationServices;
  Object? startScanError;
  bool pluginScanning = false;

  @override
  Stream<List<BleScanObservation>> get scanResults => resultsController.stream;

  @override
  Stream<bool> get isScanning => scanningController.stream;

  @override
  Stream<BluetoothAdapterState> get adapterState => adapterController.stream;

  void emitAdapterState(BluetoothAdapterState state) {
    adapterController.add(state);
  }

  void emitObservations(List<BleScanObservation> observations) {
    resultsController.add(observations);
  }

  void emitError(Object error) {
    resultsController.addError(error);
  }

  @override
  Future<void> startScan({required bool androidCheckLocationServices}) async {
    startScanCalls++;
    lastAndroidCheckLocationServices = androidCheckLocationServices;
    if (startScanError != null) {
      throw startScanError!;
    }
    pluginScanning = true;
    scanningController.add(true);
  }

  @override
  Future<void> stopScan() async {
    stopScanCalls++;
    pluginScanning = false;
    scanningController.add(false);
  }

  @override
  Future<String?> verifyNodeId(BleScanObservation observation) async {
    verifyCalls.add(observation.remoteId);
    return remoteIdToVerifiedNodeId[observation.remoteId];
  }

  Future<void> close() async {
    await resultsController.close();
    await scanningController.close();
    await adapterController.close();
  }
}

class _FakeAdvertiserGateway implements BleAdvertiserGateway {
  final StreamController<PeripheralState> stateController =
      StreamController<PeripheralState>.broadcast();
  final StreamController<Uint8List> dataController =
      StreamController<Uint8List>.broadcast();
  final StreamController<GattSubscription> subscriptionController =
      StreamController<GattSubscription>.broadcast();

  bool supported = true;
  bool bluetoothOn = true;
  bool active = false;
  bool confirmStart = true;
  Object? startError;
  int startCalls = 0;
  int stopCalls = 0;
  int gattRegistrations = 0;
  AdvertiseDataCore? lastAdvertiseData;
  AndroidAdvertiseSettings? lastAndroidSettings;
  GattServerSettings? lastGattServer;
  final List<(Uint8List, String?)> sentPayloads = [];

  @override
  bool get isAndroid => true;

  @override
  Future<bool> get isSupported async => supported;

  @override
  Future<bool> get isAdvertising async => active;

  @override
  Future<bool> get isBluetoothOn async => bluetoothOn;

  @override
  Stream<PeripheralState>? get onPeripheralStateChanged =>
      stateController.stream;

  @override
  Stream<Uint8List> get onDataReceived => dataController.stream;

  @override
  Stream<GattSubscription> get onCharacteristicSubscriptionChanged =>
      subscriptionController.stream;

  @override
  Future<PeripheralBluetoothState> start({
    required AdvertiseDataCore advertiseData,
    GattServerSettings? gattServer,
    AndroidAdvertiseSettings? androidSettings,
  }) async {
    startCalls++;
    lastAdvertiseData = advertiseData;
    lastAndroidSettings = androidSettings;
    lastGattServer = gattServer;
    if (startError != null) {
      throw startError!;
    }
    if (gattServer != null) {
      gattRegistrations++;
    }
    if (confirmStart) {
      active = true;
      stateController.add(PeripheralState.advertising);
      return PeripheralBluetoothState.ready;
    }
    active = false;
    return PeripheralBluetoothState.unknown;
  }

  @override
  Future<PeripheralBluetoothState> stop() async {
    stopCalls++;
    active = false;
    stateController.add(PeripheralState.idle);
    return PeripheralBluetoothState.ready;
  }

  @override
  Future<void> sendData(Uint8List data, {String? characteristicUuid}) async {
    sentPayloads.add((data, characteristicUuid));
  }

  Future<void> close() async {
    await stateController.close();
    await dataController.close();
    await subscriptionController.close();
  }
}

class _FixedIdentity implements DeviceIdentityProvider {
  _FixedIdentity(this.id);
  final String id;

  @override
  Future<String> getDeviceId() async => id;
}

BleScanObservation _herpObservation({
  required String remoteId,
  required String nodeId,
  int rssi = -55,
  bool includeServiceUuid = true,
  bool includeServiceData = true,
  String? advertisedName,
}) {
  return BleScanObservation(
    remoteId: remoteId,
    rssi: rssi,
    serviceUuids: includeServiceUuid
        ? [BleConstants.herpServiceUuid]
        : const [],
    serviceData: includeServiceData
        ? {
            BleConstants.herpServiceUuid:
                HerpDiscoveryCodec.encodeDiscoveryPayload(nodeId),
          }
        : const {},
    advertisedName: advertisedName,
  );
}

void main() {
  const localId = '11111111-1111-4111-8111-111111111111';
  const peerAId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  const peerBId = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('HerpDiscoveryCodec', () {
    test('encodes and decodes 11-byte token within legacy BLE limit', () {
      final payload = HerpDiscoveryCodec.encodeDiscoveryPayload(peerAId);
      expect(payload.length, BleConstants.discoveryPayloadLength);
      expect(payload.length, lessThanOrEqualTo(13));

      final prefix = HerpDiscoveryCodec.decodeTokenPrefixHex(payload);
      expect(prefix, 'aaaaaaaaaaaa4aaa');
      expect(HerpDiscoveryCodec.nodeIdMatchesPrefix(peerAId, prefix!), isTrue);
      expect(HerpDiscoveryCodec.nodeIdMatchesPrefix(peerBId, prefix), isFalse);
    });

    test('rejects invalid or wrong-length service data payloads', () {
      expect(HerpDiscoveryCodec.decodeTokenPrefixHex([1, 2, 3]), isNull);
      expect(
        HerpDiscoveryCodec.decodeTokenPrefixHex(List.filled(11, 0x00)),
        isNull,
      );
    });
  });

  group('BlePermissions', () {
    test(
      'Android 11 requests location permission and checks service',
      () async {
        final gateway = _FakePermissionGateway(
          sdkInt: 30,
          locationEnabled: false,
        );
        final permissions = BlePermissions(gateway: gateway);

        expect(await permissions.requiredPermissions(), [
          Permission.locationWhenInUse,
        ]);

        final result = await permissions.ensurePermissions();
        expect(result.state, BlePermissionState.locationServiceDisabled);

        gateway.locationEnabled = true;
        final ok = await permissions.ensurePermissions();
        expect(ok.isGranted, isTrue);
      },
    );

    test(
      'Android 12+ requests scan, connect, advertise without location',
      () async {
        final gateway = _FakePermissionGateway(
          sdkInt: 33,
          initialStatuses: {
            Permission.bluetoothScan: PermissionStatus.granted,
            Permission.bluetoothConnect: PermissionStatus.denied,
            Permission.bluetoothAdvertise: PermissionStatus.permanentlyDenied,
          },
        );
        final permissions = BlePermissions(gateway: gateway);

        expect(await permissions.requiredPermissions(), [
          Permission.bluetoothScan,
          Permission.bluetoothConnect,
          Permission.bluetoothAdvertise,
        ]);

        final result = await permissions.ensurePermissions();
        expect(result.state, BlePermissionState.permanentlyDenied);
      },
    );
  });

  group('BleScanService', () {
    late DateTime now;
    late _FakeScannerGateway scanner;
    late _FakePermissionGateway permGateway;
    late BleScanService scanService;

    setUp(() async {
      now = DateTime.utc(2026, 6, 1, 12, 0, 0);
      scanner = _FakeScannerGateway();
      permGateway = _FakePermissionGateway(sdkInt: 34);
      scanService = BleScanService(
        gateway: scanner,
        permissions: BlePermissions(gateway: permGateway),
        deviceIdentity: _FixedIdentity(localId),
        clock: () => now,
        staleTimeout: const Duration(seconds: 20),
        staleCleanupInterval: const Duration(seconds: 60),
      );
      scanner.emitAdapterState(BluetoothAdapterState.on);
      await Future<void>.delayed(Duration.zero);
    });

    tearDown(() async {
      await scanService.dispose();
      await scanner.close();
    });

    test(
      '1. same node ID discovered multiple times produces one device',
      () async {
        scanner.remoteIdToVerifiedNodeId['AA:BB:CC:00:00:01'] = peerAId;
        await scanService.startScan();

        scanner.emitObservations([
          _herpObservation(
            remoteId: 'AA:BB:CC:00:00:01',
            nodeId: peerAId,
            rssi: -60,
          ),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 10));

        now = now.add(const Duration(seconds: 5));
        scanner.emitObservations([
          _herpObservation(
            remoteId: 'AA:BB:CC:00:00:01',
            nodeId: peerAId,
            rssi: -48,
          ),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 10));

        expect(scanService.currentPeers, hasLength(1));
        expect(scanService.currentPeers.single.nodeId, peerAId);
        expect(scanService.currentPeers.single.rssi, -48);
        expect(scanService.currentPeers.single.lastSeen, now);
        // Verified once, not reconnected on every duplicate packet.
        expect(scanner.verifyCalls, ['AA:BB:CC:00:00:01']);
      },
    );

    test(
      '2. same node ID with rotated Bluetooth address updates existing device',
      () async {
        scanner.remoteIdToVerifiedNodeId['AA:BB:CC:00:00:01'] = peerAId;
        scanner.remoteIdToVerifiedNodeId['DD:EE:FF:00:00:99'] = peerAId;
        await scanService.startScan();

        scanner.emitObservations([
          _herpObservation(remoteId: 'AA:BB:CC:00:00:01', nodeId: peerAId),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 10));

        now = now.add(const Duration(seconds: 8));
        scanner.emitObservations([
          _herpObservation(
            remoteId: 'DD:EE:FF:00:00:99',
            nodeId: peerAId,
            rssi: -52,
          ),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 10));

        expect(scanService.currentPeers, hasLength(1));
        expect(scanService.currentPeers.single.nodeId, peerAId);
        expect(scanService.currentPeers.single.remoteId, 'DD:EE:FF:00:00:99');
        expect(scanService.currentPeers.single.lastSeen, now);
      },
    );

    test('3. different node IDs produce separate devices', () async {
      scanner.remoteIdToVerifiedNodeId['AA:00:00:00:00:01'] = peerAId;
      scanner.remoteIdToVerifiedNodeId['BB:00:00:00:00:02'] = peerBId;
      await scanService.startScan();

      scanner.emitObservations([
        _herpObservation(remoteId: 'AA:00:00:00:00:01', nodeId: peerAId),
        _herpObservation(remoteId: 'BB:00:00:00:00:02', nodeId: peerBId),
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(scanService.currentPeers.map((p) => p.nodeId).toSet(), {
        peerAId,
        peerBId,
      });
    });

    test(
      '4 & 5. stale devices are removed; rediscovered before timeout remain',
      () async {
        scanner.remoteIdToVerifiedNodeId['AA:00:00:00:00:01'] = peerAId;
        scanner.remoteIdToVerifiedNodeId['BB:00:00:00:00:02'] = peerBId;
        await scanService.startScan();

        scanner.emitObservations([
          _herpObservation(remoteId: 'AA:00:00:00:00:01', nodeId: peerAId),
          _herpObservation(remoteId: 'BB:00:00:00:00:02', nodeId: peerBId),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 10));

        // Advance 15s and refresh peer A only (before 20s timeout).
        now = now.add(const Duration(seconds: 15));
        scanner.emitObservations([
          _herpObservation(remoteId: 'AA:00:00:00:00:01', nodeId: peerAId),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 10));

        // Advance another 10s (total 25s since peer B, 10s since peer A).
        now = now.add(const Duration(seconds: 10));
        scanService.pruneStaleDevices();

        expect(scanService.currentPeers, hasLength(1));
        expect(scanService.currentPeers.single.nodeId, peerAId);
      },
    );

    test('6 & 7. non-HERP and name-only HERP devices are rejected', () async {
      scanner.remoteIdToVerifiedNodeId['FF:FF:FF:00:00:01'] = null;
      await scanService.startScan();

      scanner.emitObservations([
        // Random nearby BLE device
        const BleScanObservation(
          remoteId: '12:34:56:78:9A:BC',
          rssi: -40,
          serviceUuids: ['0000180d-0000-1000-8000-00805f9b34fb'],
          serviceData: {},
          advertisedName: 'Fitness Band',
        ),
        // Name contains HERP, but no HERP service UUID or valid token
        const BleScanObservation(
          remoteId: 'DE:AD:BE:EF:00:01',
          rssi: -42,
          serviceUuids: [],
          serviceData: {},
          advertisedName: 'HERP-Fake-Device',
        ),
        // Advertises service UUID but fails GATT node-ID verification
        const BleScanObservation(
          remoteId: 'FF:FF:FF:00:00:01',
          rssi: -50,
          serviceUuids: [BleConstants.herpServiceUuid],
          serviceData: {},
        ),
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(scanService.currentPeers, isEmpty);
      // Name-only device never even triggers GATT verification.
      expect(scanner.verifyCalls, ['FF:FF:FF:00:00:01']);
    });

    test('8. local device is never displayed as a peer', () async {
      scanner.remoteIdToVerifiedNodeId['AA:11:11:11:11:11'] = localId;
      await scanService.startScan();

      scanner.emitObservations([
        _herpObservation(remoteId: 'AA:11:11:11:11:11', nodeId: localId),
        // Even without service data, GATT returning localId is filtered out.
        const BleScanObservation(
          remoteId: 'AA:11:11:11:11:11',
          rssi: -30,
          serviceUuids: [BleConstants.herpServiceUuid],
          serviceData: {},
        ),
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(scanService.currentPeers, isEmpty);
    });

    test(
      'preserves verified identity when later packet lacks serviceData',
      () async {
        scanner.remoteIdToVerifiedNodeId['AA:00:00:00:00:01'] = peerAId;
        await scanService.startScan();

        scanner.emitObservations([
          _herpObservation(remoteId: 'AA:00:00:00:00:01', nodeId: peerAId),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 10));

        now = now.add(const Duration(seconds: 4));
        scanner.emitObservations([
          const BleScanObservation(
            remoteId: 'AA:00:00:00:00:01',
            rssi: -51,
            serviceUuids: [BleConstants.herpServiceUuid],
            serviceData: {},
          ),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 10));

        expect(scanService.currentPeers, hasLength(1));
        expect(scanService.currentPeers.single.nodeId, peerAId);
        expect(scanService.currentPeers.single.lastSeen, now);
      },
    );

    test('9. scan errors are surfaced cleanly in stateStream', () async {
      final states = <BleDiscoveryState>[];
      final sub = scanService.stateStream.listen(states.add);
      await scanService.startScan();

      scanner.emitError(Exception('hardware scan failure'));
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(states.any((s) => s.status == BleDiscoveryStatus.error), isTrue);
      expect(
        scanService.currentState.errorMessage,
        contains('hardware scan failure'),
      );
      await sub.cancel();
    });

    test(
      '10. Bluetooth OFF/ON recovery restarts continuous scanning',
      () async {
        await scanService.startScan();
        expect(scanner.startScanCalls, 1);

        scanner.emitAdapterState(BluetoothAdapterState.off);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(
          scanService.currentState.status,
          BleDiscoveryStatus.pausedBluetoothOff,
        );
        expect(scanner.stopScanCalls, 1);

        scanner.emitAdapterState(BluetoothAdapterState.on);
        await Future<void>.delayed(
          BleConstants.bluetoothRecoveryDelay +
              const Duration(milliseconds: 150),
        );
        expect(scanner.startScanCalls, 2);
        expect(scanService.currentState.status, BleDiscoveryStatus.scanning);
      },
    );

    test(
      'scan PlatformException stack traces are sanitized and cleared on stop',
      () async {
        scanner.startScanError = PlatformException(
          code: 'error',
          stacktrace:
              'java.lang.IllegalStateException\n\tat android.bluetooth.le.Scan',
        );
        await expectLater(
          scanService.startScan(),
          throwsA(isA<PlatformException>()),
        );

        expect(scanService.currentState.status, BleDiscoveryStatus.error);
        expect(scanService.currentState.errorMessage, isNotNull);
        expect(
          scanService.currentState.errorMessage,
          isNot(contains('PlatformException')),
        );
        expect(
          scanService.currentState.errorMessage,
          isNot(contains('java.lang')),
        );

        await scanService.stopScan();
        expect(scanService.currentState.status, BleDiscoveryStatus.idle);
        expect(scanService.currentState.errorMessage, isNull);
      },
    );
  });

  group('BleAdvertiseService & Persistent Identity', () {
    late _FakeAdvertiserGateway advertiserGateway;
    late _FakePermissionGateway permGateway;
    late BleAdvertiseService advertiseService;

    setUp(() {
      advertiserGateway = _FakeAdvertiserGateway();
      permGateway = _FakePermissionGateway(sdkInt: 34);
      advertiseService = BleAdvertiseService(
        gateway: advertiserGateway,
        deviceIdentity: PersistentDeviceIdentityProvider(),
        permissions: BlePermissions(gateway: permGateway),
      );
    });

    tearDown(() async {
      await advertiseService.dispose();
      await advertiserGateway.close();
    });

    test('11. starting advertising twice does not register duplicate GATT services', () async {
      await advertiseService.startAdvertising();
      await advertiseService.startAdvertising();

      expect(advertiserGateway.startCalls, 1);
      expect(advertiserGateway.gattRegistrations, 1);

      // Verify connectable: true and compact scan response without device name.
      final settings = advertiserGateway.lastAndroidSettings!;
      expect(settings.advertiseSettings?.connectable, isTrue);
      expect(settings.advertiseResponseData?.includeDeviceName, isFalse);
      expect(
        settings.advertiseResponseData?.serviceDataUuid,
        BleConstants.herpServiceUuid,
      );
      expect(
        settings.advertiseResponseData?.serviceData?.length,
        BleConstants.discoveryPayloadLength,
      );

      // Verify Member 3 RX characteristic + node identity characteristic exist.
      final charUuids = advertiserGateway
          .lastGattServer!
          .effectiveCharacteristics
          .map((c) => c.uuid.toLowerCase())
          .toSet();
      expect(charUuids, contains(BleConstants.sosRxCharacteristicUuid));
      expect(charUuids, contains(BleConstants.nodeIdentityCharacteristicUuid));
    });

    test(
      '12. advertising status updates reflect actual plugin state',
      () async {
        final statuses = <BleAdvertiseStatus>[];
        final sub = advertiseService.statusStream.listen(statuses.add);

        advertiserGateway.confirmStart = false;
        final failMsg = await advertiseService.startAdvertising();
        expect(failMsg, contains('did not confirm'));
        expect(advertiseService.currentStatus.isAdvertising, isFalse);

        advertiserGateway.confirmStart = true;
        await advertiseService.startAdvertising();
        expect(advertiseService.currentStatus.isAdvertising, isTrue);

        // Subscribing to nodeIdentityCharacteristicUuid pushes full UUID v4.
        advertiserGateway.subscriptionController.add(
          const GattSubscription(
            characteristicUuid: BleConstants.nodeIdentityCharacteristicUuid,
            subscribed: true,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(advertiserGateway.sentPayloads, hasLength(1));
        final pushedId = utf8.decode(advertiserGateway.sentPayloads.single.$1);
        expect(isUuid(pushedId), isTrue);
        expect(
          advertiserGateway.sentPayloads.single.$2,
          BleConstants.nodeIdentityCharacteristicUuid,
        );

        await advertiseService.stopAdvertising();
        expect(advertiseService.currentStatus.isAdvertising, isFalse);
        expect(statuses.last.isAdvertising, isFalse);
        await sub.cancel();
      },
    );

    test('10b. advertising recovers automatically when Bluetooth turns OFF then ON', () async {
      await advertiseService.startAdvertising();
      expect(advertiserGateway.startCalls, 1);

      advertiserGateway.bluetoothOn = false;
      advertiserGateway.active = false;
      advertiserGateway.stateController.add(PeripheralState.poweredOff);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(advertiseService.currentStatus.isAdvertising, isFalse);

      advertiserGateway.bluetoothOn = true;
      advertiserGateway.stateController.add(PeripheralState.idle);
      await Future<void>.delayed(
        BleConstants.bluetoothRecoveryDelay + const Duration(milliseconds: 150),
      );
      expect(advertiserGateway.startCalls, 2);
      expect(advertiseService.currentStatus.isAdvertising, isTrue);
    });

    test('13. node ID remains unchanged across service restarts', () async {
      final prefs = await SharedPreferences.getInstance();
      final provider1 = PersistentDeviceIdentityProvider(
        preferences: () async => prefs,
      );
      final service1 = BleAdvertiseService(
        gateway: advertiserGateway,
        deviceIdentity: provider1,
        permissions: BlePermissions(gateway: permGateway),
      );
      final id1 = await service1.getLocalNodeId();
      await service1.dispose();

      // Simulate restart with a fresh provider & service reading same storage.
      final provider2 = PersistentDeviceIdentityProvider(
        preferences: () async => prefs,
      );
      final service2 = BleAdvertiseService(
        gateway: advertiserGateway,
        deviceIdentity: provider2,
        permissions: BlePermissions(gateway: permGateway),
      );
      final id2 = await service2.getLocalNodeId();
      await service2.dispose();

      expect(id2, id1);
      expect(isUuid(id2), isTrue);
    });

    test('14. PlatformException NullPointerException is sanitized and cleared on retry', () async {
      advertiserGateway.startError = PlatformException(
        code: 'error',
        message: null,
        details: null,
        stacktrace:
            'java.lang.NullPointerException\n'
            '\tat dev.steenbakker.flutter_ble_peripheral.FlutterBlePeripheralManager.start(FlutterBlePeripheralManager.kt:171)',
      );

      final failMsg = await advertiseService.startAdvertising();
      expect(advertiseService.currentStatus.isAdvertising, isFalse);
      expect(advertiseService.currentStatus.error, isNotNull);
      expect(failMsg, isNot(contains('PlatformException')));
      expect(failMsg, isNot(contains('NullPointerException')));
      expect(failMsg, isNot(contains('FlutterBlePeripheralManager')));
      expect(advertiseService.currentStatus.error, failMsg);

      // Retry succeeds -> error clears and advertising becomes active.
      advertiserGateway.startError = null;
      await advertiseService.startAdvertising();
      expect(advertiseService.currentStatus.isAdvertising, isTrue);
      expect(advertiseService.currentStatus.error, isNull);
    });

    test(
      '15. unsupported advertiser readiness skips plugin start without NPE',
      () async {
        final unsupportedService = BleAdvertiseService(
          gateway: advertiserGateway,
          deviceIdentity: PersistentDeviceIdentityProvider(),
          permissions: BlePermissions(gateway: permGateway),
          prepareAdvertiser: () async => BleAdvertiseReadiness.unsupported,
        );

        final msg = await unsupportedService.startAdvertising();
        expect(advertiserGateway.startCalls, 0);
        expect(unsupportedService.currentStatus.isAdvertising, isFalse);
        expect(
          unsupportedService.currentStatus.peripheralState,
          PeripheralState.unsupported,
        );
        expect(msg, contains('not supported'));

        await unsupportedService.dispose();
      },
    );
  });
}
