import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:http/http.dart' as http;

/// Network connectivity status.
enum ConnectivityStatus {
  /// No network connection.
  none,

  /// Connected to a local network (Wi-Fi, mobile data, etc.).
  /// Internet may not be reachable yet.
  local,

  /// Internet is reachable.
  internet,
}

/// Interface for checking connectivity (for testability).
abstract class ConnectivityChecker {
  Future<List<ConnectivityResult>> checkConnectivity();
  Stream<List<ConnectivityResult>> get onConnectivityChanged;
}

/// Interface for checking internet reachability (for testability).
abstract class InternetChecker {
  Future<bool> checkInternetReachability();
}

/// Default connectivity checker implementation using connectivity_plus.
class DefaultConnectivityChecker implements ConnectivityChecker {
  @override
  Future<List<ConnectivityResult>> checkConnectivity() async {
    return await Connectivity().checkConnectivity();
  }

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged =>
      Connectivity().onConnectivityChanged;
}

/// Default internet checker implementation using HTTP request.
class DefaultInternetChecker implements InternetChecker {
  @override
  Future<bool> checkInternetReachability() async {
    try {
      final response = await http
          .head(
            Uri.parse('https://www.google.com/generate_204'),
            headers: {'Cache-Control': 'no-cache'},
          )
          .timeout(const Duration(seconds: 5));

      return response.statusCode == 204;
    } catch (e) {
      return false;
    }
  }
}

/// Connectivity service for monitoring network status and internet reachability.
class ConnectivityService {
  ConnectivityService._privateConstructor({
    ConnectivityChecker? connectivityChecker,
    InternetChecker? internetChecker,
  }) : _connectivityChecker =
           connectivityChecker ?? DefaultConnectivityChecker(),
       _internetChecker = internetChecker ?? DefaultInternetChecker();

  static final ConnectivityService instance =
      ConnectivityService._privateConstructor();

  /// Factory constructor for testing with mocks.
  factory ConnectivityService.test({
    ConnectivityChecker? connectivityChecker,
    InternetChecker? internetChecker,
  }) => ConnectivityService._privateConstructor(
    connectivityChecker: connectivityChecker,
    internetChecker: internetChecker,
  );

  final ConnectivityChecker _connectivityChecker;
  final InternetChecker _internetChecker;

  /// Stream of connectivity status changes. Delivered synchronously, so the
  /// initial status reaches listeners before [start] returns.
  Stream<ConnectivityStatus> get status => _statusController.stream;
  final StreamController<ConnectivityStatus> _statusController =
      StreamController<ConnectivityStatus>.broadcast(sync: true);

  /// Current connectivity status.
  ConnectivityStatus _currentStatus = ConnectivityStatus.none;

  /// Timer for throttling internet reachability checks.
  Timer? _reachabilityCheckTimer;

  /// Check interval for internet reachability (30 seconds).
  static const Duration _checkInterval = Duration(seconds: 30);

  StreamSubscription<List<ConnectivityResult>>? _changesSubscription;

  /// Subscribes to connectivity changes and completes after the initial check.
  ///
  /// Never waits for the platform stream to end (it never does on a device).
  /// Calling it again while running does nothing, so several services may
  /// start it.
  Future<void> start() async {
    if (_changesSubscription != null) return;

    _changesSubscription = _connectivityChecker.onConnectivityChanged.listen(
      _handleConnectivityChange,
    );
    _startReachabilityChecks();

    await _checkConnectivity();
  }

  /// Stop listening to connectivity changes and cleanup.
  void stop() {
    _changesSubscription?.cancel();
    _changesSubscription = null;
    _reachabilityCheckTimer?.cancel();
    _statusController.close();
  }

  /// Handle connectivity changes.
  Future<void> _handleConnectivityChange(
    List<ConnectivityResult> results,
  ) async {
    // Debounce rapid changes
    await Future.delayed(const Duration(milliseconds: 200));
    await _checkConnectivity();
  }

  /// Check current connectivity and internet reachability.
  Future<void> _checkConnectivity() async {
    final results = await _connectivityChecker.checkConnectivity();

    // Determine local connectivity
    final hasLocalConnection =
        results.contains(ConnectivityResult.wifi) ||
        results.contains(ConnectivityResult.mobile) ||
        results.contains(ConnectivityResult.ethernet);

    if (!hasLocalConnection) {
      _updateStatus(ConnectivityStatus.none);
      return;
    }

    // Local connection exists, check internet reachability
    final hasInternet = await _internetChecker.checkInternetReachability();

    _updateStatus(
      hasInternet ? ConnectivityStatus.internet : ConnectivityStatus.local,
    );
  }

  /// Update the current connectivity status and emit to stream.
  void _updateStatus(ConnectivityStatus newStatus) {
    // A check still in flight when stop() ran must not add to a closed stream.
    if (_statusController.isClosed) return;
    if (_currentStatus != newStatus) {
      _currentStatus = newStatus;
      _statusController.add(newStatus);
    }
  }

  /// Start periodic internet reachability checks.
  void _startReachabilityChecks() {
    _reachabilityCheckTimer?.cancel();

    _reachabilityCheckTimer = Timer.periodic(_checkInterval, (_) async {
      // We already know we have local connectivity, just verify internet
      final hasInternet = await _internetChecker.checkInternetReachability();
      if (_currentStatus == ConnectivityStatus.local && hasInternet) {
        _updateStatus(ConnectivityStatus.internet);
      } else if (_currentStatus == ConnectivityStatus.internet &&
          !hasInternet) {
        _updateStatus(ConnectivityStatus.local);
      }
    });
  }

  /// Get current connectivity status.
  ConnectivityStatus get currentStatus => _currentStatus;

  /// Check if internet is currently available.
  bool get hasInternet => _currentStatus == ConnectivityStatus.internet;

  /// Check if connected to any network (local or internet).
  bool get hasNetwork => _currentStatus != ConnectivityStatus.none;
}
