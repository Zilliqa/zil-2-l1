// SPDX-License-Identifier: MIT OR Apache-2.0
//
// WalletConnect for the claim app: `npm ci && npm run build` bundles this file into web/walletconnect.js (generated,
// not committed). lib/services/browser_wallet_connector.dart loads that script the first time WalletConnect is
// picked (it is 2 MB, so not at startup) and uses `window.zilWalletConnect` like an EIP-6963 wallet's EIP-1193
// provider. Wallets that are not browser extensions (Fireblocks, mobile wallets) link through it with a QR code or a
// pasted pairing link.

import { EthereumProvider } from '@walletconnect/ethereum-provider';

// How long the wallet has to answer a signing request, in seconds (WalletConnect allows 5 minutes to 7 days, and
// defaults to 5 minutes). Custodial wallets such as Fireblocks hold a request until their approvers sign it, which
// can take hours; a signed claim stays valid for the app's claim lifetime (6 days), so a day is still well inside it.
const SIGNING_EXPIRY = 24 * 60 * 60;
const SIGNING_METHODS = new Set(['eth_sendTransaction', 'eth_signTypedData_v4', 'eth_chainId']);

let providerPromise;

// One provider per page: WalletConnect's core refuses to initialise twice, and the provider restores the last session
// from localStorage, so a wallet linked earlier connects again without the QR code.
function provider({ projectId, chainId, rpcUrl }) {
  providerPromise ??= EthereumProvider.init({
    projectId,
    chains: [chainId],
    rpcMap: { [chainId]: rpcUrl },
    // the only methods the claim needs; eth_chainId and wallet_switchEthereumChain are answered by the provider
    methods: [...SIGNING_METHODS],
    events: ['accountsChanged', 'chainChanged'],
    showQrModal: true,
    qrModalOptions: { themeMode: 'light' },
    metadata: {
      name: 'Zilliqa Claims',
      description: 'Claim ZIL on Ethereum',
      url: location.origin,
      icons: [new URL('zil.png', document.baseURI).href],
    },
  }).catch((error) => {
    providerPromise = undefined;
    throw error;
  });
  return providerPromise;
}

window.zilWalletConnect = {
  // Links a wallet (the QR modal, unless a session is still open; closing it rejects) and resolves to an EIP-1193
  // provider with the linked `accounts` and `disconnect()`, which ends the WalletConnect session. The provider emits
  // `disconnect` when the wallet ends the session.
  async connect(config) {
    const p = await provider(config);
    const accounts = await p.enable();
    return {
      accounts,
      request: async (args) => {
        const result = await p.request(args, SIGNING_METHODS.has(args.method) ? SIGNING_EXPIRY : undefined);
        // the provider answers eth_chainId itself, with a number; EIP-1193 (and the app) expect a hex string
        return args.method === 'eth_chainId' && typeof result === 'number' ? `0x${result.toString(16)}` : result;
      },
      on: (event, listener) => p.on(event, listener),
      removeListener: (event, listener) => p.removeListener(event, listener),
      disconnect: () => (p.session ? p.disconnect() : Promise.resolve()),
    };
  },
};
