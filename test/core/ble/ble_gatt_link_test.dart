import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_gatt_link.dart';

import 'fake_gatt.dart';

Uint8List bytes(int length, [int fill = 1]) =>
    Uint8List.fromList(List.filled(length, fill));

void main() {
  test('writes go out one at a time, in call order', () async {
    final connection = FakeGattConnection()..writeGate = Completer();
    final link = GattFrameLink(connection);
    final done = [for (var i = 0; i < 4; i++) link.write(bytes(10, i))];
    await pumpEventQueue();
    connection.writeGate!.complete();
    await Future.wait(done);
    expect(connection.maxConcurrentWrites, 1);
    expect([for (final w in connection.writes) w.first], [0, 1, 2, 3]);
    await link.close();
  });

  test('frame size follows the MTU; oversized frames are refused', () async {
    final connection = FakeGattConnection(mtu: 23);
    final link = GattFrameLink(connection);
    expect(link.mtu, 23);
    await link.write(bytes(20));
    await expectLater(link.write(bytes(21)), throwsArgumentError);
    await link.write(bytes(60), long: true);
    await expectLater(
      link.write(bytes(maxFrameBytes + 1), long: true),
      throwsArgumentError,
    );
    expect(connection.writes.map((w) => w.length), [20, 60]);
    expect(connection.longFlags, [false, true]);

    // The MTU is read live: a larger MTU allows larger writes.
    connection.mtu = 247;
    await link.write(bytes(244));
    await expectLater(link.write(bytes(245)), throwsArgumentError);
    expect(link.isClosed, isFalse, reason: 'a refused frame is not a failure');
    await link.close();
  });

  test('delivers several notifications in arrival order', () async {
    final connection = FakeGattConnection();
    final link = GattFrameLink(connection);
    final received = <List<int>>[];
    link.incoming.listen(received.add);
    for (var i = 0; i < 5; i++) {
      connection.notifyFromPeer(bytes(3, i));
    }
    await pumpEventQueue();
    expect([for (final r in received) r.first], [0, 1, 2, 3, 4]);
    await link.close();
  });

  test('a failed write closes the link and fails queued writes', () async {
    final connection = FakeGattConnection()..failAfterWrites = 1;
    final link = GattFrameLink(connection);
    var incomingDone = false;
    link.incoming.listen(null, onDone: () => incomingDone = true);
    final first = link.write(bytes(5));
    final second = link.write(bytes(5));
    final third = link.write(bytes(5));
    await first;
    await expectLater(second, throwsStateError);
    await expectLater(third, throwsStateError);
    expect(link.isClosed, isTrue);
    expect(incomingDone, isTrue);
    expect(connection.isDisconnected, isTrue);
    expect(connection.disconnectCalls, 1);
    expect(connection.hasNotificationListener, isFalse);
  });

  test('a dropped link closes it and releases the subscription', () async {
    final connection = FakeGattConnection();
    final link = GattFrameLink(connection);
    var incomingDone = false;
    link.incoming.listen(null, onDone: () => incomingDone = true);
    connection.dropLink();
    await pumpEventQueue();
    expect(link.isClosed, isTrue);
    expect(incomingDone, isTrue);
    expect(connection.hasNotificationListener, isFalse);
    await expectLater(link.write(bytes(5)), throwsStateError);
  });

  test('close disconnects exactly once', () async {
    final connection = FakeGattConnection();
    final link = GattFrameLink(connection);
    await link.close();
    await link.close();
    expect(connection.disconnectCalls, 1);
    expect(connection.hasNotificationListener, isFalse);
  });
}
