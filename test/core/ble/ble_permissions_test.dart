import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_permissions.dart';
import 'package:permission_handler/permission_handler.dart';

// Moved from Member 2's ble_discovery_test.dart; the scanner, codec and
// advertiser tests there covered code replaced by Member 3's transport.
class _FakePermissionGateway implements BlePermissionGateway {
  _FakePermissionGateway({
    this.sdkInt = 34,
    this.locationEnabled = true,
    Map<Permission, PermissionStatus>? initialStatuses,
  }) : statuses =
           initialStatuses ??
           {
             Permission.bluetoothScan: PermissionStatus.granted,
             Permission.bluetoothConnect: PermissionStatus.granted,
             Permission.bluetoothAdvertise: PermissionStatus.granted,
             Permission.locationWhenInUse: PermissionStatus.granted,
           };

  int sdkInt;
  bool locationEnabled;
  Map<Permission, PermissionStatus> statuses;
  final List<List<Permission>> requestedBatches = [];
  bool openedSettings = false;

  @override
  bool get isAndroid => true;

  @override
  Future<int?> getAndroidSdkInt() async => sdkInt;

  @override
  Future<Map<Permission, PermissionStatus>> checkStatuses(
    List<Permission> permissions,
  ) async {
    return {
      for (final p in permissions) p: statuses[p] ?? PermissionStatus.denied,
    };
  }

  @override
  Future<Map<Permission, PermissionStatus>> requestPermissions(
    List<Permission> permissions,
  ) async {
    requestedBatches.add(List<Permission>.from(permissions));
    return {
      for (final p in permissions) p: statuses[p] ?? PermissionStatus.denied,
    };
  }

  @override
  Future<bool> isLocationServiceEnabled() async => locationEnabled;

  @override
  Future<bool> openAppSettingsPage() async {
    openedSettings = true;
    return true;
  }
}

void main() {
  group('BlePermissions', () {
    test(
      'Android 11 requests location permission and checks service',
      () async {
        final gateway = _FakePermissionGateway(
          sdkInt: 30,
          locationEnabled: false,
        );
        final permissions = BlePermissions(gateway: gateway);

        expect(await permissions.requiredPermissions(), [
          Permission.locationWhenInUse,
        ]);

        final result = await permissions.ensurePermissions();
        expect(result.state, BlePermissionState.locationServiceDisabled);

        gateway.locationEnabled = true;
        final ok = await permissions.ensurePermissions();
        expect(ok.isGranted, isTrue);
      },
    );

    test(
      'Android 12+ requests scan, connect, advertise without location',
      () async {
        final gateway = _FakePermissionGateway(
          sdkInt: 33,
          initialStatuses: {
            Permission.bluetoothScan: PermissionStatus.granted,
            Permission.bluetoothConnect: PermissionStatus.denied,
            Permission.bluetoothAdvertise: PermissionStatus.permanentlyDenied,
          },
        );
        final permissions = BlePermissions(gateway: gateway);

        expect(await permissions.requiredPermissions(), [
          Permission.bluetoothScan,
          Permission.bluetoothConnect,
          Permission.bluetoothAdvertise,
        ]);

        final result = await permissions.ensurePermissions();
        expect(result.state, BlePermissionState.permanentlyDenied);
      },
    );
  });
}
