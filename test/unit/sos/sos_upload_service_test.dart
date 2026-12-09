import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/network/backend_client.dart';
import 'package:herp_mobile/core/network/connectivity_service.dart';
import 'package:herp_mobile/core/sos/backend_sender.dart';
import 'package:herp_mobile/core/sos/sos_upload_service.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/core/storage/sos_repository.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Network implements ConnectivityChecker, InternetChecker {
  bool online = false;
  final changes = StreamController<List<ConnectivityResult>>.broadcast();

  @override
  Future<List<ConnectivityResult>> checkConnectivity() async =>
      [online ? ConnectivityResult.wifi : ConnectivityResult.none];

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged => changes.stream;

  @override
  Future<bool> checkInternetReachability() async => online;
}

/// The backend: unreachable while offline.
class _Backend implements BackendClient {
  _Backend(this.network);
  final _Network network;
  int created = 0;

  @override
  Future<int> createIncident({
    required String title,
    required String description,
    required String type,
    double? latitude,
    double? longitude,
    String? address,
    Map<String, dynamic>? details,
  }) async {
    if (!network.online) {
      throw const BackendException(message: 'Failed host lookup');
    }
    return 100 + ++created;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('an SOS received offline is uploaded when internet returns', () async {
    await DatabaseService.instance.resetInstance();
    DatabaseService.instance.setTestDatabasePath(inMemoryDatabasePath);
    final repository = SosRepository.instance;
    final network = _Network();
    final backend = _Backend(network);
    final connectivity = ConnectivityService.test(
      connectivityChecker: network,
      internetChecker: network,
    );
    final uploads = SosUploadService.instance
      ..isLoggedIn = (() async => true)
      ..connectivity = connectivity;
    final originalClient = BackendSosSender.instance.client;
    BackendSosSender.instance.client = backend;
    addTearDown(() async {
      uploads.dispose();
      connectivity.stop();
      BackendSosSender.instance.client = originalClient;
      await DatabaseService.instance.resetDatabase();
      await DatabaseService.instance.resetInstance();
    });

    // Stored as phone C stores an SOS relayed over BLE.
    final sos = SosMessage(
      id: 'a0b1c2d3-e4f5-4a6b-8c7d-8e9f00112233',
      originDeviceId: '11111111-1111-4111-8111-111111111111',
      createdAt: DateTime.utc(2026, 12, 9, 10),
      route: const [
        '11111111-1111-4111-8111-111111111111',
        '22222222-2222-4222-8222-222222222222',
      ],
    );
    expect(await repository.saveSosIfNotExists(sos), isTrue);

    await uploads.init();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    var record = await repository.getBackendUploadBySosId(sos.id);
    expect(record?['status'], BackendUploadStatus.failed);
    expect(record?['next_retry_at'], isNotNull, reason: 'retry scheduled');

    network.online = true;
    network.changes.add([ConnectivityResult.wifi]);
    await Future<void>.delayed(const Duration(milliseconds: 600));

    record = await repository.getBackendUploadBySosId(sos.id);
    expect(record?['status'], BackendUploadStatus.uploaded);
    expect(record?['backend_incident_id'], '101');
    expect(backend.created, 1);
    expect(await repository.getPendingUploadSos(), isEmpty);
  });
}
