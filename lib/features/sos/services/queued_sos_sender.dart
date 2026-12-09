import 'dart:async';
import 'dart:developer';

import '../../../core/startup/app_startup.dart';
import '../../../core/storage/sos_repository.dart';
import '../../../core/transport/sos_relay_service.dart';
import '../models/sos_message.dart';
import 'sos_sender.dart';

/// Saves a new SOS on this phone and queues it for nearby HERP phones.
///
/// Accepted means stored locally and queued, never "received": delivery to
/// peers and upload to the backend happen afterwards, with retries.
class QueuedSosSender implements SosSender {
  QueuedSosSender({
    SosRepository? repository,
    SosRelayService? relay,
    bool Function()? storageReady,
  }) : _repository = repository ?? SosRepository.instance,
       _relay = relay ?? SosRelayService.instance,
       _storageReady =
           storageReady ??
           (() => AppStartup.instance.storage.value == StorageState.ready);

  final SosRepository _repository;
  final SosRelayService _relay;
  final bool Function() _storageReady;

  static const _later =
      'It will also be sent to HERP phones that come into range, and '
      'uploaded when this phone has internet.';

  @override
  Future<SosSendResult> send(SosMessage sos) async {
    if (!_storageReady()) {
      return const SosSendResult.notSent(
        'Storage on this phone is not ready, so the SOS was not saved. '
        'Try again in a moment.',
      );
    }
    try {
      if (!await _repository.saveSos(sos)) {
        return const SosSendResult.notSent(
          'This SOS is already saved on this phone; it was not queued again.',
        );
      }
    } on Object catch (error) {
      return SosSendResult.notSent('The SOS could not be saved: $error');
    }

    // Saved: from here the relay tick will pick it up even if queueing fails.
    var queued = 0;
    try {
      queued = await _relay.queue(sos);
    } on Object catch (error, stack) {
      log('Queueing SOS ${sos.id} failed', error: error, stackTrace: stack);
    }
    unawaited(
      _relay.pump().catchError((Object error) => log('Send failed: $error')),
    );
    return SosSendResult.accepted(
      queued > 0
          ? 'Saved on this phone and queued for $queued nearby HERP '
                'phone(s). $_later'
          : 'Saved on this phone. No HERP phone is in range yet. $_later',
    );
  }
}
