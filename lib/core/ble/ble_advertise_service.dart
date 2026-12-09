import 'dart:async';
import 'dart:developer';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';

import 'ble_constants.dart';
import 'ble_peer_directory.dart';

/// The receiving side of the BLE transport (this phone as GATT server).
abstract interface class GattServerPort {
  /// Advertises [nodeId] and serves the HERP GATT service. Returns null on
  /// success, otherwise a message telling the user what to fix. Does nothing
  /// when already serving [nodeId], unless [restart] forces a fresh
  /// advertisement and GATT server.
  Future<String?> start(String nodeId, {bool restart = false});

  Future<void> stop();

  /// Bytes written to the HERP write characteristic, in arrival order.
  Stream<Uint8List> get frameWrites;

  /// Notifies [frame] to every subscribed sender. Throws when none is.
  Future<void> notify(Uint8List frame);
}

/// The calls [BleAdvertiseService] needs from flutter_ble_peripheral.
abstract interface class PeripheralDriver {
  Future<bool> get isSupported;
  Future<PeripheralBluetoothState> hasPermission();
  Future<PeripheralBluetoothState> requestPermission();
  Future<bool> get isBluetoothOn;

  /// Whether the plugin is advertising (or serving a connected central).
  Future<bool> get isAdvertising;

  /// Starts one advertisement and adds the HERP service to the GATT server.
  /// The plugin does not undo an earlier start: calling this twice leaves
  /// two advertisements and two HERP services. Returns
  /// [PeripheralBluetoothState.ready] only once advertising has started.
  Future<PeripheralBluetoothState> start(String nodeId);

  /// Stops the latest advertisement and closes the GATT server.
  Future<void> stop();

  Stream<GattWrite> get writes;
  Future<void> sendData(Uint8List data);
}

/// The one owner of this phone's HERP advertisement and GATT server.
///
/// Starts and stops run one at a time. A start while already serving the
/// same node ID is a no-op; any genuine (re)start first stops the plugin,
/// which releases the old advertisement and closes the old GATT server, so
/// exactly one advertisement and one HERP service exist afterwards. That
/// also replaces a GATT server left unusable by Bluetooth being turned off.
class BleAdvertiseService implements GattServerPort {
  @visibleForTesting
  BleAdvertiseService(this._driver);

  /// The app-wide instance; the plugin is a singleton, so there is one owner.
  static final BleAdvertiseService shared = BleAdvertiseService(
    FlutterBlePeripheralDriver(),
  );

  final PeripheralDriver _driver;

  // Node ID of the advertisement this service started and has not stopped.
  String? _serving;
  bool _askedPermission = false;
  Future<void> _tail = Future.value();

  Future<T> _serialized<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// Incoming bytes on any HERP characteristic (legacy relay screen).
  Stream<Uint8List> get receivedData => _driver.writes.map((w) => w.data);

  @override
  Stream<Uint8List> get frameWrites => _driver.writes
      .where(
        (w) =>
            w.characteristicUuid.toLowerCase() ==
            BleConstants.rxCharacteristicUuid,
      )
      .map((w) => w.data);

  @override
  Future<String?> start(String nodeId, {bool restart = false}) =>
      _serialized(() => _start(nodeId, restart));

  Future<String?> _start(String nodeId, bool restart) async {
    if (!restart && _serving == nodeId && await _isAdvertising()) return null;
    _serving = null;

    if (!await _driver.isSupported) {
      return 'This phone cannot advertise over BLE, so other HERP phones '
          'cannot send SOS messages to it.';
    }
    var permission = await _driver.hasPermission();
    // Ask once per app run; retries must not keep prompting the user.
    if (!_isReady(permission) && !_askedPermission) {
      _askedPermission = true;
      // Android 12+: BLUETOOTH_ADVERTISE and BLUETOOTH_CONNECT; Android 11
      // and older: location. The plugin asks for the right ones.
      permission = await _driver.requestPermission();
    }
    if (!_isReady(permission)) return _explain(permission);
    if (!await _driver.isBluetoothOn) return _bluetoothOff;

    await _stopDriver(); // never stack a second advertisement or service
    String? problem;
    try {
      final state = await _driver.start(nodeId);
      if (state != PeripheralBluetoothState.ready) problem = _explain(state);
    } on PlatformException catch (error) {
      problem = 'BLE advertising failed: ${error.message ?? error.code}';
    }
    if (problem != null) {
      await _stopDriver(); // drop whatever half-started
      return problem;
    }
    _serving = nodeId;
    return null;
  }

  Future<bool> _isAdvertising() async {
    try {
      return await _driver.isAdvertising;
    } on PlatformException {
      return false;
    }
  }

  Future<void> _stopDriver() async {
    try {
      await _driver.stop();
    } on PlatformException catch (error) {
      // Android refuses to stop advertising while Bluetooth is off; the next
      // start, with Bluetooth on, stops again and closes the server.
      log('BLE stop failed: ${error.message ?? error.code}');
    }
  }

  static const _bluetoothOff =
      'Bluetooth is off. Turn on Bluetooth to reach nearby HERP phones.';

  static bool _isReady(PeripheralBluetoothState state) =>
      state == PeripheralBluetoothState.granted ||
      state == PeripheralBluetoothState.ready;

  static String _explain(PeripheralBluetoothState state) => switch (state) {
    PeripheralBluetoothState.denied ||
    PeripheralBluetoothState.permanentlyDenied ||
    PeripheralBluetoothState.restricted ||
    PeripheralBluetoothState.limited =>
      'Allow HERP to use Bluetooth ("Nearby devices"; Location on Android 11 '
          'and older) in Android Settings.',
    PeripheralBluetoothState.turnedOff => _bluetoothOff,
    PeripheralBluetoothState.unsupported =>
      'This phone does not support BLE advertising.',
    _ => 'Bluetooth is not ready ($state).',
  };

  @override
  Future<void> notify(Uint8List frame) => _driver.sendData(frame);

  @override
  Future<void> stop() => _serialized(() async {
    _serving = null;
    await _stopDriver();
  });
}

/// [PeripheralDriver] on flutter_ble_peripheral.
class FlutterBlePeripheralDriver implements PeripheralDriver {
  FlutterBlePeripheralDriver({
    this._platformChannel = const MethodChannel(
      'com.example.herp_mobile/platform',
    ),
  });

  final FlutterBlePeripheral _peripheral = FlutterBlePeripheral();
  final MethodChannel _platformChannel;

  /// flutter_ble_peripheral 3.1.0 caches its BluetoothLeAdvertiser when the
  /// engine attaches; if Bluetooth was off then, start() and stop() throw a
  /// NullPointerException even after Bluetooth is on. MainActivity's
  /// prepareBleAdvertising refreshes that field (Member 2's fix). Best effort.
  Future<void> _refreshAndroidAdvertiser() async {
    if (!Platform.isAndroid) return;
    try {
      await _platformChannel.invokeMethod<String>('prepareBleAdvertising');
    } on Object catch (error) {
      log('Advertiser refresh skipped: $error');
    }
  }

  @override
  Future<bool> get isSupported => _peripheral.isSupported;

  @override
  Future<PeripheralBluetoothState> hasPermission() =>
      _peripheral.hasPermission();

  @override
  Future<PeripheralBluetoothState> requestPermission() =>
      _peripheral.requestPermission();

  @override
  Future<bool> get isBluetoothOn => _peripheral.isBluetoothOn;

  @override
  Future<bool> get isAdvertising => _peripheral.isAdvertising;

  // onGattWrite and onDataReceived are two listeners on one native event
  // channel, and a second native listener replaces the first. Only the
  // plugin-cached onGattWrite stream is used, so any number of Dart
  // listeners share one native listener.
  @override
  Stream<GattWrite> get writes => _peripheral.onGattWrite;

  @override
  Future<PeripheralBluetoothState> start(String nodeId) async {
    await _refreshAndroidAdvertiser();
    return _peripheral.start(
      advertiseData: Platform.isAndroid
          ? const AndroidAdvertiseData(
              serviceUuid: BleConstants.herpServiceUuid,
            )
          : const AdvertiseDataCore(
              serviceUuid: BleConstants.herpServiceUuid,
              localName: 'HERP',
            ),
      androidSettings: Platform.isAndroid
          ? AndroidAdvertiseSettings(
              // The plugin's AdvertiseSettings default is not connectable.
              advertiseSettings: const AdvertiseSettings(connectable: true),
              // Node ID only (no device name): 2 + 2 + 16 bytes fits the
              // 31-byte scan response.
              advertiseResponseData: AndroidAdvertiseData(
                manufacturerId: BleConstants.nodeIdManufacturerId,
                manufacturerData: nodeIdToBytes(nodeId),
              ),
            )
          : null,
      gattServer: const GattServerSettings(
        serviceUuid: BleConstants.herpServiceUuid,
        rxCharacteristicUuid: BleConstants.rxCharacteristicUuid,
        txCharacteristicUuid: BleConstants.txCharacteristicUuid,
      ),
    );
  }

  @override
  Future<void> stop() async {
    await _refreshAndroidAdvertiser();
    await _peripheral.stop();
  }

  // Named explicitly: the plugin refuses an unnamed send as soon as the
  // service serves more than one notifying characteristic.
  @override
  Future<void> sendData(Uint8List data) => _peripheral.sendData(
    data,
    characteristicUuid: BleConstants.txCharacteristicUuid,
  );
}
