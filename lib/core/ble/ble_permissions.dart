import 'dart:io';

import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

/// Outcome of checking or requesting BLE permissions.
enum BlePermissionState {
  granted,
  denied,
  permanentlyDenied,
  locationServiceDisabled,
}

/// Detailed result returned by [BlePermissions].
class BlePermissionResult {
  const BlePermissionResult({
    required this.state,
    this.message,
    this.missingPermissions = const [],
  });

  final BlePermissionState state;
  final String? message;
  final List<Permission> missingPermissions;

  bool get isGranted => state == BlePermissionState.granted;
}

/// Platform gateway for BLE permission and Android SDK checks so tests can fake
/// Android 11 vs Android 12+ behavior without platform channels.
abstract class BlePermissionGateway {
  bool get isAndroid;
  Future<int?> getAndroidSdkInt();
  Future<Map<Permission, PermissionStatus>> checkStatuses(
    List<Permission> permissions,
  );
  Future<Map<Permission, PermissionStatus>> requestPermissions(
    List<Permission> permissions,
  );
  Future<bool> isLocationServiceEnabled();
  Future<bool> openAppSettingsPage();
}

/// Real platform implementation backed by `permission_handler` and a small
/// `MethodChannel` in `MainActivity.kt` to read `Build.VERSION.SDK_INT`.
class PermissionHandlerBleGateway implements BlePermissionGateway {
  PermissionHandlerBleGateway({MethodChannel? platformChannel})
    : _platformChannel =
          platformChannel ?? const MethodChannel('com.example.herp_mobile/platform');

  final MethodChannel _platformChannel;
  int? _cachedSdkInt;

  @override
  bool get isAndroid => Platform.isAndroid;

  @override
  Future<int?> getAndroidSdkInt() async {
    if (!isAndroid) return null;
    if (_cachedSdkInt != null) return _cachedSdkInt;
    try {
      _cachedSdkInt = await _platformChannel.invokeMethod<int>(
        'getAndroidSdkInt',
      );
    } catch (_) {
      _cachedSdkInt = null;
    }
    return _cachedSdkInt;
  }

  @override
  Future<Map<Permission, PermissionStatus>> checkStatuses(
    List<Permission> permissions,
  ) async {
    final result = <Permission, PermissionStatus>{};
    for (final permission in permissions) {
      result[permission] = await permission.status;
    }
    return result;
  }

  @override
  Future<Map<Permission, PermissionStatus>> requestPermissions(
    List<Permission> permissions,
  ) {
    return permissions.request();
  }

  @override
  Future<bool> isLocationServiceEnabled() async {
    if (!isAndroid) return true;
    return await Permission.locationWhenInUse.serviceStatus.isEnabled;
  }

  @override
  Future<bool> openAppSettingsPage() => openAppSettings();
}

/// Coordinates Android 11 and Android 12+ BLE runtime permissions cleanly.
class BlePermissions {
  BlePermissions({BlePermissionGateway? gateway})
    : _gateway = gateway ?? PermissionHandlerBleGateway();

  final BlePermissionGateway _gateway;

  /// Android API level 31 corresponds to Android 12 (S).
  static const int android12SdkInt = 31;

  /// Returns `true` when running on Android 11 or below (SDK <= 30), where
  /// Android requires Location Services and `ACCESS_FINE_LOCATION` for BLE.
  Future<bool> isLegacyAndroidBle() async {
    if (!_gateway.isAndroid) return false;
    final sdkInt = await _gateway.getAndroidSdkInt();
    // Default safely to Android 12+ rules only when SDK >= 31 is confirmed;
    // if unknown, check legacy location permission too only if needed.
    return sdkInt != null && sdkInt < android12SdkInt;
  }

  /// Returns the exact runtime permissions required for BLE scan, connect, and
  /// advertise on the current platform and Android version.
  Future<List<Permission>> requiredPermissions() async {
    if (!_gateway.isAndroid) return const [];

    final sdkInt = await _gateway.getAndroidSdkInt();
    if (sdkInt != null && sdkInt < android12SdkInt) {
      // Android 11 and below: BLUETOOTH and BLUETOOTH_ADMIN are install-time
      // normal permissions; ACCESS_FINE_LOCATION is required at runtime for BLE.
      return const [Permission.locationWhenInUse];
    }

    if (sdkInt != null && sdkInt >= android12SdkInt) {
      // Android 12+: BLUETOOTH_SCAN (neverForLocation), BLUETOOTH_CONNECT, and
      // BLUETOOTH_ADVERTISE are required. Location is NOT requested for BLE.
      return const [
        Permission.bluetoothScan,
        Permission.bluetoothConnect,
        Permission.bluetoothAdvertise,
      ];
    }

    // Fallback when SDK version cannot be queried: request the modern BLE
    // group (a no-op on API <= 30 in permission_handler).
    return const [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.bluetoothAdvertise,
    ];
  }

  /// User-facing explanation of why the required permissions are needed.
  Future<String> getPermissionRationale() async {
    if (await isLegacyAndroidBle()) {
      return 'HERP uses Bluetooth Low Energy to discover nearby HERP devices '
          'without internet. On Android 11 and below, Android requires Location '
          'permission and Location Services to be enabled before BLE scan '
          'results are delivered.';
    }
    return 'HERP needs Nearby Devices (Bluetooth scan, connect, and advertise) '
        'permissions to discover nearby HERP phones and broadcast this phone\'s '
        'HERP presence without internet.';
  }

  /// Checks current BLE permission and service readiness without prompting.
  Future<BlePermissionResult> checkPermissions() async {
    if (!_gateway.isAndroid) {
      return const BlePermissionResult(state: BlePermissionState.granted);
    }

    final required = await requiredPermissions();
    final statuses = await _gateway.checkStatuses(required);
    final evaluated = _evaluateStatuses(statuses);
    if (!evaluated.isGranted) return evaluated;

    if (await isLegacyAndroidBle() &&
        !await _gateway.isLocationServiceEnabled()) {
      return const BlePermissionResult(
        state: BlePermissionState.locationServiceDisabled,
        message:
            'Location Services are turned off. On Android 11 and below, enable '
            'Location in phone settings so BLE scanning can discover peers.',
      );
    }

    return evaluated;
  }

  /// Checks and requests missing BLE permissions, handling denied,
  /// permanently denied, and Android <= 11 location service states.
  Future<BlePermissionResult> ensurePermissions() async {
    if (!_gateway.isAndroid) {
      return const BlePermissionResult(state: BlePermissionState.granted);
    }

    final required = await requiredPermissions();
    final current = await _gateway.checkStatuses(required);
    final missing = required
        .where((permission) => !(current[permission]?.isGranted ?? false))
        .toList();

    Map<Permission, PermissionStatus> finalStatuses = current;
    if (missing.isNotEmpty) {
      final requested = await _gateway.requestPermissions(missing);
      finalStatuses = {...current, ...requested};
    }

    final evaluated = _evaluateStatuses(finalStatuses);
    if (!evaluated.isGranted) return evaluated;

    if (await isLegacyAndroidBle() &&
        !await _gateway.isLocationServiceEnabled()) {
      return const BlePermissionResult(
        state: BlePermissionState.locationServiceDisabled,
        message:
            'Location Services are turned off. Enable Location in phone '
            'settings so Android 11 can deliver BLE scan results.',
      );
    }

    return evaluated;
  }

  Future<bool> openSettings() => _gateway.openAppSettingsPage();

  BlePermissionResult _evaluateStatuses(
    Map<Permission, PermissionStatus> statuses,
  ) {
    final missing = <Permission>[];
    var hasPermanentDenial = false;

    for (final entry in statuses.entries) {
      if (!entry.value.isGranted) {
        missing.add(entry.key);
        if (entry.value.isPermanentlyDenied || entry.value.isRestricted) {
          hasPermanentDenial = true;
        }
      }
    }

    if (missing.isEmpty) {
      return const BlePermissionResult(state: BlePermissionState.granted);
    }

    if (hasPermanentDenial) {
      return BlePermissionResult(
        state: BlePermissionState.permanentlyDenied,
        missingPermissions: missing,
        message:
            'Required Bluetooth permissions are permanently denied. Open App '
            'Settings and grant Nearby Devices / Location permissions.',
      );
    }

    return BlePermissionResult(
      state: BlePermissionState.denied,
      missingPermissions: missing,
      message:
          'Bluetooth permissions were denied. HERP needs these permissions to '
          'discover and advertise to nearby HERP phones.',
    );
  }
}
