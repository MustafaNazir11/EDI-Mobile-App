import 'dart:async';

import 'package:flutter/material.dart';

import '../ble/ble_transport_service.dart';
import '../network/connectivity_service.dart';
import '../sos/sos_upload_service.dart';
import '../storage/database_service.dart';
import '../storage/recovery_service.dart';
import '../transport/sos_relay_service.dart';

enum StorageState { starting, ready, failed }

/// Starts background services after the UI is already showing.
///
/// Nothing here may delay `runApp`, and no network step may delay local
/// storage: connectivity is started on its own, storage is opened first, and
/// recovery and cloud uploads start only once storage is ready. A failure in
/// one service is logged and does not stop the others.
class AppStartup {
  AppStartup({
    required this.openDatabase,
    required this.startConnectivity,
    required this.expireOldSos,
    required this.startRecovery,
    required this.startUploads,
    this.startBleTransport,
  });

  /// SOS age after which it is no longer forwarded, and how long an expired
  /// SOS is kept before deletion.
  // shortcut: fixed policy values, to be agreed by the team for real
  // disaster durations.
  static const sosMaxAge = Duration(hours: 72);
  static const sosRetention = Duration(days: 30);

  static final AppStartup instance = AppStartup(
    openDatabase: () => DatabaseService.instance.database,
    startConnectivity: ConnectivityService.instance.start,
    expireOldSos: () => DatabaseService.instance.expireSos(
      maxAge: sosMaxAge,
      retention: sosRetention,
    ),
    startRecovery: RecoveryService.instance.init,
    startUploads: SosUploadService.instance.init,
    startBleTransport: () async {
      await BleTransportService.instance.start();
      SosRelayService.instance.start();
    },
  );

  final Future<void> Function() openDatabase;
  final Future<void> Function() startConnectivity;
  final Future<void> Function() expireOldSos;
  final Future<void> Function() startRecovery;
  final Future<void> Function() startUploads;

  /// Starts the offline BLE transport (receiving needs storage). Optional so
  /// tests and builds without Bluetooth can leave it out.
  final Future<void> Function()? startBleTransport;

  /// Whether SOS messages can be saved on this phone. Anything that stores an
  /// SOS must not report success unless this is [StorageState.ready] and the
  /// save itself succeeded.
  final ValueNotifier<StorageState> storage = ValueNotifier(
    StorageState.starting,
  );

  /// Why storage failed, when [storage] is [StorageState.failed].
  Object? storageError;

  bool _connectivityStarted = false;
  bool _servicesStarted = false;

  /// Runs once at launch, after `runApp`. Completes when storage-dependent
  /// services have started; never waits for the network.
  Future<void> run() async {
    if (!_connectivityStarted) {
      _connectivityStarted = true;
      unawaited(_guard('connectivity', startConnectivity));
    }
    await openStorage();
  }

  /// Opens storage, then starts the services that need it. Safe to call again
  /// to retry after a failure.
  Future<void> openStorage() async {
    if (storage.value == StorageState.ready) return;
    storage.value = StorageState.starting;
    try {
      await openDatabase();
    } catch (error, stack) {
      storageError = error;
      storage.value = StorageState.failed;
      debugPrint('HERP storage unavailable: $error\n$stack');
      return;
    }
    storageError = null;
    storage.value = StorageState.ready;

    if (_servicesStarted) return;
    _servicesStarted = true;
    await _guard('expiry', expireOldSos);
    await _guard('recovery', startRecovery);
    final startBle = startBleTransport;
    if (startBle != null) unawaited(_guard('BLE transport', startBle));
    // Cloud sync is optional; it must never hold up anything local.
    unawaited(_guard('uploads', startUploads));
  }

  Future<void> _guard(String name, Future<void> Function() start) async {
    try {
      await start();
    } catch (error, stack) {
      debugPrint('HERP $name failed to start: $error\n$stack');
    }
  }
}

/// Shows a persistent warning above every screen while SOS storage is
/// unavailable, with a way to retry.
class StorageStatusBanner extends StatelessWidget {
  const StorageStatusBanner({
    super.key,
    required this.startup,
    required this.child,
  });

  final AppStartup startup;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<StorageState>(
      valueListenable: startup.storage,
      builder: (context, state, _) {
        if (state != StorageState.failed) return child;
        final colors = Theme.of(context).colorScheme;
        return Column(
          children: [
            Material(
              color: colors.errorContainer,
              child: SafeArea(
                bottom: false,
                child: ListTile(
                  leading: Icon(Icons.error_outline, color: colors.error),
                  title: const Text('SOS storage is unavailable'),
                  subtitle: const Text(
                    'SOS messages cannot be saved or relayed from this phone.',
                  ),
                  trailing: TextButton(
                    onPressed: startup.openStorage,
                    child: const Text('Retry'),
                  ),
                ),
              ),
            ),
            Expanded(child: child),
          ],
        );
      },
    );
  }
}
