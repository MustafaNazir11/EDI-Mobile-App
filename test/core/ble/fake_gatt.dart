import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:herp_mobile/core/ble/ble_advertise_service.dart';
import 'package:herp_mobile/core/ble/ble_constants.dart';
import 'package:herp_mobile/core/ble/ble_discovery_service.dart';
import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_gatt_link.dart';
import 'package:herp_mobile/core/ble/ble_peer_directory.dart';
import 'package:herp_mobile/core/ble/ble_transfer.dart';
import 'package:herp_mobile/core/ble/ble_transfer_receiver.dart';
import 'package:herp_mobile/core/storage/partial_transfer_store.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

const nodeA = '11111111-1111-4111-8111-111111111111';
const nodeB = '22222222-2222-4222-8222-222222222222';

/// A scan result as a HERP phone advertises it.
BleAdvertisement herpAd(
  String nodeId, {
  String remoteId = 'AA:BB:CC:DD:EE:01',
  int rssi = -60,
  DateTime? seenAt,
}) => BleAdvertisement(
  remoteId: remoteId,
  serviceUuids: [BleConstants.herpServiceUuid.toUpperCase()],
  manufacturerData: {BleConstants.nodeIdManufacturerId: nodeIdToBytes(nodeId)},
  rssi: rssi,
  seenAt: seenAt,
);

/// A scan result as flutter_blue_plus reports a HERP phone.
ScanResult scanResult(String nodeId, DateTime timeStamp, {String? remoteId}) =>
    ScanResult(
      device: BluetoothDevice.fromId(remoteId ?? 'AA:BB:CC:DD:EE:01'),
      advertisementData: AdvertisementData(
        advName: '',
        txPowerLevel: null,
        appearance: null,
        connectable: true,
        manufacturerData: {
          BleConstants.nodeIdManufacturerId: nodeIdToBytes(nodeId),
        },
        serviceData: const {},
        serviceUuids: [Guid(BleConstants.herpServiceUuid)],
      ),
      rssi: -55,
      timeStamp: timeStamp,
    );

/// A remote HERP phone acting as GATT server: a real Phase 2a receiver whose
/// replies go to every connection, as flutter_ble_peripheral does.
class FakePeripheral {
  FakePeripheral({
    PartialTransferStore? store,
    void Function(SosMessage sos)? onSosStored,
  }) : store = store ?? InMemoryPartialTransferStore() {
    receiver = TransferReceiver(
      store: this.store,
      notify: _notifyAll,
      onSosStored: (sos) {
        stored.add(sos);
        onSosStored?.call(sos);
      },
    );
  }

  final PartialTransferStore store;
  late final TransferReceiver receiver;
  final List<SosMessage> stored = [];
  final List<FakeGattConnection> connections = [];
  final List<Uint8List> replies = [];

  /// Replies for which this returns true are lost on the air.
  bool Function(BleFrame reply)? dropReply;

  Future<void> _notifyAll(Uint8List bytes) async {
    replies.add(bytes);
    if (dropReply?.call(decodeFrame(bytes)) ?? false) return;
    for (final c in List.of(connections)) {
      c.notifyFromPeer(bytes);
    }
  }
}

class FakeGattConnection implements GattConnection {
  FakeGattConnection({
    this.remoteId = 'AA:BB:CC:DD:EE:01',
    this.mtu = 247,
    this.peripheral,
  }) {
    peripheral?.connections.add(this);
  }

  @override
  final String remoteId;

  @override
  int mtu;

  final FakePeripheral? peripheral;
  final StreamController<List<int>> _notifications = StreamController();
  final Completer<void> _disconnected = Completer();

  final List<Uint8List> writes = [];
  final List<bool> longFlags = [];
  int disconnectCalls = 0;
  int _activeWrites = 0;
  int maxConcurrentWrites = 0;

  /// When set, each write waits for this before completing.
  Completer<void>? writeGate;

  /// Writes after this many succeed fail with a GATT error.
  int? failAfterWrites;

  /// Drops the link right after this many writes.
  int? dropAfterWrites;

  bool get hasNotificationListener => _notifications.hasListener;
  bool get isDisconnected => _disconnected.isCompleted;

  List<BleFrame> get frames => [for (final w in writes) decodeFrame(w)];
  List<DataFrame> get dataFrames => frames.whereType<DataFrame>().toList();

  @override
  Stream<List<int>> get notifications => _notifications.stream;

  @override
  Future<void> get disconnected => _disconnected.future;

  @override
  Future<void> write(List<int> bytes, {required bool long}) async {
    if (isDisconnected) throw StateError('GATT error: disconnected');
    _activeWrites++;
    if (_activeWrites > maxConcurrentWrites) {
      maxConcurrentWrites = _activeWrites;
    }
    try {
      await writeGate?.future;
      final limit = failAfterWrites;
      if (limit != null && writes.length >= limit) {
        throw StateError('GATT error 133');
      }
      final frame = Uint8List.fromList(bytes);
      writes.add(frame);
      longFlags.add(long);
      final peer = peripheral;
      if (peer != null) unawaited(peer.receiver.handle(frame));
      if (dropAfterWrites != null && writes.length >= dropAfterWrites!) {
        dropLink();
      }
    } finally {
      _activeWrites--;
    }
  }

  /// A notification from the peer; truncated to what this link's MTU allows.
  void notifyFromPeer(Uint8List bytes) {
    if (isDisconnected) return;
    final room = maxWriteBytes(mtu);
    _notifications.add(bytes.length > room ? bytes.sublist(0, room) : bytes);
  }

  /// The radio link drops (peer out of range, peer app killed).
  void dropLink() {
    if (isDisconnected) return;
    _disconnected.complete();
    _notifications.close();
    peripheral?.connections.remove(this);
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    dropLink();
  }
}

class FakeGattConnector implements GattConnector {
  FakeGattConnector(this.onConnect);

  /// Builds the connection for a remote ID, or throws to fail the attempt.
  FutureOr<GattConnection> Function(String remoteId, int attempt) onConnect;
  final List<String> attempts = [];
  final List<FakeGattConnection> opened = [];
  int _open = 0;
  int maxOpenAtOnce = 0;

  @override
  Future<GattConnection> connect(String remoteId) async {
    attempts.add(remoteId);
    final connection = await onConnect(remoteId, attempts.length);
    if (connection is FakeGattConnection) {
      opened.add(connection);
      _open++;
      if (_open > maxOpenAtOnce) maxOpenAtOnce = _open;
      connection.disconnected.then((_) => _open--);
    }
    return connection;
  }
}

class FakeScanner implements BleScanner {
  final StreamController<List<BleAdvertisement>> controller =
      StreamController.broadcast();
  bool scanning = false;
  int starts = 0;
  int stops = 0;
  final List<bool> checkLocationFlags = [];

  /// Thrown by the next start, then cleared.
  Object? failNextStart;
  bool locationOff = false;

  bool get hasListener => controller.hasListener;

  @override
  Stream<List<BleAdvertisement>> get results => controller.stream;

  @override
  bool get isScanning => scanning;

  @override
  Future<void> start({bool checkLocationServices = true}) async {
    starts++;
    checkLocationFlags.add(checkLocationServices);
    final failure = failNextStart;
    if (failure != null) {
      failNextStart = null;
      throw failure;
    }
    if (locationOff && checkLocationServices) {
      throw const LocationServicesOffException();
    }
    scanning = true;
  }

  @override
  Future<void> stop() async {
    stops++;
    scanning = false;
  }

  void emit(List<BleAdvertisement> batch) => controller.add(batch);
}

/// This phone's GATT server as the transport sees it. Every (re)start or stop
/// drops connected senders, as closing a real GATT server does.
class FakeServerPort implements GattServerPort {
  // Synchronous, so a burst of writes reaches the transport before any
  // frame is processed.
  final StreamController<Uint8List> writesController =
      StreamController.broadcast(sync: true);

  /// Replies to the senders connected since the last (re)start.
  StreamController<Uint8List> notifications = StreamController.broadcast();
  final List<Uint8List> notified = [];
  final List<String> startedWith = [];
  final List<bool> restartFlags = [];
  String? startError;
  bool advertising = false;
  int stops = 0;

  /// (Re)starts that rebuilt the server, as opposed to no-op starts.
  int rebuilds = 0;

  bool get hasWriteListener => writesController.hasListener;
  List<BleFrame> get replies => [for (final n in notified) decodeFrame(n)];

  void _dropConnections() {
    notifications.close();
    notifications = StreamController.broadcast();
  }

  @override
  Future<String?> start(String nodeId, {bool restart = false}) async {
    startedWith.add(nodeId);
    restartFlags.add(restart);
    if (advertising && !restart) return null;
    _dropConnections();
    advertising = false;
    if (startError != null) return startError;
    rebuilds++;
    advertising = true;
    return null;
  }

  @override
  Future<void> stop() async {
    stops++;
    advertising = false;
    _dropConnections();
  }

  @override
  Stream<Uint8List> get frameWrites => writesController.stream;

  @override
  Future<void> notify(Uint8List frame) async {
    notified.add(frame);
    notifications.add(frame);
  }

  void write(BleFrame frame) => writesController.add(encodeFrame(frame));
}

/// flutter_ble_peripheral's native behaviour, as read from its source:
/// - start adds an advertisement and a HERP service without undoing an
///   earlier start;
/// - stop ends only the latest advertisement and closes the GATT server,
///   but throws before closing it while Bluetooth is off;
/// - Bluetooth off ends all advertising and leaves the GATT server unusable
///   while the plugin still holds it, so a service added to it later is lost.
class FakePeripheralDriver implements PeripheralDriver {
  bool supported = true;
  PeripheralBluetoothState permission = PeripheralBluetoothState.granted;
  PeripheralBluetoothState afterRequest = PeripheralBluetoothState.denied;
  bool bluetoothOn = true;

  /// The state the next start returns, then cleared; null means ready.
  PeripheralBluetoothState? nextStartState;
  bool throwOnNextStart = false;

  int advertisements = 0;
  bool _serverOpen = false;
  bool _serverStale = false;
  int _services = 0;
  bool _advertisingState = false;
  int starts = 0;
  int stops = 0;
  int permissionRequests = 0;
  final StreamController<GattWrite> writesController =
      StreamController.broadcast();

  /// HERP services a central would find.
  int get liveServices => _serverOpen && !_serverStale ? _services : 0;

  /// HERP services added, usable or not.
  int get services => _services;

  void turnBluetoothOff() {
    bluetoothOn = false;
    advertisements = 0;
    _advertisingState = false;
    if (_serverOpen) _serverStale = true;
  }

  void turnBluetoothOn() => bluetoothOn = true;

  @override
  Future<bool> get isSupported async => supported;

  @override
  Future<PeripheralBluetoothState> hasPermission() async => permission;

  @override
  Future<PeripheralBluetoothState> requestPermission() async {
    permissionRequests++;
    return permission = afterRequest;
  }

  @override
  Future<bool> get isBluetoothOn async => bluetoothOn;

  @override
  Future<bool> get isAdvertising async => _advertisingState;

  @override
  Future<PeripheralBluetoothState> start(String nodeId) async {
    starts++;
    if (!bluetoothOn) return PeripheralBluetoothState.turnedOff;
    if (throwOnNextStart) {
      throwOnNextStart = false;
      throw PlatformException(code: 'error', message: 'GATT failure');
    }
    final state = nextStartState;
    nextStartState = null;
    if (state != null) return state;
    advertisements++;
    _advertisingState = true;
    if (!_serverOpen) {
      _serverOpen = true;
      _serverStale = false;
      _services = 0;
    }
    _services++;
    return PeripheralBluetoothState.ready;
  }

  @override
  Future<void> stop() async {
    stops++;
    if (!bluetoothOn) {
      throw PlatformException(code: 'error', message: 'BT adapter is off');
    }
    if (advertisements > 0) advertisements--;
    _advertisingState = false;
    _serverOpen = false;
    _serverStale = false;
    _services = 0;
  }

  @override
  Stream<GattWrite> get writes => writesController.stream;

  @override
  Future<void> sendData(Uint8List data) async {}
}
