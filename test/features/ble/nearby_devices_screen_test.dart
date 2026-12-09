import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_advertise_service.dart';
import 'package:herp_mobile/core/ble/ble_connection_service.dart';
import 'package:herp_mobile/core/ble/ble_constants.dart';
import 'package:herp_mobile/core/ble/ble_permissions.dart';
import 'package:herp_mobile/core/ble/ble_scan_service.dart';
import 'package:herp_mobile/core/ble/discovered_herp_device.dart';
import 'package:herp_mobile/core/device/device_identity.dart';
import 'package:herp_mobile/features/ble/screens/nearby_devices_screen.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';
import 'package:permission_handler/permission_handler.dart';

class _TestPermissionGateway implements BlePermissionGateway {
  _TestPermissionGateway({this.granted = true, this.permanentlyDenied = false});

  bool granted;
  bool permanentlyDenied;

  @override
  bool get isAndroid => true;

  @override
  Future<int?> getAndroidSdkInt() async => 34;

  @override
  Future<Map<Permission, PermissionStatus>> checkStatuses(
    List<Permission> permissions,
  ) async {
    final status = granted
        ? PermissionStatus.granted
        : (permanentlyDenied
              ? PermissionStatus.permanentlyDenied
              : PermissionStatus.denied);
    return {for (final p in permissions) p: status};
  }

  @override
  Future<Map<Permission, PermissionStatus>> requestPermissions(
    List<Permission> permissions,
  ) => checkStatuses(permissions);

  @override
  Future<bool> isLocationServiceEnabled() async => true;

  @override
  Future<bool> openAppSettingsPage() async => true;
}

class _TestScannerGateway implements BleScannerGateway {
  final resultsController =
      StreamController<List<BleScanObservation>>.broadcast();
  final scanningController = StreamController<bool>.broadcast();
  final adapterController = StreamController<BluetoothAdapterState>.broadcast();

  final Map<String, String?> verifiedIds = {};

  @override
  Stream<List<BleScanObservation>> get scanResults => resultsController.stream;

  @override
  Stream<bool> get isScanning => scanningController.stream;

  @override
  Stream<BluetoothAdapterState> get adapterState => adapterController.stream;

  @override
  Future<void> startScan({required bool androidCheckLocationServices}) async {
    scanningController.add(true);
  }

  @override
  Future<void> stopScan() async {
    scanningController.add(false);
  }

  @override
  Future<String?> verifyNodeId(BleScanObservation observation) async =>
      verifiedIds[observation.remoteId];

  Future<void> close() async {
    await resultsController.close();
    await scanningController.close();
    await adapterController.close();
  }
}

class _TestAdvertiserGateway implements BleAdvertiserGateway {
  final stateController = StreamController<PeripheralState>.broadcast();
  final dataController = StreamController<Uint8List>.broadcast();
  final subController = StreamController<GattSubscription>.broadcast();
  bool active = false;
  Object? startError;

  @override
  bool get isAndroid => true;

  @override
  Future<bool> get isSupported async => true;

  @override
  Future<bool> get isAdvertising async => active;

  @override
  Future<bool> get isBluetoothOn async => true;

  @override
  Stream<PeripheralState>? get onPeripheralStateChanged =>
      stateController.stream;

  @override
  Stream<Uint8List> get onDataReceived => dataController.stream;

  @override
  Stream<GattSubscription> get onCharacteristicSubscriptionChanged =>
      subController.stream;

  @override
  Future<PeripheralBluetoothState> start({
    required AdvertiseDataCore advertiseData,
    GattServerSettings? gattServer,
    AndroidAdvertiseSettings? androidSettings,
  }) async {
    if (startError != null) {
      throw startError!;
    }
    active = true;
    stateController.add(PeripheralState.advertising);
    return PeripheralBluetoothState.ready;
  }

  @override
  Future<PeripheralBluetoothState> stop() async {
    active = false;
    stateController.add(PeripheralState.idle);
    return PeripheralBluetoothState.ready;
  }

  @override
  Future<void> sendData(Uint8List data, {String? characteristicUuid}) async {}

  Future<void> close() async {
    await stateController.close();
    await dataController.close();
    await subController.close();
  }
}

class _FixedIdentity implements DeviceIdentityProvider {
  _FixedIdentity(this.id);
  final String id;

  @override
  Future<String> getDeviceId() async => id;
}

class _RecordingConnectionService extends BleConnectionService {
  final List<(String remoteId, SosMessage sos)> calls = [];

  @override
  Future<String> sendSosMessage(BluetoothDevice device, SosMessage sos) async {
    calls.add((device.remoteId.str, sos));
    return 'SOS write completed. Remote receipt is not confirmed.';
  }
}

void main() {
  const localId = '11111111-1111-4111-8111-111111111111';
  const peerId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  const peerBId = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';

  testWidgets(
    'displays verified HERP peers, live scan/advertise status, and handles BT off',
    (tester) async {
      final scannerGateway = _TestScannerGateway();
      final advertiserGateway = _TestAdvertiserGateway();
      final permissions = BlePermissions(gateway: _TestPermissionGateway());
      final identity = _FixedIdentity(localId);

      final scanService = BleScanService(
        gateway: scannerGateway,
        permissions: permissions,
        deviceIdentity: identity,
        staleCleanupInterval: const Duration(minutes: 5),
      );
      final advertiseService = BleAdvertiseService(
        gateway: advertiserGateway,
        permissions: permissions,
        deviceIdentity: identity,
      );

      scannerGateway.adapterController.add(BluetoothAdapterState.on);
      scannerGateway.verifiedIds['AA:BB:CC:DD:EE:01'] = peerId;

      await tester.pumpWidget(
        MaterialApp(
          home: NearbyDevicesScreen(
            scanService: scanService,
            advertiseService: advertiseService,
            permissions: permissions,
            deviceIdentity: identity,
          ),
        ),
      );
      // Let async init + streams settle without blocking on LinearProgressIndicator.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Bluetooth is enabled'), findsOneWidget);
      expect(find.text('This node: HERP-11111111'), findsOneWidget);
      expect(find.text('Discovery: Scanning continuously'), findsOneWidget);
      expect(
        find.textContaining('Advertising active as HERP-11111111'),
        findsOneWidget,
      );

      scannerGateway.resultsController.add([
        BleScanObservation(
          remoteId: 'AA:BB:CC:DD:EE:01',
          rssi: -52,
          serviceUuids: const [BleConstants.herpServiceUuid],
          serviceData: {
            BleConstants.herpServiceUuid:
                HerpDiscoveryCodec.encodeDiscoveryPayload(peerId),
          },
        ),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Discovered HERP peers (1)'), findsOneWidget);
      expect(find.text('HERP-AAAAAAAA'), findsOneWidget);
      expect(find.textContaining(peerId), findsOneWidget);

      // Bluetooth turns OFF -> UI shows disabled/paused state.
      scannerGateway.adapterController.add(BluetoothAdapterState.off);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Bluetooth is not ready'), findsOneWidget);
      expect(find.text('Discovery: Paused (Bluetooth off)'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(() async {
        await scanService.dispose();
        await advertiseService.dispose();
        await scannerGateway.close();
        await advertiserGateway.close();
      });
    },
  );

  testWidgets(
    'forwarding skips peers whose verified nodeId is already in SOS route',
    (tester) async {
      final scannerGateway = _TestScannerGateway();
      final advertiserGateway = _TestAdvertiserGateway();
      final connectionService = _RecordingConnectionService();
      final permissions = BlePermissions(gateway: _TestPermissionGateway());
      final identity = _FixedIdentity(localId);

      final scanService = BleScanService(
        gateway: scannerGateway,
        permissions: permissions,
        deviceIdentity: identity,
        staleCleanupInterval: const Duration(minutes: 5),
      );
      final advertiseService = BleAdvertiseService(
        gateway: advertiserGateway,
        permissions: permissions,
        deviceIdentity: identity,
      );

      scannerGateway.adapterController.add(BluetoothAdapterState.on);
      scannerGateway.verifiedIds['AA:BB:CC:DD:EE:01'] = peerId;
      scannerGateway.verifiedIds['AA:BB:CC:DD:EE:02'] = peerBId;

      await tester.pumpWidget(
        MaterialApp(
          home: NearbyDevicesScreen(
            scanService: scanService,
            advertiseService: advertiseService,
            connectionService: connectionService,
            permissions: permissions,
            deviceIdentity: identity,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      scannerGateway.resultsController.add([
        BleScanObservation(
          remoteId: 'AA:BB:CC:DD:EE:01',
          rssi: -55,
          serviceUuids: const [BleConstants.herpServiceUuid],
          serviceData: {
            BleConstants.herpServiceUuid:
                HerpDiscoveryCodec.encodeDiscoveryPayload(peerId),
          },
          device: BluetoothDevice.fromId('AA:BB:CC:DD:EE:01'),
        ),
        BleScanObservation(
          remoteId: 'AA:BB:CC:DD:EE:02',
          rssi: -60,
          serviceUuids: const [BleConstants.herpServiceUuid],
          serviceData: {
            BleConstants.herpServiceUuid:
                HerpDiscoveryCodec.encodeDiscoveryPayload(peerBId),
          },
          device: BluetoothDevice.fromId('AA:BB:CC:DD:EE:02'),
        ),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Incoming SOS originated from peerId -> forwarding must skip peerId
      // and send only to peerBId.
      final incoming = SosMessage(
        id: 'sos-forward-check',
        originDeviceId: peerId,
        createdAt: DateTime.utc(2026, 6, 1, 12, 0),
        category: 'Medical',
        description: 'Need help',
        route: const [peerId],
      );
      advertiserGateway.dataController.add(
        Uint8List.fromList(utf8.encode(incoming.encode())),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(connectionService.calls, hasLength(1));
      expect(connectionService.calls.single.$1, 'AA:BB:CC:DD:EE:02');
      expect(connectionService.calls.single.$2.route, [peerId, localId]);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(() async {
        await scanService.dispose();
        await advertiseService.dispose();
        await scannerGateway.close();
        await advertiserGateway.close();
      });
    },
  );

  testWidgets(
    'shows rationale and Open App Settings when permission permanently denied',
    (tester) async {
      final scannerGateway = _TestScannerGateway();
      final advertiserGateway = _TestAdvertiserGateway();
      final permissions = BlePermissions(
        gateway: _TestPermissionGateway(
          granted: false,
          permanentlyDenied: true,
        ),
      );
      final identity = _FixedIdentity(localId);

      final scanService = BleScanService(
        gateway: scannerGateway,
        permissions: permissions,
        deviceIdentity: identity,
        staleCleanupInterval: const Duration(minutes: 5),
      );
      final advertiseService = BleAdvertiseService(
        gateway: advertiserGateway,
        permissions: permissions,
        deviceIdentity: identity,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: NearbyDevicesScreen(
            scanService: scanService,
            advertiseService: advertiseService,
            permissions: permissions,
            deviceIdentity: identity,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Bluetooth Permission Required'), findsOneWidget);
      expect(find.text('Open App Settings'), findsOneWidget);
      expect(find.text('Grant Permissions'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(() async {
        await scanService.dispose();
        await advertiseService.dispose();
        await scannerGateway.close();
        await advertiserGateway.close();
      });
    },
  );

  testWidgets(
    'separates discovery and advertising status, hides raw stack traces, and clears error on retry',
    (tester) async {
      final scannerGateway = _TestScannerGateway();
      final advertiserGateway = _TestAdvertiserGateway()
        ..startError = PlatformException(
          code: 'error',
          message: null,
          details: null,
          stacktrace:
              'java.lang.NullPointerException\n'
              '\tat dev.steenbakker.flutter_ble_peripheral.FlutterBlePeripheralManager.start(FlutterBlePeripheralManager.kt:171)',
        );
      final permissions = BlePermissions(gateway: _TestPermissionGateway());
      final identity = _FixedIdentity(localId);

      final scanService = BleScanService(
        gateway: scannerGateway,
        permissions: permissions,
        deviceIdentity: identity,
        staleCleanupInterval: const Duration(minutes: 5),
      );
      final advertiseService = BleAdvertiseService(
        gateway: advertiserGateway,
        permissions: permissions,
        deviceIdentity: identity,
      );

      scannerGateway.adapterController.add(BluetoothAdapterState.on);

      await tester.pumpWidget(
        MaterialApp(
          home: NearbyDevicesScreen(
            scanService: scanService,
            advertiseService: advertiseService,
            permissions: permissions,
            deviceIdentity: identity,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Discovery continues cleanly while advertising shows separate Failed status
      // and a short user-friendly error message without raw Java stack traces.
      expect(find.text('Discovery: Scanning continuously'), findsOneWidget);
      expect(find.text('Searching for nearby HERP devices.'), findsOneWidget);
      expect(find.text('Advertising: Failed'), findsOneWidget);
      expect(find.textContaining('PlatformException'), findsNothing);
      expect(find.textContaining('NullPointerException'), findsNothing);
      expect(find.textContaining('FlutterBlePeripheralManager'), findsNothing);
      expect(
        find.textContaining('BLE advertising could not be started'),
        findsOneWidget,
      );

      // Retrying advertising after resolving the failure clears the error.
      advertiserGateway.startError = null;
      await tester.tap(find.text('Start Advertising'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Advertising: Active'), findsOneWidget);
      expect(find.text('Advertising: Failed'), findsNothing);
      expect(
        find.textContaining('BLE advertising could not be started'),
        findsNothing,
      );

      // Scan error clears cleanly when scanning is stopped.
      scannerGateway.resultsController.addError(
        PlatformException(
          code: 'error',
          stacktrace: 'java.lang.RuntimeException\n\tat scan()',
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Discovery: Failed'), findsOneWidget);
      expect(find.textContaining('RuntimeException'), findsNothing);

      await tester.ensureVisible(find.text('Stop scan'));
      await tester.pump();
      await tester.tap(find.text('Stop scan'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
      expect(find.text('Discovery: Stopped'), findsOneWidget);
      expect(find.text('Discovery: Failed'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.runAsync(() async {
        await scanService.dispose();
        await advertiseService.dispose();
        await scannerGateway.close();
        await advertiserGateway.close();
      });
    },
  );
}
