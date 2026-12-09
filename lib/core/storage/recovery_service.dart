import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'database_service.dart';
import 'sos_delivery_service.dart';

/// Database recovery service for automatic SOS delivery queue management.
///
/// This service:
/// - Monitors application lifecycle (startup, resume).
/// - Retrieves and exposes the current state of the delivery queue.
/// - Schedules timers for future retry eligibility times.
/// - Prevents overlapping refresh operations.
///
/// This is a queue recovery service, NOT an automatic delivery service.
/// It does NOT attempt to send SOS messages.
///
/// BLE delivery remains manual via NearbyDevicesScreen until a stable
/// HERP device identity and discovery protocol is implemented.
class RecoveryService with WidgetsBindingObserver {
  RecoveryService._privateConstructor();

  static final RecoveryService instance = RecoveryService._privateConstructor();

  final DatabaseService _database = DatabaseService.instance;
  final SosDeliveryService _deliveryService = SosDeliveryService.instance;

  // Timer for scheduling retry eligibility refresh
  Timer? _retryTimer;

  // Flag to prevent overlapping refresh operations
  bool _isRefreshing = false;

  // Current delivery queue state (exposed for UI consumers)
  List<Map<String, dynamic>> _pendingDeliveries = [];
  List<Map<String, dynamic>> _failedDeliveries = [];
  DateTime? _nextRetryAt;

  // Stream controllers for queue state updates
  final StreamController<List<Map<String, dynamic>>> _pendingDeliveriesController =
      StreamController<List<Map<String, dynamic>>>.broadcast();
  final StreamController<List<Map<String, dynamic>>> _failedDeliveriesController =
      StreamController<List<Map<String, dynamic>>>.broadcast();
  final StreamController<DateTime?> _nextRetryAtController =
      StreamController<DateTime?>.broadcast();

  /// Stream of pending deliveries state.
  Stream<List<Map<String, dynamic>>> get pendingDeliveriesStream =>
      _pendingDeliveriesController.stream;

  /// Stream of failed deliveries state.
  Stream<List<Map<String, dynamic>>> get failedDeliveriesStream =>
      _failedDeliveriesController.stream;

  /// Stream of next retry timestamp.
  Stream<DateTime?> get nextRetryAtStream => _nextRetryAtController.stream;

  /// Initialize the recovery service.
  ///
  /// Call this during application startup after database initialization.
  Future<void> init() async {
    // Register as a lifecycle observer
    // Only register if in a test environment with WidgetsBinding initialized
    try {
      WidgetsBinding.instance.addObserver(this);
    } on StateError {
      // WidgetsBinding not initialized (likely in test environment)
      // The service can still function without lifecycle observation in tests
    }

    // Perform initial queue refresh
    await refreshQueueState();
  }

  /// Dispose the recovery service.
  ///
  /// Call this during application shutdown.
  void dispose() {
    // Cancel timer
    _retryTimer?.cancel();
    _retryTimer = null;

    // Close stream controllers
    _pendingDeliveriesController.close();
    _failedDeliveriesController.close();
    _nextRetryAtController.close();

    // Unregister as lifecycle observer
    try {
      WidgetsBinding.instance.removeObserver(this);
    } on StateError {
      // WidgetsBinding not initialized (likely in test environment)
    }
  }

  /// Refresh the current delivery queue state.
  ///
  /// This is the main method that retrieves and exposes queue state.
  /// It does NOT attempt to send any SOS messages.
  ///
  /// [now] is optional and used for testing. When null, uses current time.
  Future<void> refreshQueueState({DateTime? now}) async {
    // Prevent overlapping refresh operations
    if (_isRefreshing) {
      return;
    }

    _isRefreshing = true;

    try {
      final nowTime = now ?? DateTime.now().toUtc();

      // Get pending deliveries
      _pendingDeliveries = await _deliveryService.getPendingDeliveries();

      // Get failed deliveries - include ALL failed deliveries regardless of retry timestamp
      // This includes: future retries, overdue retries, and NULL retry timestamps
      _failedDeliveries = await _deliveryService.getFailedDeliveries();

      // Get next scheduled retry time (only future timestamps)
      _nextRetryAt = await _database.getNextRetryAt(now: nowTime);

      // Update stream controllers
      _pendingDeliveriesController.add(_pendingDeliveries);
      _failedDeliveriesController.add(_failedDeliveries);
      _nextRetryAtController.add(_nextRetryAt);

      // Schedule next timer (only if future retry exists)
      _scheduleNextRetryTimer();
    } finally {
      _isRefreshing = false;
    }
  }

  /// Schedule a timer for the next retry eligibility time.
  ///
  /// If no future retry is scheduled, no timer is set.
  void _scheduleNextRetryTimer() {
    // Cancel existing timer
    _retryTimer?.cancel();
    _retryTimer = null;

    // If no future retry is scheduled, nothing to do
    if (_nextRetryAt == null) {
      return;
    }

    // Calculate delay until the next retry time
    final now = DateTime.now().toUtc();
    final delay = _nextRetryAt!.difference(now);

    // If the retry time has already passed, do not schedule a timer
    // (getNextRetryAt should have filtered this out, but guard in case)
    if (delay.isNegative) {
      return;
    }

    // Schedule timer for the future retry time
    _retryTimer = Timer(delay, () async {
      // Timer fired - refresh queue state
      await refreshQueueState();
    });
  }

  /// Get current pending deliveries (for testing).
  List<Map<String, dynamic>> get pendingDeliveries => _pendingDeliveries;

  /// Get current failed deliveries (for testing).
  List<Map<String, dynamic>> get failedDeliveries => _failedDeliveries;

  /// Get next scheduled retry time (for testing).
  DateTime? get nextRetryAt => _nextRetryAt;

  /// Get next scheduled retry time as string for debugging (for testing).
  String? get nextRetryAtDebug => _nextRetryAt?.toIso8601String();

  // ==================== WidgetsBindingObserver Implementation ====================

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);

    // Handle app state changes
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.inactive:
        // App is paused or inactive - do nothing
        break;

      case AppLifecycleState.resumed:
        // App has resumed - refresh queue state
        refreshQueueState();
        break;

      case AppLifecycleState.detached:
        // App is detached - do nothing (will be disposed)
        break;

      case AppLifecycleState.hidden:
        // App is hidden - do nothing
        break;
    }
  }
}
