import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/device/device_identity.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/core/storage/sos_repository.dart';
import 'package:herp_mobile/core/transport/sos_peer_transport.dart';
import 'package:herp_mobile/core/transport/sos_relay_service.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';
import 'package:herp_mobile/features/sos/services/queued_sos_sender.dart';
import 'package:herp_mobile/features/sos/services/sos_creation_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const phoneA = '11111111-1111-4111-8111-111111111111';
const phoneB = '22222222-2222-4222-8222-222222222222';

class _Identity implements DeviceIdentityProvider {
  @override
  Future<String> getDeviceId() async => phoneA;
}

class _RecordingTransport implements SosPeerTransport {
  final sent = <(String, String)>[];

  @override
  Future<SendResult> sendSos(SosMessage sos, String recipientNodeId) async {
    sent.add((sos.id, recipientNodeId));
    return const SendResult(success: true);
  }
}

void main() {
  late _RecordingTransport transport;
  late List<String> inRange;
  late SosRelayService relay;
  late bool storageReady;
  late QueuedSosSender sender;
  final repository = SosRepository.instance;

  Future<SosMessage> createSos() => SosCreationService(
    deviceIdentity: _Identity(),
  ).buildSos(category: 'Fire', description: 'Smoke in block C');

  Future<List<Map<String, dynamic>>> deliveries() async =>
      (await DatabaseService.instance.database).query('deliveries');

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    await DatabaseService.instance.resetInstance();
    DatabaseService.instance.setTestDatabasePath(inMemoryDatabasePath);
    await DatabaseService.instance.database;
    transport = _RecordingTransport();
    inRange = [phoneB];
    relay = SosRelayService(
      transport: transport,
      peerIds: () => inRange,
      nodeId: () async => phoneA,
    );
    storageReady = true;
    sender = QueuedSosSender(relay: relay, storageReady: () => storageReady);
  });

  tearDown(() async {
    await DatabaseService.instance.resetDatabase();
    await DatabaseService.instance.resetInstance();
  });

  test('submission persists the SOS, queues it and sends it', () async {
    final sos = await createSos();
    final result = await sender.send(sos);
    expect(result.isAccepted, isTrue);
    expect(result.message, contains('queued for 1 nearby'));

    final saved = await repository.getSosById(sos.id);
    expect(saved?.encode(), sos.encode());
    final rows = await deliveries();
    expect(rows.single['recipient_node_id'], phoneB);

    await relay.pump();
    expect(transport.sent, [(sos.id, phoneB)]);
    expect((await deliveries()).single['status'], DeliveryStatus.success);
  });

  test('no peer in range: saved now, queued later', () async {
    inRange = [];
    final sos = await createSos();
    final result = await sender.send(sos);
    expect(result.isAccepted, isTrue);
    expect(result.message, contains('No HERP phone is in range'));
    expect(await repository.getSosById(sos.id), isNotNull);
    expect(await deliveries(), isEmpty);

    inRange = [phoneB];
    await relay.tick();
    expect(transport.sent, [(sos.id, phoneB)]);
  });

  test('storage not ready: nothing saved, nothing claimed', () async {
    storageReady = false;
    final sos = await createSos();
    final result = await sender.send(sos);
    expect(result.isAccepted, isFalse);
    expect(result.message, contains('not ready'));
    expect(await repository.getSosById(sos.id), isNull);
  });

  test('a duplicate SOS is not saved or queued twice', () async {
    final sos = await createSos();
    expect((await sender.send(sos)).isAccepted, isTrue);
    final again = await sender.send(sos);
    expect(again.isAccepted, isFalse);
    expect(again.message, contains('already saved'));
    expect(await deliveries(), hasLength(1));
  });
}
