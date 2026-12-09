import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_advertise_service.dart';
import 'package:herp_mobile/core/ble/ble_constants.dart';

// These run the real flutter_ble_peripheral Dart code against mocked
// platform channels, so they check what reaches the native side.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const writesChannel = EventChannel(
    'dev.steenbakker.flutter_ble_peripheral/ble_data_received',
  );
  const methods = MethodChannel(
    'dev.steenbakker.flutter_ble_peripheral/ble_state',
  );

  late BleAdvertiseService service;
  late int nativeListens;
  late int nativeCancels;
  MockStreamHandlerEventSink? nativeSink;

  setUp(() {
    service = BleAdvertiseService(FlutterBlePeripheralDriver());
    nativeListens = 0;
    nativeCancels = 0;
    nativeSink = null;
    messenger.setMockStreamHandler(
      writesChannel,
      MockStreamHandler.inline(
        onListen: (_, events) {
          nativeListens++;
          nativeSink = events;
        },
        onCancel: (_) => nativeCancels++,
      ),
    );
  });

  tearDown(() {
    messenger.setMockStreamHandler(writesChannel, null);
    messenger.setMockMethodCallHandler(methods, null);
  });

  void nativeWrite(String characteristicUuid, List<int> data) =>
      nativeSink!.success({
        'characteristicUuid': characteristicUuid,
        'data': Uint8List.fromList(data),
      });

  test('transport and screen share one native write listener', () async {
    final frames = <Uint8List>[];
    final transport = service.frameWrites.listen(frames.add);
    final screen = service.receivedData.listen((_) {});
    await pumpEventQueue();
    expect(nativeListens, 1, reason: 'a second native listen would steal it');

    // The screen closing must not silence the transport.
    await screen.cancel();
    await pumpEventQueue();
    expect(nativeCancels, 0);

    nativeWrite(BleConstants.rxCharacteristicUuid, [1, 2, 3]);
    await pumpEventQueue();
    expect(frames, [
      [1, 2, 3],
    ]);

    await transport.cancel();
    await pumpEventQueue();
    expect(nativeCancels, 1, reason: 'released once nobody listens');
  });

  test('frameWrites carries only the RX characteristic', () async {
    final frames = <Uint8List>[];
    final sub = service.frameWrites.listen(frames.add);
    await pumpEventQueue();
    nativeWrite(BleConstants.txCharacteristicUuid, [9]);
    nativeWrite(BleConstants.rxCharacteristicUuid.toUpperCase(), [7]);
    await pumpEventQueue();
    expect(frames, [
      [7],
    ]);
    await sub.cancel();
  });

  test('notifications name the TX characteristic explicitly', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call);
      return null;
    });

    await service.notify(Uint8List.fromList([5, 6]));

    final send = calls.singleWhere((c) => c.method == 'sendData');
    final args = send.arguments as Map;
    expect(args['characteristicUuid'], BleConstants.txCharacteristicUuid);
    expect(args['data'], [5, 6]);
  });
}
