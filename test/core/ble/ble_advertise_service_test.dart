import 'dart:typed_data';

import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_advertise_service.dart';
import 'package:herp_mobile/core/ble/ble_constants.dart';

import 'fake_gatt.dart';

void main() {
  late FakePeripheralDriver driver;
  late BleAdvertiseService service;

  setUp(() {
    driver = FakePeripheralDriver();
    service = BleAdvertiseService(driver);
  });

  void expectOneInstance() {
    expect(driver.advertisements, 1, reason: 'exactly one advertisement');
    expect(driver.services, 1, reason: 'exactly one HERP service');
    expect(driver.liveServices, 1, reason: 'and it is reachable');
  }

  test('repeated starts leave one advertisement and one service', () async {
    for (var i = 0; i < 3; i++) {
      expect(await service.start(nodeA), isNull);
    }
    expectOneInstance();
    expect(driver.starts, 1, reason: 'a healthy server is not restarted');
  });

  test('concurrent starts are serialized into one', () async {
    final results = await Future.wait([
      for (var i = 0; i < 4; i++) service.start(nodeA),
    ]);
    expect(results, everyElement(isNull));
    expectOneInstance();
    expect(driver.starts, 1);
  });

  test(
    'a forced restart replaces the old instance instead of adding one',
    () async {
      await service.start(nodeA);
      expect(await service.start(nodeA, restart: true), isNull);
      expectOneInstance();
      expect(driver.starts, 2);
    },
  );

  test('a new node ID is a genuine restart', () async {
    await service.start(nodeA);
    await service.start(nodeB);
    expectOneInstance();
    expect(driver.starts, 2);
  });

  test('start after stop serves again', () async {
    await service.start(nodeA);
    await service.stop();
    expect(driver.advertisements, 0);
    expect(driver.liveServices, 0);
    expect(await service.start(nodeA), isNull);
    expectOneInstance();
  });

  test('advertising stopped elsewhere is restarted, not stacked', () async {
    await service.start(nodeA);
    await driver.stop(); // e.g. a plugin user outside the service
    expect(await service.start(nodeA), isNull);
    expectOneInstance();
  });

  test('Bluetooth off then on rebuilds a reachable GATT server', () async {
    await service.start(nodeA);
    driver.turnBluetoothOff();
    expect(driver.liveServices, 0);

    expect(await service.start(nodeA), contains('Bluetooth is off'));
    expect(driver.starts, 1, reason: 'nothing is started while off');

    driver.turnBluetoothOn();
    expect(await service.start(nodeA, restart: true), isNull);
    expectOneInstance();
  });

  test('after Bluetooth returns a plain start also rebuilds', () async {
    await service.start(nodeA);
    driver.turnBluetoothOff();
    driver.turnBluetoothOn();
    // The plugin no longer reports advertising, so this is not a no-op.
    expect(await service.start(nodeA), isNull);
    expectOneInstance();
  });

  test('a failed start is reported, cleaned up and retried', () async {
    await service.start(nodeA);
    driver.throwOnNextStart = true;
    expect(
      await service.start(nodeA, restart: true),
      contains('BLE advertising failed'),
    );
    expect(driver.advertisements, 0);
    expect(driver.liveServices, 0);

    expect(await service.start(nodeA), isNull, reason: 'not mistaken healthy');
    expectOneInstance();
  });

  test('a non-ready start result is a failure, not success', () async {
    driver.nextStartState = PeripheralBluetoothState.turnedOff;
    expect(await service.start(nodeA), contains('Bluetooth is off'));
    expect(await service.start(nodeA), isNull);
    expectOneInstance();
  });

  test('asks for permission once, then only explains', () async {
    driver.permission = PeripheralBluetoothState.denied;
    for (var i = 0; i < 3; i++) {
      expect(await service.start(nodeA), contains('Allow HERP'));
    }
    expect(driver.permissionRequests, 1);
    expect(driver.starts, 0);

    driver.permission = PeripheralBluetoothState.granted; // via Settings
    expect(await service.start(nodeA), isNull);
    expectOneInstance();
  });

  test(
    'frame writes are only those on the HERP write characteristic',
    () async {
      final frames = <Uint8List>[];
      final sub = service.frameWrites.listen(frames.add);
      driver.writesController
        ..add(
          GattWrite(
            characteristicUuid: BleConstants.rxCharacteristicUuid.toUpperCase(),
            data: Uint8List.fromList([1]),
          ),
        )
        ..add(
          GattWrite(
            characteristicUuid: BleConstants.txCharacteristicUuid,
            data: Uint8List.fromList([2]),
          ),
        );
      await pumpEventQueue();
      expect(frames.map((f) => f.single), [1]);
      await sub.cancel();
    },
  );
}
