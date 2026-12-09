import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_frame_link.dart';
import 'package:herp_mobile/core/ble/ble_transfer.dart';
import 'package:herp_mobile/core/ble/ble_transfer_receiver.dart';
import 'package:herp_mobile/core/storage/partial_transfer_store.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

typedef FramePredicate = bool Function(BleFrame frame);

/// A predicate that matches the first [times] frames for which [test] holds.
FramePredicate firstN(int times, FramePredicate test) {
  var left = times;
  return (frame) {
    if (left == 0 || !test(frame)) return false;
    left--;
    return true;
  };
}

bool isData(BleFrame f) => f is DataFrame;

/// A fake GATT server, modelled on flutter_ble_peripheral: writes carry no
/// sender identity and every reply is notified to every connected link.
class FakeGattServer {
  FakeGattServer({
    PartialTransferStore? store,
    TransferConfig config = const TransferConfig(),
    DateTime Function()? now,
  }) : store = store ?? InMemoryPartialTransferStore() {
    receiver = TransferReceiver(
      store: this.store,
      notify: broadcast,
      config: config,
      now: now,
      onSosStored: storedSos.add,
    );
  }

  final PartialTransferStore store;
  late final TransferReceiver receiver;

  /// Every SOS the receiver reported as newly stored.
  final List<SosMessage> storedSos = [];

  /// Every reply the receiver notified, before any per-link truncation.
  final List<Uint8List> replies = [];

  final List<FakeFrameLink> _links = [];

  FakeFrameLink connect({int mtu = 247}) {
    final link = FakeFrameLink._(this, mtu);
    _links.add(link);
    return link;
  }

  /// Notifies every connected link, as the plugin does. Tests may call it to
  /// inject a reply from another transfer.
  Future<void> broadcast(Uint8List bytes) async {
    replies.add(bytes);
    for (final link in List.of(_links)) {
      link._deliver(bytes);
    }
  }

  List<int> get oversizedReplies => [
    for (final r in replies)
      if (r.length > 20) r.length,
  ];
}

class FakeFrameLink implements FrameLink {
  FakeFrameLink._(this._server, this.mtu);

  final FakeGattServer _server;

  @override
  final int mtu;

  final StreamController<Uint8List> _incoming = StreamController.broadcast();

  /// Writes the sender made, in order (including ones then dropped).
  final List<BleFrame> writes = [];
  final List<BleFrame> longWrites = [];

  FramePredicate? dropWrite;
  FramePredicate? duplicateWrite;

  /// Flips a bit, so the receiver sees a frame with a bad CRC.
  FramePredicate? corruptWrite;

  /// Holds the frame back and delivers it after the next write (reordering).
  FramePredicate? deferWrite;
  FramePredicate? dropReply;

  /// Called after each write is handed to the receiver.
  void Function(BleFrame frame)? afterWrite;

  bool failWrites = false;
  bool _closed = false;
  final List<Uint8List> _deferred = [];

  List<DataFrame> get dataWrites => writes.whereType<DataFrame>().toList();

  @override
  Stream<Uint8List> get incoming => _incoming.stream;

  @override
  Future<void> write(Uint8List bytes, {bool long = false}) async {
    if (_closed || failWrites) throw StateError('Link is closed.');
    final limit = long ? maxFrameBytes : maxWriteBytes(mtu);
    if (bytes.length > limit) {
      throw StateError('Write of ${bytes.length} bytes exceeds $limit.');
    }
    final frame = decodeFrame(bytes);
    writes.add(frame);
    if (long) longWrites.add(frame);
    if (!(dropWrite?.call(frame) ?? false)) {
      var out = bytes;
      if (corruptWrite?.call(frame) ?? false) {
        out = Uint8List.fromList(bytes)..[bytes.length - 5] ^= 0x01;
      }
      if (deferWrite?.call(frame) ?? false) {
        _deferred.add(out);
      } else {
        unawaited(_server.receiver.handle(out));
        if (duplicateWrite?.call(frame) ?? false) {
          unawaited(_server.receiver.handle(out));
        }
        for (final held in _deferred) {
          unawaited(_server.receiver.handle(held));
        }
        _deferred.clear();
      }
    }
    afterWrite?.call(frame);
  }

  void _deliver(Uint8List bytes) {
    if (_closed) return;
    if (dropReply?.call(decodeFrame(bytes)) ?? false) return;
    // A notification longer than this link's MTU allows is truncated.
    final room = maxWriteBytes(mtu);
    _incoming.add(bytes.length > room ? bytes.sublist(0, room) : bytes);
  }

  /// Simulates the link dropping: writes fail and [incoming] closes.
  void disconnect() {
    if (_closed) return;
    _closed = true;
    _server._links.remove(this);
    _incoming.close();
  }

  @override
  Future<void> close() async => disconnect();
}

const testSosId = '3f1c2b7a-9d4e-4c1a-8b6f-2e5d7a9c0b11';

/// An SOS whose encoded size grows with [descriptionLength].
SosMessage testSos({
  String id = testSosId,
  int descriptionLength = 300,
  List<String> route = const ['node-a'],
}) => SosMessage(
  id: id,
  originDeviceId: 'node-a',
  createdAt: DateTime.utc(2026, 12, 8, 10),
  category: 'Medical',
  description: 'd' * descriptionLength,
  peopleAffected: 2,
  latitude: 18.52,
  longitude: 73.85,
  route: route,
);

Uint8List bytesOf(SosMessage sos) =>
    Uint8List.fromList(utf8.encode(sos.encode()));
