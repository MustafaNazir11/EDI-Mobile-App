import 'dart:async';
import 'dart:developer';
import 'dart:typed_data';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:herp_mobile/core/ble/ble_constants.dart';
import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_frame_link.dart';
import 'package:herp_mobile/core/ble/ble_transfer.dart';

/// One connected HERP peer as a GATT client sees it, independent of the
/// plugin. Reply notifications are already subscribed.
abstract interface class GattConnection {
  String get remoteId;

  /// The negotiated ATT MTU, as read back from the stack.
  int get mtu;

  /// Notifications on the HERP reply characteristic, in arrival order.
  Stream<List<int>> get notifications;

  /// Completes when the link drops, for whatever reason.
  Future<void> get disconnected;

  /// One write with response to the HERP write characteristic. [long] uses a
  /// prepared (long) write. Completes when the peer's GATT layer accepted the
  /// bytes, which says nothing about whether the app stored them.
  Future<void> write(List<int> bytes, {required bool long});

  Future<void> disconnect();
}

abstract interface class GattConnector {
  /// Connects to [remoteId] and prepares the HERP service. Throws if the
  /// device cannot be reached or is not a HERP peer; leaves nothing
  /// connected when it throws.
  Future<GattConnection> connect(String remoteId);
}

class NotHerpPeerException implements Exception {
  const NotHerpPeerException(this.remoteId);

  final String remoteId;

  @override
  String toString() => 'Device $remoteId does not serve the HERP service.';
}

/// [FrameLink] over a [GattConnection]: the Phase 2a sender talks to a real
/// peer through it.
///
/// Writes go out strictly one at a time, in call order. A frame larger than
/// one write allows is refused rather than truncated. Once a write fails or
/// the link drops, the link is closed: later writes fail and [incoming]
/// completes, which the sender treats as a dead link.
class GattFrameLink implements FrameLink {
  GattFrameLink(this._connection) {
    _notifications = _connection.notifications.listen(
      (value) => _incoming.add(Uint8List.fromList(value)),
      onError: (Object error) => log('Notification error: $error'),
    );
    _connection.disconnected.then((_) => _closeLocal());
  }

  final GattConnection _connection;
  late final StreamSubscription<List<int>> _notifications;
  // Broadcast: each send() listens for its own replies. Replies arriving
  // while no send is listening belong to no transfer in progress.
  final StreamController<Uint8List> _incoming = StreamController.broadcast();
  Future<void> _tail = Future.value();
  bool _closed = false;
  bool _disconnectRequested = false;

  bool get isClosed => _closed;

  @override
  int get mtu => _connection.mtu;

  @override
  Stream<Uint8List> get incoming => _incoming.stream;

  @override
  Future<void> write(Uint8List frame, {bool long = false}) {
    final limit = long ? maxFrameBytes : maxWriteBytes(mtu);
    if (frame.length > limit) {
      return Future.error(
        ArgumentError(
          'Frame of ${frame.length} bytes exceeds the $limit-byte '
          '${long ? 'long write' : 'write'} limit.',
        ),
      );
    }
    final result = _tail.then((_) async {
      if (_closed) throw StateError('The BLE link is closed.');
      try {
        await _connection.write(frame, long: long);
      } on Object {
        await close();
        rethrow;
      }
    });
    _tail = result.then((_) {}, onError: (_) {});
    return result;
  }

  @override
  Future<void> close() async {
    await _closeLocal();
    if (_disconnectRequested) return;
    _disconnectRequested = true;
    try {
      await _connection.disconnect();
    } on Object catch (error) {
      log('Disconnect from ${_connection.remoteId} failed: $error');
    }
  }

  Future<void> _closeLocal() async {
    if (_closed) return;
    _closed = true;
    // Cancelling takes effect at once; nothing waits on its future.
    _notifications.cancel().ignore();
    await _incoming.close();
  }
}

/// [GattConnector] on flutter_blue_plus. Connecting asks Android for MTU 512
/// (the plugin's default); the value actually negotiated is read back.
class FbpGattConnector implements GattConnector {
  FbpGattConnector({
    this.connectTimeout = const Duration(seconds: 10),
    this.operationTimeoutSeconds = 10,
  });

  final Duration connectTimeout;
  final int operationTimeoutSeconds;

  @override
  Future<GattConnection> connect(String remoteId) async {
    final device = BluetoothDevice.fromId(remoteId);
    await device.connect(license: License.nonprofit, timeout: connectTimeout);
    try {
      try {
        await device.requestConnectionPriority(
          connectionPriorityRequest: ConnectionPriority.high,
        );
      } on Object catch (error) {
        log('Connection priority not raised: $error'); // optional speed-up
      }
      final services = await device.discoverServices(
        timeout: operationTimeoutSeconds,
      );
      final service = services
          .where((s) => s.uuid == Guid(BleConstants.herpServiceUuid))
          .firstOrNull;
      BluetoothCharacteristic? find(String uuid) => service?.characteristics
          .where((c) => c.uuid == Guid(uuid))
          .firstOrNull;
      final rx = find(BleConstants.rxCharacteristicUuid);
      final tx = find(BleConstants.txCharacteristicUuid);
      if (rx == null || tx == null) throw NotHerpPeerException(remoteId);

      final connection = _FbpGattConnection(
        device,
        rx,
        operationTimeoutSeconds,
      );
      // Listen before subscribing so no early notification is missed.
      final values = tx.onValueReceived.listen(connection._notifications.add);
      device.cancelWhenDisconnected(values);
      connection._onDispose = values.cancel;
      await tx.setNotifyValue(true, timeout: operationTimeoutSeconds);
      return connection;
    } on Object {
      try {
        await device.disconnect();
      } on Object catch (error) {
        log('Disconnect after failed setup failed: $error');
      }
      rethrow;
    }
  }
}

class _FbpGattConnection implements GattConnection {
  _FbpGattConnection(this._device, this._rx, this._timeoutSeconds) {
    _state = _device.connectionState.listen((state) {
      if (state == BluetoothConnectionState.disconnected) _markDisconnected();
    });
  }

  final BluetoothDevice _device;
  final BluetoothCharacteristic _rx;
  final int _timeoutSeconds;
  final StreamController<List<int>> _notifications = StreamController();
  final Completer<void> _disconnected = Completer();
  late final StreamSubscription<BluetoothConnectionState> _state;
  Future<void> Function()? _onDispose;

  void _markDisconnected() {
    if (_disconnected.isCompleted) return;
    _disconnected.complete();
    _state.cancel();
    _onDispose?.call();
    _notifications.close();
  }

  @override
  String get remoteId => _device.remoteId.str;

  @override
  int get mtu => _device.mtuNow;

  @override
  Stream<List<int>> get notifications => _notifications.stream;

  @override
  Future<void> get disconnected => _disconnected.future;

  @override
  Future<void> write(List<int> bytes, {required bool long}) =>
      _rx.write(bytes, allowLongWrite: long, timeout: _timeoutSeconds);

  @override
  Future<void> disconnect() async {
    try {
      await _device.disconnect();
    } finally {
      _markDisconnected();
    }
  }
}
