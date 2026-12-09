import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../device/device_identity.dart';
import 'ble_constants.dart';
import 'ble_permissions.dart';
import 'discovered_herp_device.dart';

/// Lifecycle state of HERP BLE peer discovery.
enum BleDiscoveryStatus {
  idle,
  starting,
  scanning,
  pausedBluetoothOff,
  permissionDenied,
  locationServiceDisabled,
  error,
}

/// Snapshot of discovery status and optional user-facing message.
class BleDiscoveryState {
  const BleDiscoveryState({
    required this.status,
    required this.adapterState,
    required this.isScanning,
    this.errorMessage,
  });

  final BleDiscoveryStatus status;
  final BluetoothAdapterState adapterState;
  final bool isScanning;
  final String? errorMessage;
}

/// Normalized scan advertisement observation decoupled from `flutter_blue_plus`
/// platform channels so discovery logic can be unit tested with fake data.
class BleScanObservation {
  const BleScanObservation({
    required this.remoteId,
    required this.rssi,
    required this.serviceUuids,
    required this.serviceData,
    this.advertisedName,
    this.platformName,
    this.device,
  });

  factory BleScanObservation.fromScanResult(ScanResult result) {
    final normalizedServiceData = <String, List<int>>{};
    for (final entry in result.advertisementData.serviceData.entries) {
      normalizedServiceData[entry.key.str.toLowerCase()] = entry.value;
    }

    return BleScanObservation(
      remoteId: result.device.remoteId.str,
      rssi: result.rssi,
      serviceUuids: result.advertisementData.serviceUuids
          .map((g) => g.str.toLowerCase())
          .toList(),
      serviceData: normalizedServiceData,
      advertisedName: result.advertisementData.advName.trim(),
      platformName: result.device.platformName.trim(),
      device: result.device,
    );
  }

  final String remoteId;
  final int rssi;
  final List<String> serviceUuids;
  final Map<String, List<int>> serviceData;
  final String? advertisedName;
  final String? platformName;
  final BluetoothDevice? device;
}

/// Gateway over `flutter_blue_plus` scanning and GATT node-ID verification.
abstract class BleScannerGateway {
  Stream<List<BleScanObservation>> get scanResults;
  Stream<bool> get isScanning;
  Stream<BluetoothAdapterState> get adapterState;

  Future<void> startScan({required bool androidCheckLocationServices});
  Future<void> stopScan();

  /// Connects briefly to [observation] and reads the peer's full persistent
  /// UUID v4 from [BleConstants.nodeIdentityCharacteristicUuid].
  Future<String?> verifyNodeId(BleScanObservation observation);
}

class FlutterBluePlusScannerGateway implements BleScannerGateway {
  @override
  Stream<List<BleScanObservation>> get scanResults =>
      FlutterBluePlus.onScanResults.map(
        (results) => results
            .map(BleScanObservation.fromScanResult)
            .toList(growable: false),
      );

  @override
  Stream<bool> get isScanning => FlutterBluePlus.isScanning;

  @override
  Stream<BluetoothAdapterState> get adapterState =>
      FlutterBluePlus.adapterState;

  @override
  Future<void> startScan({required bool androidCheckLocationServices}) {
    return FlutterBluePlus.startScan(
      withServices: <Guid>[Guid(BleConstants.herpServiceUuid)],
      continuousUpdates: true,
      continuousDivisor: BleConstants.scanContinuousDivisor,
      androidUsesFineLocation: false,
      androidCheckLocationServices: androidCheckLocationServices,
    );
  }

  @override
  Future<void> stopScan() => FlutterBluePlus.stopScan();

  @override
  Future<String?> verifyNodeId(BleScanObservation observation) async {
    final device = observation.device;
    if (device == null) return null;

    var connected = false;
    StreamSubscription<List<int>>? valueSub;
    BluetoothCharacteristic? nodeChar;

    try {
      await device.connect(
        license: License.nonprofit,
        timeout: BleConstants.gattVerificationTimeout,
      );
      connected = true;

      final services = await device.discoverServices().timeout(
        BleConstants.gattVerificationTimeout,
      );

      final service = services.firstWhere(
        (s) => s.uuid == Guid(BleConstants.herpServiceUuid),
        orElse: () => throw StateError('HERP service not found'),
      );

      nodeChar = service.characteristics.firstWhere(
        (c) => c.uuid == Guid(BleConstants.nodeIdentityCharacteristicUuid),
        orElse: () =>
            throw StateError('HERP node identity characteristic not found'),
      );

      final completer = Completer<List<int>>();
      valueSub = nodeChar.onValueReceived.listen((bytes) {
        if (bytes.isNotEmpty && !completer.isCompleted) {
          completer.complete(bytes);
        }
      });

      await nodeChar.setNotifyValue(true).timeout(const Duration(seconds: 4));

      List<int> bytes;
      try {
        bytes = await completer.future.timeout(
          const Duration(milliseconds: 1500),
        );
      } on TimeoutException {
        bytes = await nodeChar.read().timeout(const Duration(seconds: 3));
      }

      final decoded = utf8
          .decode(bytes, allowMalformed: false)
          .trim()
          .toLowerCase();
      return isUuid(decoded) ? decoded : null;
    } finally {
      await valueSub?.cancel();
      if (nodeChar != null && connected) {
        try {
          await nodeChar
              .setNotifyValue(false)
              .timeout(const Duration(seconds: 2));
        } catch (_) {}
      }
      if (connected) {
        try {
          await device.disconnect().timeout(const Duration(seconds: 3));
        } catch (_) {}
      }
    }
  }
}

/// Manages continuous HERP BLE scanning, peer verification, deduplication by
/// persistent node ID, stale-device expiry, and Bluetooth OFF/ON recovery.
class BleScanService {
  BleScanService({
    BleScannerGateway? gateway,
    BlePermissions? permissions,
    DeviceIdentityProvider? deviceIdentity,
    DateTime Function()? clock,
    this.staleTimeout = BleConstants.defaultStaleDeviceTimeout,
    this.staleCleanupInterval = BleConstants.staleCleanupInterval,
    this.verificationRetryCooldown = BleConstants.verificationRetryCooldown,
  }) : _gateway = gateway ?? FlutterBluePlusScannerGateway(),
       _permissions = permissions ?? BlePermissions(),
       _deviceIdentity =
           deviceIdentity ?? PersistentDeviceIdentityProvider.shared,
       _clock = clock ?? DateTime.now {
    _adapterSubscription = _gateway.adapterState.listen(
      _handleAdapterStateChanged,
    );
    _scanningSubscription = _gateway.isScanning.listen(
      _handlePluginScanningChanged,
    );
  }

  final BleScannerGateway _gateway;
  final BlePermissions _permissions;
  final DeviceIdentityProvider _deviceIdentity;
  final DateTime Function() _clock;

  /// Configurable timeout after which an unseen peer is pruned as stale.
  final Duration staleTimeout;

  /// Periodic interval for pruning stale peers.
  final Duration staleCleanupInterval;

  /// Cooldown before retrying GATT verification for a `remoteId` that failed.
  final Duration verificationRetryCooldown;

  final StreamController<List<DiscoveredHerpDevice>> _peersController =
      StreamController<List<DiscoveredHerpDevice>>.broadcast();
  final StreamController<BleDiscoveryState> _stateController =
      StreamController<BleDiscoveryState>.broadcast();

  // Confirmed peers keyed by persistent HERP node ID.
  final Map<String, DiscoveredHerpDevice> _peersByNodeId = {};
  // Session cache mapping latest BLE remoteId -> verified HERP node ID.
  final Map<String, String> _remoteIdToNodeId = {};
  // Latest scan observation per remoteId so GATT verification has fresh metadata.
  final Map<String, BleScanObservation> _latestObservations = {};
  // Remote IDs verified as belonging to this same phone (or currently verifying).
  final Set<String> _selfRemoteIds = {};
  final Set<String> _verifyingRemoteIds = {};
  final Map<String, DateTime> _failedVerificationAt = {};

  StreamSubscription<List<BleScanObservation>>? _resultsSubscription;
  StreamSubscription<bool>? _scanningSubscription;
  StreamSubscription<BluetoothAdapterState>? _adapterSubscription;
  Timer? _staleTimer;
  Timer? _restartTimer;

  BluetoothAdapterState _adapterState = BluetoothAdapterState.unknown;
  BleDiscoveryStatus _status = BleDiscoveryStatus.idle;
  String? _errorMessage;
  String? _localNodeId;
  bool _pluginIsScanning = false;
  bool _desiredScanning = false;
  bool _disposed = false;
  int _consecutiveErrors = 0;
  Future<void>? _pendingOperation;

  /// Live stream of deduplicated, verified nearby HERP peers.
  Stream<List<DiscoveredHerpDevice>> get peersStream => _peersController.stream;

  /// Current immutable snapshot of verified nearby HERP peers.
  List<DiscoveredHerpDevice> get currentPeers => _sortedPeers();

  /// Live discovery lifecycle and error state stream.
  Stream<BleDiscoveryState> get stateStream => _stateController.stream;

  /// Current discovery lifecycle state.
  BleDiscoveryState get currentState => BleDiscoveryState(
    status: _status,
    adapterState: _adapterState,
    isScanning: _pluginIsScanning,
    errorMessage: _errorMessage,
  );

  /// Stream of plugin scanning state.
  Stream<bool> get isScanning => _gateway.isScanning;

  /// Stream of Bluetooth adapter state.
  Stream<BluetoothAdapterState> get adapterState => _gateway.adapterState;

  /// Requests the appropriate runtime permissions for the current Android SDK.
  Future<BlePermissionResult> requestPermissions() =>
      _permissions.ensurePermissions();

  /// Starts continuous HERP discovery. Safe to call repeatedly; prevents
  /// overlapping scan sessions.
  Future<void> startScan() {
    return _enqueue(() async {
      if (_disposed) return;

      _desiredScanning = true;
      _consecutiveErrors = 0;
      _emitState(BleDiscoveryStatus.starting);

      final permissionResult = await _permissions.ensurePermissions();
      if (!permissionResult.isGranted) {
        _desiredScanning = false;
        final status =
            permissionResult.state == BlePermissionState.locationServiceDisabled
            ? BleDiscoveryStatus.locationServiceDisabled
            : BleDiscoveryStatus.permissionDenied;
        _emitState(status, errorMessage: permissionResult.message);
        throw Exception(
          permissionResult.message ?? 'Bluetooth permissions were denied. Please grant them in Settings.',
        );
      }

      _localNodeId ??= (await _deviceIdentity.getDeviceId())
          .trim()
          .toLowerCase();

      var state = _adapterState;
      if (state == BluetoothAdapterState.unknown) {
        try {
          state = await _gateway.adapterState
              .firstWhere((s) => s != BluetoothAdapterState.unknown)
              .timeout(const Duration(seconds: 3));
          _adapterState = state;
        } on TimeoutException {
          state = _adapterState;
        }
      }

      if (state != BluetoothAdapterState.on) {
        _emitState(
          BleDiscoveryStatus.pausedBluetoothOff,
          errorMessage: 'Bluetooth is turned off. Please enable Bluetooth.',
        );
        throw Exception('Bluetooth is turned off. Please enable Bluetooth.');
      }

      await _startScanSessionInternal();
    });
  }

  /// Stops active discovery, cancels scan subscriptions, and stops timers.
  Future<void> stopScan() {
    return _enqueue(() async {
      _desiredScanning = false;
      _restartTimer?.cancel();
      await _stopScanSessionInternal(clearPeers: false);
      if (_adapterState == BluetoothAdapterState.on ||
          _adapterState == BluetoothAdapterState.unknown) {
        _emitState(BleDiscoveryStatus.idle);
      } else {
        _emitState(BleDiscoveryStatus.pausedBluetoothOff);
      }
    });
  }

  /// Removes peers whose `lastSeen` is older than [staleTimeout].
  /// Exposed for deterministic testing in addition to periodic pruning.
  void pruneStaleDevices() {
    if (_disposed || _peersByNodeId.isEmpty) return;

    final now = _clock();
    final staleNodeIds = <String>[];
    for (final entry in _peersByNodeId.entries) {
      if (now.difference(entry.value.lastSeen) > staleTimeout) {
        staleNodeIds.add(entry.key);
      }
    }

    if (staleNodeIds.isEmpty) return;

    for (final nodeId in staleNodeIds) {
      final removed = _peersByNodeId.remove(nodeId);
      if (removed != null) {
        _remoteIdToNodeId.removeWhere(
          (_, mappedNodeId) => mappedNodeId == nodeId,
        );
      }
    }
    _emitPeers();
  }

  Future<void> _startScanSessionInternal() async {
    if (_disposed) return;

    // Never leave duplicate scan subscriptions or timers running.
    await _resultsSubscription?.cancel();
    _resultsSubscription = null;
    _restartTimer?.cancel();

    final isLegacyAndroid = await _permissions.isLegacyAndroidBle();

    _resultsSubscription = _gateway.scanResults.listen(
      _handleScanObservations,
      onError: _handleScanStreamError,
    );

    try {
      await _gateway.startScan(androidCheckLocationServices: isLegacyAndroid);
      _pluginIsScanning = true;
      _consecutiveErrors = 0;
      _startStaleTimer();
      _emitState(BleDiscoveryStatus.scanning);
    } catch (error) {
      debugPrint('HERP BLE scan start failed: $error');
      await _resultsSubscription?.cancel();
      _resultsSubscription = null;
      _pluginIsScanning = false;
      _emitState(
        BleDiscoveryStatus.error,
        errorMessage: BleErrorFormatter.format(
          error,
          fallback: 'BLE scanning could not be started. Please check Bluetooth and permissions, then try again.',
        ),
      );
      rethrow;
    }
  }

  Future<void> _stopScanSessionInternal({required bool clearPeers}) async {
    _staleTimer?.cancel();
    _staleTimer = null;

    final sub = _resultsSubscription;
    _resultsSubscription = null;
    if (sub != null) {
      await sub.cancel();
    }

    if (_pluginIsScanning) {
      try {
        await _gateway.stopScan();
      } catch (_) {}
      _pluginIsScanning = false;
    }

    if (clearPeers) {
      _peersByNodeId.clear();
      _remoteIdToNodeId.clear();
      _latestObservations.clear();
      _selfRemoteIds.clear();
      _failedVerificationAt.clear();
      _emitPeers();
    }
  }

  void _startStaleTimer() {
    _staleTimer?.cancel();
    _staleTimer = Timer.periodic(staleCleanupInterval, (_) {
      pruneStaleDevices();
    });
  }

  void _handleScanObservations(List<BleScanObservation> observations) {
    if (_disposed || !_desiredScanning) return;

    _consecutiveErrors = 0;
    final now = _clock();
    var peersChanged = false;

    for (final observation in observations) {
      final remoteId = observation.remoteId.trim();
      if (remoteId.isEmpty) continue;

      if (_selfRemoteIds.contains(remoteId)) {
        continue;
      }

      if (!_isHerpCandidate(observation, remoteId)) {
        continue;
      }

      _latestObservations[remoteId] = observation;

      final tokenPrefix = _extractTokenPrefix(observation);

      // Fast path: remoteId is already verified in this discovery session.
      // Even if this scan packet temporarily omits serviceData, keep the known nodeId.
      final mappedNodeId = _remoteIdToNodeId[remoteId];
      if (mappedNodeId != null) {
        final existing = _peersByNodeId[mappedNodeId];
        if (existing != null) {
          _peersByNodeId[mappedNodeId] = existing.copyWith(
            device: observation.device ?? existing.device,
            remoteId: remoteId,
            advertisedName: _pickDisplayName(
              observation,
              fallback: existing.advertisedName,
            ),
            tokenPrefixHex: tokenPrefix ?? existing.tokenPrefixHex,
            rssi: observation.rssi,
            lastSeen: now,
          );
          peersChanged = true;
          continue;
        }
      }

      // Skip connecting if this compact token already matches our local phone ID.
      if (tokenPrefix != null &&
          _localNodeId != null &&
          HerpDiscoveryCodec.nodeIdMatchesPrefix(_localNodeId!, tokenPrefix)) {
        _selfRemoteIds.add(remoteId);
        continue;
      }

      // Trigger GATT verification once per newly seen remoteId.
      _scheduleVerification(remoteId);
    }

    if (peersChanged) {
      _emitPeers();
    }
  }

  bool _isHerpCandidate(BleScanObservation observation, String remoteId) {
    if (_remoteIdToNodeId.containsKey(remoteId)) {
      // Previously verified HERP peer whose packet temporarily lacks metadata.
      return true;
    }

    final herpUuid = BleConstants.herpServiceUuid.toLowerCase();
    final hasServiceUuid = observation.serviceUuids.any(
      (uuid) => uuid.toLowerCase() == herpUuid,
    );
    if (hasServiceUuid) return true;

    return _extractTokenPrefix(observation) != null;
  }

  String? _extractTokenPrefix(BleScanObservation observation) {
    final herpUuid = BleConstants.herpServiceUuid.toLowerCase();
    final data = observation.serviceData[herpUuid];
    if (data == null) return null;
    return HerpDiscoveryCodec.decodeTokenPrefixHex(data);
  }

  void _scheduleVerification(String remoteId) {
    if (_verifyingRemoteIds.contains(remoteId)) return;

    final lastFailed = _failedVerificationAt[remoteId];
    if (lastFailed != null &&
        _clock().difference(lastFailed) < verificationRetryCooldown) {
      return;
    }

    _verifyingRemoteIds.add(remoteId);
    unawaited(_verifyPeerNodeId(remoteId));
  }

  Future<void> _verifyPeerNodeId(String remoteId) async {
    try {
      final observation = _latestObservations[remoteId];
      if (observation == null || _disposed || !_desiredScanning) return;

      final verifiedRaw = await _gateway.verifyNodeId(observation);
      if (_disposed || !_desiredScanning) return;

      final verifiedNodeId = verifiedRaw?.trim().toLowerCase();
      if (verifiedNodeId == null || !isUuid(verifiedNodeId)) {
        _failedVerificationAt[remoteId] = _clock();
        return;
      }

      _localNodeId ??= (await _deviceIdentity.getDeviceId())
          .trim()
          .toLowerCase();
      if (verifiedNodeId == _localNodeId) {
        _selfRemoteIds.add(remoteId);
        _failedVerificationAt.remove(remoteId);
        return;
      }

      final latestObs = _latestObservations[remoteId] ?? observation;
      final tokenPrefix = _extractTokenPrefix(latestObs);

      // Verify compact token consistency if a token was advertised.
      if (tokenPrefix != null &&
          !HerpDiscoveryCodec.nodeIdMatchesPrefix(
            verifiedNodeId,
            tokenPrefix,
          )) {
        _failedVerificationAt[remoteId] = _clock();
        return;
      }

      final now = _clock();
      final existing = _peersByNodeId[verifiedNodeId];
      if (existing != null && existing.remoteId != remoteId) {
        // Rotating Bluetooth private address: remove stale remoteId mapping.
        _remoteIdToNodeId.remove(existing.remoteId);
      }

      _remoteIdToNodeId[remoteId] = verifiedNodeId;
      _failedVerificationAt.remove(remoteId);

      _peersByNodeId[verifiedNodeId] = DiscoveredHerpDevice(
        nodeId: verifiedNodeId,
        device: latestObs.device ?? existing?.device,
        remoteId: remoteId,
        advertisedName: _pickDisplayName(
          latestObs,
          fallback: existing?.advertisedName,
        ),
        tokenPrefixHex: tokenPrefix ?? existing?.tokenPrefixHex,
        rssi: latestObs.rssi,
        firstSeen: existing?.firstSeen ?? now,
        lastSeen: now,
      );

      _emitPeers();
    } catch (error) {
      debugPrint('HERP GATT verification failed for $remoteId: $error');
      _failedVerificationAt[remoteId] = _clock();
    } finally {
      _verifyingRemoteIds.remove(remoteId);
    }
  }

  String? _pickDisplayName(BleScanObservation observation, {String? fallback}) {
    final adv = observation.advertisedName?.trim();
    if (adv != null && adv.isNotEmpty) return adv;
    final platform = observation.platformName?.trim();
    if (platform != null && platform.isNotEmpty) return platform;
    return fallback;
  }

  void _handleScanStreamError(Object error) {
    if (_disposed) return;

    debugPrint('HERP BLE scan stream error: $error');
    _pluginIsScanning = false;
    _emitState(
      BleDiscoveryStatus.error,
      errorMessage: BleErrorFormatter.format(
        error,
        fallback: 'BLE scanning encountered an error. Please check Bluetooth and try again.',
      ),
    );

    if (_desiredScanning &&
        _adapterState == BluetoothAdapterState.on &&
        _consecutiveErrors < BleConstants.maxScanErrorRetries) {
      _consecutiveErrors++;
      _scheduleRestart(BleConstants.scanErrorRetryDelay);
    }
  }

  void _handlePluginScanningChanged(bool scanning) {
    if (_disposed) return;
    _pluginIsScanning = scanning;

    if (!scanning &&
        _desiredScanning &&
        _adapterState == BluetoothAdapterState.on &&
        _status != BleDiscoveryStatus.error) {
      // Unexpected scan stop/timeout while discovery is still desired.
      _scheduleRestart(BleConstants.bluetoothRecoveryDelay);
    } else if (scanning && _desiredScanning) {
      _emitState(BleDiscoveryStatus.scanning);
    } else if (!scanning && !_desiredScanning) {
      if (_adapterState == BluetoothAdapterState.on ||
          _adapterState == BluetoothAdapterState.unknown) {
        _emitState(BleDiscoveryStatus.idle);
      } else {
        _emitState(BleDiscoveryStatus.pausedBluetoothOff);
      }
    }
  }

  void _handleAdapterStateChanged(BluetoothAdapterState state) {
    if (_disposed) return;
    final previous = _adapterState;
    _adapterState = state;

    if (state != BluetoothAdapterState.on) {
      _restartTimer?.cancel();
      if (_pluginIsScanning || _resultsSubscription != null) {
        unawaited(_stopScanSessionInternal(clearPeers: false));
      }
      _emitState(
        state == BluetoothAdapterState.off ||
                state == BluetoothAdapterState.turningOff
            ? BleDiscoveryStatus.pausedBluetoothOff
            : BleDiscoveryStatus.idle,
        errorMessage: state == BluetoothAdapterState.off
            ? 'Bluetooth is turned off. Discovery will resume when enabled.'
            : null,
      );
      return;
    }

    // Bluetooth transitioned back ON.
    if (previous != BluetoothAdapterState.on && _desiredScanning) {
      _consecutiveErrors = 0;
      _scheduleRestart(BleConstants.bluetoothRecoveryDelay);
    } else if (!_desiredScanning) {
      _emitState(BleDiscoveryStatus.idle);
    }
  }

  void _scheduleRestart(Duration delay) {
    _restartTimer?.cancel();
    _restartTimer = Timer(delay, () {
      if (_disposed || !_desiredScanning) return;
      if (_adapterState != BluetoothAdapterState.on) return;
      unawaited(
        _enqueue(() async {
          if (_disposed || !_desiredScanning) return;
          if (_adapterState != BluetoothAdapterState.on) return;
          await _startScanSessionInternal();
        }).catchError((Object error) {
          debugPrint('HERP BLE scan restart failed: $error');
          _emitState(
            BleDiscoveryStatus.error,
            errorMessage: BleErrorFormatter.format(
              error,
              fallback: 'BLE scanning could not be restarted. Please check Bluetooth and try again.',
            ),
          );
        }),
      );
    });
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

  List<DiscoveredHerpDevice> _sortedPeers() {
    final peers = _peersByNodeId.values.toList()
      ..sort((a, b) => b.lastSeen.compareTo(a.lastSeen));
    return List<DiscoveredHerpDevice>.unmodifiable(peers);
  }

  void _emitPeers() {
    if (!_disposed && !_peersController.isClosed) {
      _peersController.add(_sortedPeers());
    }
  }

  void _emitState(BleDiscoveryStatus status, {String? errorMessage}) {
    _status = status;
    _errorMessage = errorMessage;
    if (!_disposed && !_stateController.isClosed) {
      _stateController.add(currentState);
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _desiredScanning = false;
    _restartTimer?.cancel();
    _staleTimer?.cancel();
    await _adapterSubscription?.cancel();
    await _scanningSubscription?.cancel();
    await _stopScanSessionInternal(clearPeers: false);
    await _peersController.close();
    await _stateController.close();
  }
}
