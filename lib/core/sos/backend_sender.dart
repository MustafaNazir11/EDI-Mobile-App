import 'package:herp_mobile/core/network/backend_client.dart';
import 'package:herp_mobile/core/storage/sos_repository.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';
import 'package:herp_mobile/core/transport/sos_peer_transport.dart';

/// Backend sender for SOS messages.
///
/// Sends SOS messages to the HERP backend via REST API.
class BackendSosSender implements SosPeerTransport {
  BackendSosSender._privateConstructor();

  static final BackendSosSender instance =
      BackendSosSender._privateConstructor();

  // For testing - injectable
  late BackendClient client = BackendClient.instance;

  final SosRepository _repository = SosRepository.instance;

  /// Attempt to send an SOS message to the backend.
  ///
  /// Returns a SendResult indicating success or failure with optional error.
  /// On success, updates the SOS status to 'uploaded' and stores backend incident ID.
  /// On network errors, schedules retry with exponential backoff.
  /// On permanent failures (400/422), marks as failed without retry.
  /// On auth errors (401/403), marks as auth_required.
  @override
  Future<SendResult> sendSos(SosMessage sos, String recipientNodeId) async {
    // Verify recipient is 'backend'
    if (recipientNodeId != 'backend') {
      return SendResult(
        success: false,
        error: 'Invalid recipient for backend sender: $recipientNodeId',
      );
    }

    // Mark upload as uploading (in progress)
    await _repository.markBackendUploadUploading(sos.id);

    try {
      // Create incident via backend API
      final backendIncidentId = await client.createIncident(
        title: 'Emergency SOS from ${sos.originDeviceId}',
        description: 'Automatic SOS from emergency device',
        type: 'other', // Generic SOS type
        latitude: sos.latitude,
        longitude: sos.longitude,
        address: null, // No address field in SOS model
        details: null, // No details field in SOS model
      );

      // Mark as uploaded and store incident ID
      await _repository.markBackendUploadSucceeded(
        sos.id,
        backendIncidentId.toString(),
      );

      return SendResult(success: true);
    } on BackendException catch (e) {
      // Classify error and handle appropriately
      if (e.statusCode == 401 || e.statusCode == 403) {
        // Authentication required - pause uploads
        await _repository.markBackendUploadAuthRequired(sos.id);
        return SendResult(
          success: false,
          error: 'Authentication required: ${e.message}',
        );
      } else if (e.statusCode != null &&
          e.statusCode! >= 400 &&
          e.statusCode! < 500) {
        // Permanent client error - do not retry
        await _repository.markBackendUploadPermanentFailure(
          sos.id,
          'Permanent failure (HTTP ${e.statusCode}): ${e.message}',
        );
        return SendResult(
          success: false,
          error: 'Permanent failure (HTTP ${e.statusCode}): ${e.message}',
        );
      } else {
        // Network error or server error - schedule retry
        final uploadRecord = await _repository.getBackendUploadBySosId(sos.id);
        final attemptCount = uploadRecord?['attempts'] as int? ?? 0;
        final nextAttempt = attemptCount + 1;

        // Calculate retry delay: 5, 10, 20, 40 seconds, capped at 1 hour
        final delaySeconds = [
          5,
          10,
          20,
          40,
        ].elementAt((nextAttempt - 1).clamp(0, 3)).clamp(5, 3600);
        final nextRetryAt = DateTime.now().add(Duration(seconds: delaySeconds));

        await _repository.markBackendUploadFailedWithRetry(
          sos.id,
          'Network error: ${e.message}',
          nextAttempt,
          nextRetryAt,
        );

        return SendResult(success: false, error: 'Network error: ${e.message}');
      }
    } catch (e) {
      // Unexpected error - treat as network error with retry
      final uploadRecord = await _repository.getBackendUploadBySosId(sos.id);
      final attemptCount = uploadRecord?['attempts'] as int? ?? 0;
      final nextAttempt = attemptCount + 1;

      final delaySeconds = [
        5,
        10,
        20,
        40,
      ].elementAt((nextAttempt - 1).clamp(0, 3)).clamp(5, 3600);
      final nextRetryAt = DateTime.now().add(Duration(seconds: delaySeconds));

      await _repository.markBackendUploadFailedWithRetry(
        sos.id,
        'Unexpected error: $e',
        nextAttempt,
        nextRetryAt,
      );

      return SendResult(success: false, error: 'Unexpected error: $e');
    }
  }
}
