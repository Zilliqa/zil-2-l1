import 'package:flutter/foundation.dart';

import 'wallet_connector.dart';
import 'wallet_connector_stub.dart'
    if (dart.library.js_interop) 'browser_wallet_connector.dart'
    as implementation;

WalletConnector createWalletConnector() {
  if (!kIsWeb) {
    throw UnsupportedError(
      'Browser wallet connection is only available in the web app.',
    );
  }
  return implementation.createWalletConnector();
}
