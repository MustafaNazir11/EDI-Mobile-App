import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';

import '../device/device_identity.dart';
import 'ble_constants.dart';
import 'ble_permissions.dart';
import 'discovered_herp_device.dart';

/// Gateway around `FlutterBlePeripheral` so advertising lifecycle, GATT
/// registration, and state transitions can be tested deterministically.
abstract class BleAdvertiserGateway {
  bool get isAndroid;
  Future<bool> get isSupported;
  Future<bool> get isAdvertising;
  Future<bool> get isBluetoothOn;
  Stream<PeripheralState>? get onPeripheralStateChanged;
  Stream<Uint8List> get onDataReceived;
  Stream<GattSubscription> get onCharacteristicSubscriptionChanged;

  Future<PeripheralBluetoothState> start({
    required AdvertiseDataCore advertiseData,
    GattServerSettings? gattServer,
    AndroidAdvertiseSettings? androidSettings,
  });

  Future<PeripheralBluetoothState> stop();
  Future<void> sendData(Uint8List data, {String? characteristicUuid});
}

/// Native Android advertiser readiness check result before starting `flutter_ble_peripheral`.
enum BleAdvertiseReadiness { ready, unsupported, bluetoothOff, unauthorized }

class FlutterBlePeripheralGateway implements BleAdvertiserGateway {
  FlutterBlePeripheralGateway({
    FlutterBlePeripheral? peripheral,
    MethodChannel? platformChannel,
  }) : _peripheral = peripheral ?? FlutterBlePeripheral(),
       _platformChannel =
           platformChannel ??
           const MethodChannel('com.example.herp_mobile/platform');

  final FlutterBlePeripheral _peripheral;
  final MethodChannel _platformChannel;

  @override
  bool get isAndroid => Platform.isAndroid;

  /// Verifies Android BLE advertiser availability and refreshes any stale null
  /// `BluetoothLeAdvertiser` reference created before Bluetooth was enabled.
  Future<BleAdvertiseReadiness> prepareAdvertiser() async {
    if (!isAndroid) return BleAdvertiseReadiness.ready;
    try {
      final status = await _platformChannel.invokeMethod<String>(
        'prepareBleAdvertising',
      );
      return switch (status) {
        'unsupported' => BleAdvertiseReadiness.unsupported,
        'bluetoothOff' => BleAdvertiseReadiness.bluetoothOff,
        'unauthorized' => BleAdvertiseReadiness.unauthorized,
        _ => BleAdvertiseReadiness.ready,
      };
    } catch (_) {
      return BleAdvertiseReadiness.ready;
    }
  }

  @override
  Future<bool> get isSupported => _peripheral.isSupported;

  @override
  Future<bool> get isAdvertising => _peripheral.isAdvertising;

  @override
  Future<bool> get isBluetoothOn => _peripheral.isBluetoothOn;

  @override
  Stream<PeripheralState>? get onPeripheralStateChanged =>
      _peripheral.onPeripheralStateChanged;

  @override
  Stream<Uint8List> get onDataReceived => _peripheral.onDataReceived;

  @override
  Stream<GattSubscription> get onCharacteristicSubscriptionChanged =>
      _peripheral.onCharacteristicSubscriptionChanged;

  @override
  Future<PeripheralBluetoothState> start({
    required AdvertiseDataCore advertiseData,
    GattServerSettings? gattServer,
    AndroidAdvertiseSettings? androidSettings,
  }) {
    return _peripheral.start(
      advertiseData: advertiseData,
      gattServer: gattServer,
      androidSettings: androidSettings,
    );
  }

  @override
  Future<PeripheralBluetoothState> stop() => _peripheral.stop();

  @override
  Future<void> sendData(Uint8List data, {String? characteristicUuid}) {
    return _peripheral.sendData(data, characteristicUuid: characteristicUuid);
  }
}

/// Snapshot of the HERP BLE advertiser state exposed to UI and tests.
class BleAdvertiseStatus {
  const BleAdvertiseStatus({
    required this.isAdvertising,
    required this.peripheralState,
    this.nodeId,
    this.message,
    this.error,
    this.gattServiceRegistered = false,
  });

  final bool isAdvertising;
  final PeripheralState peripheralState;
  final String? nodeId;
  final String? message;
  final String? error;
  final bool gattServiceRegistered;

  BleAdvertiseStatus copyWith({
    bool? isAdvertising,
    PeripheralState? peripheralState,
    String? nodeId,
    String? message,
    String? error,
    bool clearError = false,
    bool? gattServiceRegistered,
  }) {
    return BleAdvertiseStatus(
      isAdvertising: isAdvertising ?? this.isAdvertising,
      peripheralState: peripheralState ?? this.peripheralState,
      nodeId: nodeId ?? this.nodeId,
      message: message ?? this.message,
      error: clearError ? null : (error ?? this.error),
      gattServiceRegistered:
          gattServiceRegistered ?? this.gattServiceRegistered,
    );
  }
}

/// Manages HERP BLE peripheral advertising and GATT service registration.
///
/// Advertises [BleConstants.herpServiceUuid] as connectable with a compact
/// 11-byte scan-response token derived from [PersistentDeviceIdentityProvider]
/// and serves the full persistent UUID v4 over
/// [BleConstants.nodeIdentityCharacteristicUuid] while keeping Member 3's
/// [BleConstants.sosRxCharacteristicUuid] active for SOS reception.
class BleAdvertiseService {
  BleAdvertiseService({
    BleAdvertiserGateway? gateway,
    DeviceIdentityProvider? deviceIdentity,
    BlePermissions? permissions,
    this._prepareAdvertiser,
  }) : _gateway = gateway ?? FlutterBlePeripheralGateway(),
       _deviceIdentity =
           deviceIdentity ?? PersistentDeviceIdentityProvider.shared,
       _permissions = permissions ?? BlePermissions() {
    _stateSubscription = _gateway.onPeripheralStateChanged?.listen(
      _handlePeripheralStateChanged,
      onError: (Object error) {
        debugPrint('HERP advertising state stream error: $error');
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            error: BleErrorFormatter.format(
              error,
              isAdvertising: true,
              fallback: 'BLE advertising stopped unexpectedly. Please check Bluetooth and try again.',
            ),
          ),
        );
      },
    );

    _subscriptionChangesSub = _gateway.onCharacteristicSubscriptionChanged
        .listen(_handleCharacteristicSubscriptionChanged);
  }

  final BleAdvertiserGateway _gateway;
  final DeviceIdentityProvider _deviceIdentity;
  final BlePermissions _permissions;
  final Future<BleAdvertiseReadiness> Function()? _prepareAdvertiser;

  final StreamController<BleAdvertiseStatus> _statusController =
      StreamController<BleAdvertiseStatus>.broadcast();

  StreamSubscription<PeripheralState>? _stateSubscription;
  StreamSubscription<GattSubscription>? _subscriptionChangesSub;
  Timer? _recoveryTimer;

  BleAdvertiseStatus _status = const BleAdvertiseStatus(
    isAdvertising: false,
    peripheralState: PeripheralState.idle,
  );

  bool _desiredAdvertising = false;
  bool _gattServiceRegistered = false;
  bool _wasPoweredOff = false;
  bool _disposed = false;
  Future<void>? _pendingOperation;

  /// Incoming SOS data written by a connected phone.
  Stream<Uint8List> get receivedData => _gateway.onDataReceived;

  /// Live advertising status updates reflecting actual plugin state.
  Stream<BleAdvertiseStatus> get statusStream => _statusController.stream;

  /// Current snapshot of advertising status.
  BleAdvertiseStatus get currentStatus => _status;

  /// Whether advertising is currently confirmed active by the plugin.
  Future<bool> get isAdvertising async => await _gateway.isAdvertising;

  /// Returns this phone's persistent HERP node ID.
  Future<String> getLocalNodeId() => _deviceIdentity.getDeviceId();

  Future<String> startAdvertising() {
    return _enqueue(() async {
      if (_disposed) {
        return 'Advertising service has been disposed.';
      }

      _desiredAdvertising = true;

      final supported = await _gateway.isSupported;
      if (!supported) {
        const msg = 'BLE advertising is not supported on this device.';
        _desiredAdvertising = false;
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            peripheralState: PeripheralState.unsupported,
            message: msg,
            error: msg,
          ),
        );
        return msg;
      }

      final permissionResult = await _permissions.ensurePermissions();
      if (!permissionResult.isGranted) {
        final msg =
            permissionResult.message ??
            'Bluetooth permissions are required for advertising.';
        _desiredAdvertising = false;
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            peripheralState: PeripheralState.unauthorized,
            message: msg,
            error: msg,
          ),
        );
        return msg;
      }

      final bluetoothOn = await _gateway.isBluetoothOn;
      if (!bluetoothOn) {
        _wasPoweredOff = true;
        const msg = 'Bluetooth is turned off. Advertising will start when ON.';
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            peripheralState: PeripheralState.poweredOff,
            message: msg,
            clearError: true,
          ),
        );
        return msg;
      }

      final readinessError = await _checkAdvertiserReadiness();
      if (readinessError != null) {
        return readinessError;
      }

      final nodeId = await _deviceIdentity.getDeviceId();

      // Avoid registering duplicate GATT services if already advertising.
      final alreadyAdvertising = await _gateway.isAdvertising;
      if (alreadyAdvertising && _gattServiceRegistered) {
        final msg =
            'HERP advertising already active (${HerpDiscoveryCodec.formatShortNodeId(nodeId)}).';
        _updateStatus(
          _status.copyWith(
            isAdvertising: true,
            peripheralState: PeripheralState.advertising,
            nodeId: nodeId,
            message: msg,
            clearError: true,
            gattServiceRegistered: true,
          ),
        );
        return msg;
      }

      return _startPluginAdvertising(nodeId);
    });
  }

  /// Stops and cleanly restarts advertising without duplicating GATT services.
  Future<String> restartAdvertising() {
    return _enqueue(() async {
      if (_disposed) {
        return 'Advertising service has been disposed.';
      }
      _desiredAdvertising = true;
      await _stopInternal(keepDesired: true);
      final bluetoothOn = await _gateway.isBluetoothOn;
      if (!bluetoothOn) {
        _wasPoweredOff = true;
        const msg = 'Bluetooth is turned off. Waiting for Bluetooth ON.';
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            peripheralState: PeripheralState.poweredOff,
            message: msg,
            clearError: true,
          ),
        );
        return msg;
      }
      final readinessError = await _checkAdvertiserReadiness();
      if (readinessError != null) {
        return readinessError;
      }
      final nodeId = await _deviceIdentity.getDeviceId();
      return _startPluginAdvertising(nodeId);
    });
  }

  Future<String?> _checkAdvertiserReadiness() async {
    final prepare =
        _prepareAdvertiser ??
        (_gateway is FlutterBlePeripheralGateway
            ? _gateway.prepareAdvertiser
            : null);
    if (prepare == null) return null;

    final readiness = await prepare();
    switch (readiness) {
      case BleAdvertiseReadiness.ready:
        return null;
      case BleAdvertiseReadiness.unsupported:
        const msg = 'BLE advertising is not supported on this device.';
        _desiredAdvertising = false;
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            peripheralState: PeripheralState.unsupported,
            message: msg,
            error: msg,
            gattServiceRegistered: false,
          ),
        );
        return msg;
      case BleAdvertiseReadiness.bluetoothOff:
        _wasPoweredOff = true;
        const msg = 'Bluetooth is turned off. Advertising will start when ON.';
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            peripheralState: PeripheralState.poweredOff,
            message: msg,
            clearError: true,
            gattServiceRegistered: false,
          ),
        );
        return msg;
      case BleAdvertiseReadiness.unauthorized:
        const msg = 'Bluetooth permissions are required for advertising.';
        _desiredAdvertising = false;
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            peripheralState: PeripheralState.unauthorized,
            message: msg,
            error: msg,
            gattServiceRegistered: false,
          ),
        );
        return msg;
    }
  }

  Future<String> _startPluginAdvertising(String nodeId) async {
    try {
      // Ensure any stale GATT server instance is closed before opening again.
      if (_gattServiceRegistered || await _gateway.isAdvertising) {
        try {
          await _gateway.stop();
        } catch (error) {
          debugPrint('HERP pre-start stop ignored: $error');
        }
        _gattServiceRegistered = false;
      }

      final discoveryPayload = HerpDiscoveryCodec.encodeDiscoveryPayload(
        nodeId,
      );

      final advertiseData = _gateway.isAndroid
          ? const AndroidAdvertiseData(
              serviceUuid: BleConstants.herpServiceUuid,
              includeDeviceName: false,
            )
          : const AdvertiseDataCore(
              serviceUuid: BleConstants.herpServiceUuid,
              localName: BleConstants.shortAdvertisedName,
            );

      final androidSettings = _gateway.isAndroid
          ? AndroidAdvertiseSettings(
              advertiseSettings: const AdvertiseSettings(
                connectable: true,
                advertiseMode: AdvertiseMode.advertiseModeBalanced,
                txPowerLevel: AdvertiseTxPower.advertiseTxPowerHigh,
                timeout: 0,
              ),
              advertiseResponseData: AndroidAdvertiseData(
                serviceDataUuid: BleConstants.herpServiceUuid,
                serviceData: discoveryPayload,
                includeDeviceName: false,
              ),
            )
          : null;

      final gattServer = const GattServerSettings(
        serviceUuid: BleConstants.herpServiceUuid,
        characteristics: <GattCharacteristic>[
          GattCharacteristic.notify(BleConstants.sosTxCharacteristicUuid),
          GattCharacteristic.write(BleConstants.sosRxCharacteristicUuid),
          GattCharacteristic.notify(
            BleConstants.nodeIdentityCharacteristicUuid,
          ),
        ],
      );

      final resultState = await _gateway.start(
        advertiseData: advertiseData,
        androidSettings: androidSettings,
        gattServer: gattServer,
      );

      final confirmed =
          resultState == PeripheralBluetoothState.ready &&
          await _gateway.isAdvertising;

      _gattServiceRegistered = confirmed;
      _wasPoweredOff = false;

      if (!confirmed) {
        const msg =
            'BLE advertising did not confirm active state. Please check Bluetooth and try again.';
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            peripheralState: PeripheralState.idle,
            nodeId: nodeId,
            message: msg,
            error: msg,
            gattServiceRegistered: false,
          ),
        );
        return msg;
      }

      final shortId = HerpDiscoveryCodec.formatShortNodeId(nodeId);
      final msg = 'Advertising active as $shortId';
      _updateStatus(
        _status.copyWith(
          isAdvertising: true,
          peripheralState: PeripheralState.advertising,
          nodeId: nodeId,
          message: msg,
          clearError: true,
          gattServiceRegistered: true,
        ),
      );
      return msg;
    } catch (error) {
      debugPrint('HERP advertising start failed: $error');
      _gattServiceRegistered = false;
      final msg = BleErrorFormatter.format(
        error,
        isAdvertising: true,
        fallback: 'BLE advertising could not be started. Please check Bluetooth and required permissions, then try again.',
      );
      _updateStatus(
        _status.copyWith(
          isAdvertising: false,
          peripheralState: PeripheralState.idle,
          nodeId: nodeId,
          message: msg,
          error: msg,
          gattServiceRegistered: false,
        ),
      );
      return msg;
    }
  }

  /// Send data to a connected central device.
  Future<void> sendData(
    Uint8List data, {
    String characteristicUuid = BleConstants.sosTxCharacteristicUuid,
  }) async {
    await _gateway.sendData(data, characteristicUuid: characteristicUuid);
  }

  Future<void> stopAdvertising() {
    return _enqueue(() async {
      _desiredAdvertising = false;
      _recoveryTimer?.cancel();
      await _stopInternal(keepDesired: false);
    });
  }

  Future<void> _stopInternal({required bool keepDesired}) async {
    try {
      await _gateway.stop();
    } catch (error) {
      debugPrint('HERP advertising stop failed: $error');
      _gattServiceRegistered = false;
      _updateStatus(
        _status.copyWith(
          isAdvertising: false,
          peripheralState: PeripheralState.idle,
          gattServiceRegistered: false,
          error: BleErrorFormatter.format(
            error,
            isAdvertising: true,
            fallback:
                'Could not stop BLE advertising cleanly. Please try again.',
          ),
        ),
      );
      return;
    }
    _gattServiceRegistered = false;
    _updateStatus(
      _status.copyWith(
        isAdvertising: false,
        peripheralState: PeripheralState.idle,
        message: keepDesired
            ? 'Restarting HERP advertising...'
            : 'HERP advertising stopped.',
        clearError: true,
        gattServiceRegistered: false,
      ),
    );
  }

  void _handlePeripheralStateChanged(PeripheralState state) {
    if (_disposed) return;

    switch (state) {
      case PeripheralState.advertising:
      case PeripheralState.connected:
        _wasPoweredOff = false;
        _updateStatus(
          _status.copyWith(
            isAdvertising: true,
            peripheralState: state,
            clearError: true,
          ),
        );
      case PeripheralState.poweredOff:
        _wasPoweredOff = true;
        _gattServiceRegistered = false;
        _recoveryTimer?.cancel();
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            peripheralState: state,
            gattServiceRegistered: false,
            clearError: true,
            message: 'Bluetooth turned off. Advertising paused.',
          ),
        );
      case PeripheralState.idle:
        final shouldRecover = _desiredAdvertising && _wasPoweredOff;
        _gattServiceRegistered = false;
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            peripheralState: state,
            gattServiceRegistered: false,
            message: shouldRecover
                ? 'Bluetooth restored. Restarting advertising...'
                : _status.message,
          ),
        );
        if (shouldRecover) {
          _scheduleRecoveryRestart();
        }
      case PeripheralState.unauthorized:
      case PeripheralState.shouldShowRequestPermissionRationale:
        _gattServiceRegistered = false;
        const msg = 'Bluetooth permissions are required for advertising.';
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            peripheralState: state,
            gattServiceRegistered: false,
            message: msg,
            error: msg,
          ),
        );
      case PeripheralState.unsupported:
        _gattServiceRegistered = false;
        const msg = 'BLE advertising is not supported on this device.';
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            peripheralState: state,
            gattServiceRegistered: false,
            message: msg,
            error: msg,
          ),
        );
      case PeripheralState.locationServicesDisabled:
        _gattServiceRegistered = false;
        const msg =
            'Location Services are turned off. Please enable Location and try again.';
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            peripheralState: state,
            gattServiceRegistered: false,
            message: msg,
            error: msg,
          ),
        );
      case PeripheralState.unknown:
        _gattServiceRegistered = false;
        _updateStatus(
          _status.copyWith(
            isAdvertising: false,
            peripheralState: state,
            gattServiceRegistered: false,
          ),
        );
    }
  }

  void _scheduleRecoveryRestart() {
    _recoveryTimer?.cancel();
    _recoveryTimer = Timer(BleConstants.bluetoothRecoveryDelay, () {
      if (_disposed || !_desiredAdvertising) return;
      unawaited(startAdvertising());
    });
  }

  Future<void> _handleCharacteristicSubscriptionChanged(
    GattSubscription subscription,
  ) async {
    if (_disposed || !subscription.subscribed) return;
    if (subscription.characteristicUuid.toLowerCase() !=
        BleConstants.nodeIdentityCharacteristicUuid.toLowerCase()) {
      return;
    }

    try {
      final nodeId = await _deviceIdentity.getDeviceId();
      await _gateway.sendData(
        Uint8List.fromList(utf8.encode(nodeId)),
        characteristicUuid: BleConstants.nodeIdentityCharacteristicUuid,
      );
    } catch (error) {
      debugPrint('HERP could not push node ID to subscribed central: $error');
    }
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final previous = _pendingOperation ?? Future<void>.value();
    final completer = Completer<T>();

    _pendingOperation = previous.then((_) async {
      try {
        final result = await action();
        completer.complete(result);
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });

    return completer.future;
  }

  void _updateStatus(BleAdvertiseStatus next) {
    _status = next;
    if (!_disposed && !_statusController.isClosed) {
      _statusController.add(next);
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _desiredAdvertising = false;
    _recoveryTimer?.cancel();
    await _stateSubscription?.cancel();
    await _subscriptionChangesSub?.cancel();
    try {
      await _gateway.stop();
    } catch (_) {}
    _gattServiceRegistered = false;
    await _statusController.close();
  }
}
