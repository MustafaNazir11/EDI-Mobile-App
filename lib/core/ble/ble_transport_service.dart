import 'dart:async';
import 'dart:developer';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:herp_mobile/core/ble/ble_advertise_service.dart';
import 'package:herp_mobile/core/ble/ble_discovery_service.dart';
import 'package:herp_mobile/core/ble/ble_gatt_link.dart';
import 'package:herp_mobile/core/ble/ble_peer_connector.dart';
import 'package:herp_mobile/core/ble/ble_peer_directory.dart';
import 'package:herp_mobile/core/ble/ble_permissions.dart';
import 'package:herp_mobile/core/ble/ble_transfer_receiver.dart';
import 'package:herp_mobile/core/device/device_identity.dart';
import 'package:herp_mobile/core/storage/partial_transfer_store.dart';
import 'package:herp_mobile/core/storage/sqlite_partial_transfer_store.dart';
import 'package:herp_mobile/core/transport/sos_relay_service.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

enum BleTransportState { stopped, starting, running, failed }

class BleTransportStatus {
  const BleTransportStatus(this.state, [this.problems = const []]);

  final BleTransportState state;

  /// What the user should fix; empty when everything works.
  final List<String> problems;

  @override
  String toString() => '${state.name}${problems.isEmpty ? '' : ': $problems'}';
}

/// Runs the BLE transport for the whole app, independent of any screen:
///
/// - receiving: advertises this phone's node ID, serves the HERP GATT
///   service, and hands every written frame to the Phase 2a
///   [TransferReceiver] (backed by persistent partial-transfer storage);
/// - discovery: keeps [directory] filled with nearby HERP peers;
/// - sending: [peers] connects to a peer by node ID and runs the Phase 2a
///   sender over a real GATT link.
///
/// Problems (no permission, Bluetooth off, no advertising support) are
/// reported in [status], never thrown. [status] is running only while this
/// phone advertises and serves the HERP service. When Bluetooth goes off the
/// transport reports it; when Bluetooth returns the GATT server is rebuilt
/// from scratch. A watchdog retries anything that failed, at most once per
/// [watchdogInterval].
class BleTransportService {
  BleTransportService({
    required this.server,
    required this.scanner,
    required this.connector,
    required this.store,
    required this.nodeId,
    this.bluetoothOn,
    this.watchdogInterval = const Duration(seconds: 15),
    this.maxPendingWrites = 256,
    this.onSosStored,
    this.permissions,
  });

  /// Member 2's runtime permission check: prompts when [request], otherwise
  /// only checks. Location being off is not a blocker here; discovery reports
  /// it on its own, and advertising does not need it.
  static Future<String?> checkBlePermissions({required bool request}) async {
    final permissions = BlePermissions();
    final result = request
        ? await permissions.ensurePermissions()
        : await permissions.checkPermissions();
    if (result.isGranted ||
        result.state == BlePermissionState.locationServiceDisabled) {
      return null;
    }
    return result.message ?? 'Bluetooth permissions were not granted.';
  }

  static final BleTransportService instance = BleTransportService(
    server: BleAdvertiseService.shared,
    scanner: FbpBleScanner(),
    connector: FbpGattConnector(),
    store: SqlitePartialTransferStore(),
    nodeId: PersistentDeviceIdentityProvider.shared.getDeviceId,
    bluetoothOn: FlutterBluePlus.adapterState
        .where(
          (state) =>
              state == BluetoothAdapterState.on ||
              state == BluetoothAdapterState.off,
        )
        .map((state) => state == BluetoothAdapterState.on),
    onSosStored: (sos) => SosRelayService.instance.onSosStored(sos),
    permissions: checkBlePermissions,
  );

  final GattServerPort server;
  final BleScanner scanner;
  final GattConnector connector;
  final PartialTransferStore store;

  /// This phone's persistent HERP node ID (Member 1's identity provider).
  final Future<String> Function() nodeId;

  /// Whether the Bluetooth adapter is on. Off marks the GATT server lost;
  /// on rebuilds it.
  final Stream<bool>? bluetoothOn;
  final Duration watchdogInterval;

  /// Written frames waiting for the receiver. Beyond this a frame is dropped
  /// and logged; the protocol recovers it (NACK or resume), and memory stays
  /// bounded.
  final int maxPendingWrites;

  /// Called once for each SOS newly stored from a peer, after it is stored
  /// and MESSAGE_ACK was sent; the app instance relays it.
  final void Function(SosMessage sos)? onSosStored;

  /// Returns null when BLE permissions are granted, otherwise what the user
  /// must fix. Asked with request: true once per app run (it may prompt);
  /// watchdog retries only check, so a refusal is never re-prompted.
  final Future<String?> Function({required bool request})? permissions;

  final ValueNotifier<BleTransportStatus> status = ValueNotifier(
    const BleTransportStatus(BleTransportState.stopped),
  );

  /// Nearby HERP peers, refreshed whenever the directory changes. Exists
  /// before [start], so a screen can listen at once; empty while stopped.
  final ValueNotifier<List<BlePeer>> nearbyPeers = ValueNotifier(const []);

  String? _ownNodeId;
  TransferReceiver? _receiver;
  BleDiscoveryService? _discovery;
  BlePeerDirectory? _directory;
  BlePeerConnector? _peers;
  StreamSubscription<Uint8List>? _writes;
  StreamSubscription<bool>? _adapter;
  StreamSubscription<void>? _peerChanges;
  bool _permissionsRequested = false;
  Timer? _watchdog;
  bool _wanted = false;
  bool _bluetoothOff = false;
  String? _setupProblem;
  String? _advertisingProblem;
  int _pendingWrites = 0;
  int _droppedWrites = 0;
  // Lifecycle steps (start, stop, watchdog, Bluetooth changes) run one at a
  // time, in order.
  Future<void> _tail = Future.value();

  /// Nearby HERP peers. Null until started.
  BlePeerDirectory? get directory => _directory;

  /// Sends to peers by node ID. Null until started.
  BlePeerConnector? get peers => _peers;

  int get droppedWrites => _droppedWrites;

  Future<void> _serialized(Future<void> Function() step) =>
      _tail = _tail.then((_) => step()).catchError((Object error) {
        log('BLE transport step failed: $error');
      });

  /// Starts the transport. Calling it again while started does nothing.
  Future<void> start() => _serialized(() async {
    if (_wanted) return;
    _wanted = true;
    status.value = const BleTransportStatus(BleTransportState.starting);
    _adapter ??= bluetoothOn?.listen(
      (on) => _serialized(() => _onBluetooth(on)),
    );
    _watchdog ??= Timer.periodic(watchdogInterval, (_) => _serialized(_check));
    await _bringUp();
  });

  Future<void> _bringUp({bool restart = false}) async {
    try {
      final check = permissions;
      if (check != null) {
        final denied = await check(request: !_permissionsRequested);
        _permissionsRequested = true;
        if (denied != null) {
          _setupProblem = denied; // the watchdog re-checks
          _publishStatus();
          return;
        }
      }
      final ownNodeId = _ownNodeId ??= await nodeId();
      _receiver ??= TransferReceiver(
        store: store,
        notify: server.notify,
        onSosStored: onSosStored,
      );
      _writes ??= server.frameWrites.listen(
        _onWrite,
        onError: (Object error) => log('GATT write stream error: $error'),
      );
      final directory = _directory ??= BlePeerDirectory(ownNodeId: ownNodeId);
      _peerChanges ??= directory.onChanged.listen(
        (_) => nearbyPeers.value = directory.peers,
      );
      _peers ??= BlePeerConnector(directory: _directory!, connector: connector);
      _discovery ??= BleDiscoveryService(
        scanner: scanner,
        directory: _directory!,
        watchdogInterval: watchdogInterval,
      );
      _setupProblem = null;
      if (!_bluetoothOff) await _advertise(restart: restart);
      await _discovery!.start();
    } on Object catch (error, stack) {
      log('BLE transport failed to start', error: error, stackTrace: stack);
      _setupProblem = 'BLE transport failed to start: $error';
    }
    _publishStatus();
  }

  Future<void> _advertise({bool restart = false}) async {
    try {
      _advertisingProblem = await server.start(_ownNodeId!, restart: restart);
    } on Object catch (error) {
      _advertisingProblem = 'BLE advertising failed: $error';
    }
  }

  Future<void> _onBluetooth(bool on) async {
    if (!_wanted) return;
    if (!on) {
      // Android drops the advertisement and the GATT server with the radio.
      _bluetoothOff = true;
      _advertisingProblem = null;
      _publishStatus();
      return;
    }
    if (!_bluetoothOff) return; // no change
    _bluetoothOff = false;
    // The old GATT server is unusable after Bluetooth was off: rebuild it.
    await _bringUp(restart: true);
  }

  void _publishStatus() {
    if (!_wanted) return;
    final discovery = _discovery;
    final problems = [
      ?_setupProblem,
      if (_bluetoothOff)
        'Bluetooth is off. Turn on Bluetooth to reach nearby HERP phones.',
      ?_advertisingProblem,
      ?discovery?.lastError,
      if (discovery?.locationServicesOff ?? false)
        'Location is off. On Android 11 and older, turn it on to find '
            'nearby HERP phones.',
    ];
    // Running means other phones can reach this one.
    final serving =
        _setupProblem == null && !_bluetoothOff && _advertisingProblem == null;
    status.value = BleTransportStatus(
      serving ? BleTransportState.running : BleTransportState.failed,
      problems,
    );
  }

  Future<void> _check() async {
    if (!_wanted || _bluetoothOff) return;
    if (_setupProblem != null) return _bringUp();
    // A no-op while healthy; restarts advertising that failed or that
    // something else stopped.
    await _advertise();
    _publishStatus();
  }

  void _onWrite(Uint8List bytes) {
    final receiver = _receiver;
    if (receiver == null) return;
    if (_pendingWrites >= maxPendingWrites) {
      _droppedWrites++;
      log('BLE receive backlog full; frame dropped ($_droppedWrites total).');
      return;
    }
    _pendingWrites++;
    receiver.handle(bytes).whenComplete(() => _pendingWrites--);
  }

  /// Stops advertising and scanning and releases every subscription. Partial
  /// transfers stay stored, so senders resume after the next [start].
  Future<void> stop() => _serialized(() async {
    _wanted = false;
    _bluetoothOff = false;
    _advertisingProblem = null;
    status.value = const BleTransportStatus(BleTransportState.stopped);
    _watchdog?.cancel();
    _watchdog = null;
    _adapter?.cancel().ignore();
    _adapter = null;
    _writes?.cancel().ignore();
    _writes = null;
    _peerChanges?.cancel().ignore();
    _peerChanges = null;
    nearbyPeers.value = const [];
    await _discovery?.stop();
    try {
      await server.stop();
    } on Object catch (error) {
      log('Could not stop advertising: $error');
    }
  });
}
