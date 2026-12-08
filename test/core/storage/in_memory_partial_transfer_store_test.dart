import 'package:herp_mobile/core/storage/partial_transfer_store.dart';

import 'partial_transfer_store_contract.dart';

void main() {
  runPartialTransferStoreContract(
    'InMemoryPartialTransferStore',
    ({
      PartialTransferLimits limits = const PartialTransferLimits(),
      Iterable<String> seenSosIds = const [],
    }) async =>
        InMemoryPartialTransferStore(limits: limits, seenSosIds: seenSosIds),
  );
}
