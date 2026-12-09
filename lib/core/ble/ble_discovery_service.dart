import 'dart:async';
import 'dart:developer';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:herp_mobile/core/ble/ble_constants.dart';
import 'package:herp_mobile/core/ble/ble_peer_directory.dart';

/// Location services are off. Android 11 and older need them on to deliver
/// any scan result; Android 12+ (BLUETOOTH_SCAN neverForLocation) does not.
class LocationServicesOffException implements Exception {
  const LocationServicesOffException();

  @override
  String toString() => 'Location services are off.';
}

/// BLE scanning, independent of the plugin.
abstract interface class BleScanner {
  /// Every batch of scan results while a scan runs.
  Stream<List<BleAdvertisement>> get results;

  bool get isScanning;

  /// Scans for HERP peers. Throws [LocationServicesOffException] when
  /// [checkLocationServices] is set and Location is off; other failures
  /// (permission denied, Bluetooth off) throw with the plugin's message.
  Future<void> start({bool checkLocationServices = true});

  Future<void> stop();
}

/// [BleScanner] on flutter_blue_plus. The plugin requests BLUETOOTH_SCAN and
/// BLUETOOTH_CONNECT (Android 12+) or ACCESS_FINE_LOCATION (Android 11 and
/// older) itself when the scan starts.
class FbpBleScanner implements BleScanner {
  @override
  Stream<List<BleAdvertisement>> get results => FlutterBluePlus.onScanResults
      .map((batch) => [for (final r in batch) toAdvertisement(r)]);

  @visibleForTesting
  static BleAdvertisement toAdvertisement(ScanResult r) => BleAdvertisement(
    remoteId: r.device.remoteId.str,
    serviceUuids: [for (final g in r.advertisementData.serviceUuids) g.str128],
    manufacturerData: r.advertisementData.manufacturerData,
    rssi: r.rssi,
    connectable: r.advertisementData.connectable,
    // Each batch repeats every device seen since the scan started; only the
    // timestamp tells which are still advertising.
    seenAt: r.timeStamp,
  );

  @override
  bool get isScanning => FlutterBluePlus.isScanningNow;

  @override
  Future<void> start({bool checkLocationServices = true}) async {
    try {
      await FlutterBluePlus.startScan(
        withServices: [Guid(BleConstants.herpServiceUuid)],
        // Every advertisement updates its result's timestamp, which keeps
        // peers fresh in the directory.
        continuousUpdates: true,
        androidCheckLocationServices: checkLocationServices,
      );
    } catch (error) {
      if ('$error'.contains('Location services')) {
        throw const LocationServicesOffException();
      }
      rethrow;
    }
  }

  @override
  Future<void> stop() => FlutterBluePlus.stopScan();
}

/// Keeps a HERP scan running and feeds the results into a [BlePeerDirectory].
///
/// A watchdog restarts a scan that stopped (another screen may stop the
/// shared scanner) and restarts long scans before Android downgrades them,
/// never more than once per [watchdogInterval], well inside Android's limit
/// of five scan starts per 30 seconds.
class BleDiscoveryService {
  BleDiscoveryService({
    required this.scanner,
    required this.directory,
    this.watchdogInterval = const Duration(seconds: 15),
    this.maxScanDuration = const Duration(minutes: 25),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final BleScanner scanner;
  final BlePeerDirectory directory;
  final Duration watchdogInterval;
  final Duration maxScanDuration;
  final DateTime Function() _now;

  StreamSubscription<List<BleAdvertisement>>? _results;
  Timer? _watchdog;
  DateTime? _scanStartedAt;
  bool _running = false;
  bool _starting = false;

  /// Why the last scan start failed, or null while scanning works.
  String? lastError;

  /// Set when Location was off; on Android 11 and older no peer is found
  /// until it is turned on.
  bool locationServicesOff = false;

  bool get isRunning => _running;

  Future<void> start() async {
    if (_running) return;
    _running = true;
    _results = scanner.results.listen((batch) {
      for (final ad in batch) {
        directory.observe(ad);
      }
    }, onError: (Object error) => lastError = 'Scan error: $error');
    _watchdog = Timer.periodic(watchdogInterval, (_) => _tick());
    await _startScan();
  }

  Future<void> _tick() async {
    if (!_running) return;
    directory.prune();
    final startedAt = _scanStartedAt;
    if (scanner.isScanning &&
        startedAt != null &&
        _now().difference(startedAt) >= maxScanDuration) {
      await _stopScan();
    }
    if (!scanner.isScanning) await _startScan();
  }

  Future<void> _startScan() async {
    if (_starting || !_running) return;
    _starting = true;
    try {
      try {
        await scanner.start();
        locationServicesOff = false;
      } on LocationServicesOffException {
        locationServicesOff = true;
        await scanner.start(checkLocationServices: false);
      }
      _scanStartedAt = _now();
      lastError = null;
    } on Object catch (error) {
      lastError = 'Could not scan for HERP phones: $error';
      log(lastError!);
    } finally {
      _starting = false;
    }
  }

  Future<void> _stopScan() async {
    try {
      await scanner.stop();
    } on Object catch (error) {
      log('Could not stop the BLE scan: $error');
    }
    _scanStartedAt = null;
  }

  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    _watchdog?.cancel();
    _watchdog = null;
    _results?.cancel().ignore();
    _results = null;
    await _stopScan();
  }
}
