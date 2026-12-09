import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_advertise_service.dart';
import 'package:herp_mobile/core/ble/ble_connection_service.dart';
import 'package:herp_mobile/core/ble/ble_constants.dart';
import 'package:herp_mobile/core/ble/ble_permissions.dart';
import 'package:herp_mobile/core/ble/ble_transport_service.dart';
import 'package:herp_mobile/core/device/device_identity.dart';
import 'package:herp_mobile/core/storage/partial_transfer_store.dart';
import 'package:herp_mobile/features/ble/screens/nearby_devices_screen.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../core/ble/fake_gatt.dart';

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
  const localId = nodeA;
  const peerId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  const peerBId = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';

  late FakeServerPort server;
  late FakeScanner scanner;
  late BleTransportService transport;
  late FakePeripheralDriver driver;
  late _RecordingConnectionService connection;

  // Built inside each test body: futures created in setUp belong to the real
  // zone, and the widget tester's fake time would never run them.
  void init() {
    server = FakeServerPort();
    scanner = FakeScanner();
    transport = BleTransportService(
      server: server,
      scanner: scanner,
      connector: FakeGattConnector((_, _) => throw StateError('unused')),
      store: InMemoryPartialTransferStore(),
      nodeId: () async => localId,
    );
    driver = FakePeripheralDriver();
    connection = _RecordingConnectionService();
  }

  Widget screen({_TestPermissionGateway? permissions}) => NearbyDevicesScreen(
    transport: transport,
    advertiseService: BleAdvertiseService(driver),
    connectionService: connection,
    permissions: BlePermissions(
      gateway: permissions ?? _TestPermissionGateway(),
    ),
    deviceIdentity: _FixedIdentity(localId),
  );

  Future<void> startTransport(WidgetTester tester) async {
    transport.start();
    await tester.pump();
    expect(transport.status.value.state, BleTransportState.running);
  }

  Future<void> stopTransport(WidgetTester tester) async {
    transport.stop(); // cancels the watchdog timer before the test ends
    await tester.pump();
  }

  testWidgets('opening and closing the screen leaves the transport running', (
    tester,
  ) async {
    init();
    await startTransport(tester);

    for (var visit = 0; visit < 3; visit++) {
      await tester.pumpWidget(MaterialApp(home: screen()));
      await tester.pump();
      expect(find.text('BLE relay: Running'), findsOneWidget);
      expect(driver.writesController.hasListener, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(driver.writesController.hasListener, isFalse);
    }

    expect(transport.status.value.state, BleTransportState.running);
    expect(server.stops, 0, reason: 'the screen never stops advertising');
    expect(server.advertising, isTrue);
    expect(server.hasWriteListener, isTrue, reason: 'still receiving');
    expect(scanner.stops, 0, reason: 'the screen never stops the scan');
    expect(scanner.isScanning, isTrue);
    expect(scanner.hasListener, isTrue);

    await stopTransport(tester);
  });

  testWidgets('offers no scan or advertising controls', (tester) async {
    init();
    await startTransport(tester);
    await tester.pumpWidget(MaterialApp(home: screen()));
    await tester.pump();
    for (final label in [
      'Start scan',
      'Stop scan',
      'Start Advertising',
      'Stop Advertising',
    ]) {
      expect(find.text(label), findsNothing);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await stopTransport(tester);
  });

  testWidgets('lists peers from the transport as discovery changes', (
    tester,
  ) async {
    init();
    await startTransport(tester);
    await tester.pumpWidget(MaterialApp(home: screen()));
    await tester.pump();
    expect(find.text('Discovered HERP peers (0)'), findsOneWidget);

    scanner.emit([
      herpAd(peerId, remoteId: 'AA:BB:CC:DD:EE:01'),
      herpAd(localId, remoteId: 'AA:BB:CC:DD:EE:99'), // this phone
    ]);
    await tester.pump(); // scan batch reaches the directory
    await tester.pump(); // its change notice rebuilds the screen
    expect(find.text('Discovered HERP peers (1)'), findsOneWidget);
    expect(find.text('HERP-AAAAAAAA'), findsOneWidget);
    expect(find.text('This node: HERP-11111111'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await stopTransport(tester);
  });

  testWidgets('forwarding skips peers whose node ID is already in the route', (
    tester,
  ) async {
    init();
    await startTransport(tester);
    await tester.pumpWidget(MaterialApp(home: screen()));
    await tester.pump();

    scanner.emit([
      herpAd(peerId, remoteId: 'AA:BB:CC:DD:EE:01'),
      herpAd(peerBId, remoteId: 'AA:BB:CC:DD:EE:02'),
    ]);
    await tester.pump();

    // Incoming SOS originated from peerId: forward only to peerBId.
    final incoming = SosMessage(
      id: 'sos-forward-check',
      originDeviceId: peerId,
      createdAt: DateTime.utc(2026, 6, 1, 12, 0),
      category: 'Medical',
      description: 'Need help',
      route: const [peerId],
    );
    driver.writesController.add(
      GattWrite(
        characteristicUuid: BleConstants.rxCharacteristicUuid,
        data: Uint8List.fromList(utf8.encode(incoming.encode())),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(connection.calls, hasLength(1));
    expect(connection.calls.single.$1, 'AA:BB:CC:DD:EE:02');
    expect(connection.calls.single.$2.route, [peerId, localId]);

    await tester.pumpWidget(const SizedBox.shrink());
    await stopTransport(tester);
  });

  testWidgets(
    'shows rationale and Open App Settings when permission permanently denied',
    (tester) async {
      init();
      await tester.pumpWidget(
        MaterialApp(
          home: screen(
            permissions: _TestPermissionGateway(
              granted: false,
              permanentlyDenied: true,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Bluetooth Permission Required'), findsOneWidget);
      expect(find.text('Open App Settings'), findsOneWidget);
      expect(find.text('Grant Permissions'), findsOneWidget);
      expect(transport.status.value.state, BleTransportState.stopped);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
