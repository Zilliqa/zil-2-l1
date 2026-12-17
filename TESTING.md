# Sepolia test accounts

The accounts the Sepolia tests of #39 and its sub-issues (#52 to #56) claim with, and the test list they are in. Each
issue has its own master mnemonic, and each of its test cases a few accounts derived from it, so that a test never
uses up another's rows: every row claims once.

> [!WARNING]
> These mnemonics are random but public: they are in this repository. Never use them on mainnet, and send Sepolia
> ETH to a wallet that claims directly just before its test: anyone who reads them can take it, or claim a row before
> the tester does.

## Master mnemonics

Generated at random (`cast wallet new-mnemonic --words 12`), 12 words, no passphrase.

| Issue | Tests | Mnemonic |
| --- | --- | --- |
| #39 | the claim process: prerequisites, the tiny row T1, the rows #40/#59 correct and freeze (G1–G5) | `skate crew topic rigid invite swamp toss mandate obtain front noodle turtle` |
| #52 | the claim page's entitlement checker | `share swallow today laugh inhale license kingdom scale toilet apple common shift` |
| #53 | EVM wallets, through the relayer and directly | `phrase odor broken desk hospital quick ladder category change onion clutch control` |
| #54 | legacy accounts with the ZKP app on Linux, WSL and macOS | `outer season february visa off camp seed pool mandate round begin only` |
| #55 | the claim page's and the relayer's refusals | `fortune lemon viable submit merry quality museum mask path rate jacket chicken` |
| #56 | the relayer's batches during pauses and freezes | `process admit kiwi obvious debate consider license jaguar parent only response heavy` |

## Loading the accounts into wallets

| Derivation | Path | Wallets |
| --- | --- | --- |
| EVM | `m/44'/60'/0'/0/<i>` | MetaMask, Trust, Coinbase, OKX, Phantom, Binance: import the mnemonic, then add accounts until index `<i>` (the first is 0). Ledger via MetaMask: the test Ledger restored from the issue's mnemonic, and the HD path "BIP44 Standard" in MetaMask's Ledger dialog |
| legacy, Ledger | `m/44'/313'/<n>'/0'/0'` | Zillet with the Ledger Zilliqa app: account `<n>`. In the ZKP app choose Ledger |
| legacy, BIP-44 | `m/44'/313'/0'/0/<i>` | Bearby: import the mnemonic, account `<i>`. In the ZKP app choose another wallet |

- A wallet that imports private keys can take one account at a time:
  `cast wallet private-key --mnemonic "<mnemonic>" --mnemonic-derivation-path "<path>"`.
- One test Ledger holds one seed: restore it from #53's mnemonic for the Ledger rows of #53, and from #54's for #54
  (or use two devices). Use test devices only.
- Fireblocks makes its own (MPC) keys, so rows 53-0k and 53-0l hold derived placeholders: before the root is set,
  change each to the vault's address in `accounts.tsv` (derivation `address`, the `0x…` address in the index
  column). The same applies to a wallet that can import neither a seed phrase nor a key.
- The ZKP app refuses a destination equal to the legacy account's own address, and its proof commits to the
  destination: link the destination wallet (e.g. 54-0i) before making the proof.
- The accounts marked "not listed" are not in the list on purpose: destinations, senders, and the checker's misses.

## The test list

The test list is every account below with an amount, after the base list (#51: the compilation chosen in #38, of block
41,886,600; `snapshot.csv` and `components.tsv` in https://storage.googleapis.com/zq2-mainnet-checkpoint/zil-2-l1/testing/).
Its components lines split each amount evenly between the sources named (the remainder to the first), so the claim
page shows a breakdown for every row with more than a balance.

- **CI/CD:** `pages.yaml` bundles its Merkle files and breakdowns with the claim page from
  `snapshot/merkle/files.zip`, built as below, checks them with `zil-snapshot verify` and prints their root and total
  in the job summary. It does not rebuild them: an edit to the accounts reaches the page only with a rebuilt zip.
  `ci.yaml` derives every account and checks that the table below is up to date. Once the published list replaces
  the test list in `snapshot/merkle/files.zip`, the test list's zip is `snapshot/merkle/files.zip` at the last commit
  before that, and the commands below are for a branch off that commit, not for `main`.
- **Locally:**

  ```bash
  python3 app/tool/testing/accounts.py --out /tmp/test-list    # --base-list <snapshot.csv> --base-components <components.tsv>
  LIST=/tmp/test-list/testing.csv COMPONENTS=/tmp/test-list/components.tsv app/tool/mock_merkle.sh
  rm -f snapshot/merkle/files.zip                               # the zip pages.yaml bundles
  (cd app/merkle && zip -qrX -9 ../../snapshot/merkle/files.zip shards components top.txt root.json -x '*.gitkeep')
  zip -qjX snapshot/merkle/files.zip snapshot/out/CHECKPOINT    # the base list's checkpoint
  unzip -o snapshot/merkle/files.zip -d app/merkle              # or only this: the committed files, to build the app
  scripts/governance.sh schedule set-root app/merkle/root.json  # #57, then execute after the delay; restart the relayer
  ```

- **Changing the accounts:** edit `app/tool/testing/accounts.tsv` (its header says what each column holds), then
  `python3 app/tool/testing/accounts.py --doc TESTING.md` and rebuild `snapshot/merkle/files.zip` as above. The
  escrow's root is set once only: change the accounts before #57 sets it. After that the page must keep the list the
  root was set with (pin the commit, or the base list), and changes go through `set-entitlement` (#59) or a new
  deployment.

## Accounts

ID: `<issue>-<case><letter>`, where case 0 is the issue's wallet table and 1, 2, … its checklist items in order.
Claim: the path the row is claimed on (relayer: Gasless Submission or a relayed ZK claim; direct: Submit on Ethereum,
gas paid by the wallet). #51: the row of #51's table it stands for.

<!-- accounts: generated by app/tool/testing/accounts.py --doc TESTING.md; do not edit -->

### #39: The claim process on Sepolia (prerequisites; the rows #40/#59 correct and freeze)

Mnemonic: `skate crew topic rigid invite swamp toss mandate obtain front noodle turtle`

| ID | Address | Path | ZIL | Sources | Wallet | Claim | #51 | Use |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 39-1a | `0xF54180610D9A9d5b1157c0f71Ba361e0A10175fE` | `m/44'/60'/0'/0/0` | 5,000 | balance | MetaMask | relayer |  | smoke test: the page finds the row, a relayed EIP-712 claim pays it |
| 39-1b | `0xAFe30135b0C2C92d0eb73a25860222867449ea3c` | `m/44'/60'/0'/0/1` | 5,000 | balance | MetaMask | direct |  | smoke test: a direct claim pays it |
| 39-1c | `zil1kgtsy7sw6y7tqtfg7c82ze4xd8psmkf2pdujd3`<br>`0xb217027a0eD13cb02d28f60eA166A669C30Dd92a` | `m/44'/313'/0'/0/0` | 7,000 | stake, rewards | Bearby | relayer |  | smoke test: a relayed ZK claim pays 39-1e |
| 39-1d | `zil1y03ghwfq2exvx9mt9ylt68nk5gly7p20tq32lr`<br>`0x23e28bb920564cC3176B293ebD1e76A23E4F054f` | `m/44'/313'/0'/0'/0'` | 800 | balance | Zillet + Ledger | direct |  | smoke test: a direct ZK claim pays 39-1e |
| 39-1e | `0x4D50DC86e8d1A9f725f7C817b4e34C5Bfc23EE11` | `m/44'/60'/0'/0/2` | not listed |  | MetaMask | - |  | destination of 39-1c and 39-1d's proofs (the linked wallet) |
| 39-2a | `0xE415914Ff7C33584B874d2a0855Ece1D6AC1f1D0` | `m/44'/60'/0'/0/3` | 1 wei | balance | any | direct | T1 | the tiny entitlement of 1 wei, claimed directly |
| 39-3a | `0x82775Ad122132Bb47b6e3E5cE5D1a95C103A7751` | `m/44'/60'/0'/0/4` | 10,000 | balance | any | - | G1 | #59: lowered while unclaimed (freeze, then correction) |
| 39-3b | `0x8c183D84537ebdD7BE55525D71a3bE7616B45B59` | `m/44'/60'/0'/0/5` | 10,000 | balance | any | - | G2 | #59: raised, and claims during the delay (BalanceChanged) |
| 39-3c | `0x6b5953948e162E68D8787f7970b06046a1462C8c` | `m/44'/60'/0'/0/6` | 10,000 | balance | any | - | G3 | #59: frozen alone until the freeze runs out |
| 39-3d | `zil1dwg49x6zxgu23ss6dfalezzjcws0vy27ryawaa`<br>`0x6B91529b423238A8C21a6a7BFC8852c3a0f6115e` | `m/44'/313'/0'/0/1` | 10,000 | balance | Bearby | - | G4 | #59: frozen, then lowered |
| 39-3e | `zil14s9ryz3v9ygr638fn3lh9ep38vn3dtrw0mk0ca`<br>`0xac0A320a2c29103d44e99c7F72e4313b2716Ac6E` | `m/44'/313'/0'/0/2` | 10,000 | balance | Bearby | - | G5 | #59: spare |

### #52: The claim page's entitlement checker

Mnemonic: `share swallow today laugh inhale license kingdom scale toilet apple common shift`

| ID | Address | Path | ZIL | Sources | Wallet | Claim | #51 | Use |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 52-1a | `0x00F93342Ee731f68f211B73cDc6F2057E5bfb4D2` | `m/44'/60'/0'/0/0` | 5,000 | balance | any | - |  | by 0x…: the amount, no breakdown |
| 52-1b | `0x4a08aFf894080fD69301f363C76781bbF82d3F52` | `m/44'/60'/0'/0/1` | 1,000,000 | all seven | any | - |  | by 0x…: the amount and a breakdown of all seven sources |
| 52-1c | `0xb09dcDb09694b296C824833356f6e1eD5e7d1491` | `m/44'/60'/0'/0/2` | 20,000 | lst_value | any | - |  | by 0x…: the amount and a breakdown (liquid staking tokens) |
| 52-1d | `zil1zf4u32rldlumyv76yfyz7s5slswuehljxjtjf0`<br>`0x126bC8a87f6ff9B233DA22482f4290FC1dCCDFF2` | `m/44'/313'/0'/0/0` | 7,000 | balance | Bearby | - |  | by zil1… and 0x…: the amount, no breakdown |
| 52-1e | `zil105axzcnqxkd3ung3xdm9xm0ee4z5z2wftrru6y`<br>`0x7D3a616260359B1E4d113376536df9cD454129c9` | `m/44'/313'/0'/0/1` | 50,000 | escrow, balance | Bearby | - |  | by zil1… and 0x…: the amount and a breakdown |
| 52-1f | `zil1dema9nst3r8xkra6t0cc0qvk7q5spzy2sqhj33`<br>`0x6E77D2CE0B88ce6B0FBa5BF1878196F02900888a` | `m/44'/313'/0'/0'/0'` | 3,000 | stake, rewards | Zillet + Ledger | - |  | by zil1… and 0x…: the amount and a breakdown |
| 52-2a | `0xA2191F7f719Aa50Ab6fdA0082354518d41a9B141` | `m/44'/60'/0'/0/3` | not listed |  | any | - |  | not in the list |
| 52-2b | `zil192jwrejv6w2ua22u5xnfj3xyhyyxca5v4e9nhg`<br>`0x2aA4E1E64cd395Cea95ca1A69944C4b9086C768C` | `m/44'/313'/0'/0/2` | not listed |  | Bearby | - |  | not in the list, by zil1… |
| 52-2c | `zil192jwrejv6w2ua22u5xnfj3xyhyyxca5v4e9nhf` |  | not listed |  | - | - |  | 52-2b with a bad checksum: Check disabled |
| 52-3a | `0x5f33E47f3A8d80B150CF79B295b8046cE461e9bb` | `m/44'/60'/0'/0/4` | 2,000 | balance | MetaMask | relayer |  | claims, then "Nothing left to claim" |
| 52-3b | `0x3f84E1A1e7852c1DE3b120Ae2244429275615F47` | `m/44'/60'/0'/0/5` | 10,000 | stake, unbonding | any | - |  | #40 corrects it (e.g. to 12,000): "corrected by governance", no breakdown |
| 52-3c | `0xcb6d2a705fD9C8666424fe35160aA1c92a09e16C` | `m/44'/60'/0'/0/6` | 10,000 | balance | any | - |  | #40 corrects it to 0: "Nothing left to claim" |
| 52-3d | `zil1y54rt4mmq7rtz3hzcahy9gvhmf74setwhvg073`<br>`0x252A35D77B0786B146E2C76E42a197da7d58656e` | `m/44'/313'/0'/0/3` | 2,000 | balance | Bearby | relayer |  | claims with the ZKP app, then by zil1…: "Nothing left to claim" |
| 52-4a | `0x2edbbA4C61fc44Dc3A9343A115910B67F795d672` | `m/44'/60'/0'/0/7` | 1,500 | balance | any | - |  | checked while #40 has paused the claims |
| 52-4b | `zil1j8gfklhggsd2gzav7a9jgr9jnxnherq6kjv2l3`<br>`0x91D09b7Ee8441aA40bAcF74b240cb299a77c8c1a` | `m/44'/313'/0'/0/4` | 1,500 | balance | Bearby | - |  | checked by zil1… while paused |

### #53: Claiming with EVM wallets, through the relayer and directly

Mnemonic: `phrase odor broken desk hospital quick ladder category change onion clutch control`

| ID | Address | Path | ZIL | Sources | Wallet | Claim | #51 | Use |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 53-0a | `0xA0F8b2f4d95e3c0C5bc0f7D04B45E76F883F9375` | `m/44'/60'/0'/0/0` | 5,000 | balance | MetaMask (Chrome) | relayer | E1 |  |
| 53-0b | `0x0c0b6980661A7d4aBbEC64eAEec21c6ce106c55B` | `m/44'/60'/0'/0/1` | 5,000 | balance | MetaMask (Chrome) | direct |  |  |
| 53-0c | `0x27e80EF6D71A02b1c236d78FF42A7E0a986303D3` | `m/44'/60'/0'/0/2` | 1,000 | stake, rewards | Ledger via MetaMask (Chrome) | relayer | E3 |  |
| 53-0d | `0xEbDb9B6D489bf6252073fcDF6806aca9b057928a` | `m/44'/60'/0'/0/3` | 1,000,000 | all seven | Ledger via MetaMask (Chrome) | direct | E4 |  |
| 53-0e | `0x20Cc47440e7A213fEE97875F8D1403691814eBC1` | `m/44'/60'/0'/0/4` | 20,000 | lst_value | Trust extension (Chrome) | relayer | E5 |  |
| 53-0f | `0x9004e8710bBD36d6E5d37F31B7715ED5e2f93a2b` | `m/44'/60'/0'/0/5` | 3,000 | commission | Trust extension (Chrome) | direct | E6 |  |
| 53-0g | `0x666fF6382D5D766C8327Cbf0E92CFc41E4447B1B` | `m/44'/60'/0'/0/6` | 1,500 | balance | Coinbase (Chrome) | relayer | E10 | ends the connection in the wallet |
| 53-0h | `0x0A0060343f5Ac2cd5047410E5372DCb902b8D7f4` | `m/44'/60'/0'/0/7` | 1,500 | balance | OKX (Chrome) | relayer | E10 | ends the connection in the wallet |
| 53-0i | `0x0A46Ff33063E21Eb3645Ff2372D5A235eBB61dc3` | `m/44'/60'/0'/0/8` | 1,500 | balance | Phantom (Chrome) | direct | E10 | ends the connection in the wallet |
| 53-0j | `0x4b5BF9Be4Ba0f45f5f4f24a626255E32CF914aCd` | `m/44'/60'/0'/0/9` | 1,500 | balance | Binance (Chrome) | direct | E10 |  |
| 53-0k | `0xD9b2D5169d720217A00975d4a85446249fF63953` | `m/44'/60'/0'/0/10` | 10,000 | stake, unbonding | Fireblocks via WalletConnect | relayer | E7 | Fireblocks makes its own keys: change to address <the vault's 0x…> |
| 53-0l | `0xa0Be798e7E8A8D43Be92E0E8E60dd757D065C775` | `m/44'/60'/0'/0/11` | 10,000 | balance | Fireblocks via WalletConnect | direct | E8 | Fireblocks makes its own keys: change to address <the vault's 0x…> |
| 53-0m | `0xe4F58d7b97cB1919fDD9E96bAd93989DE313f185` | `m/44'/60'/0'/0/12` | 2,000 | escrow | MetaMask Mobile via WalletConnect (QR) | relayer | E9 |  |
| 53-0n | `0xAF345f1356A725Dcc5A5478ab8D8469794e88561` | `m/44'/60'/0'/0/13` | 2,000 | balance | MetaMask Mobile via WalletConnect (QR) | direct |  |  |
| 53-0o | `0x12449c2C9a0e7cA19C6361098ACEf95241BE3962` | `m/44'/60'/0'/0/14` | 5,000 | balance | MetaMask (Firefox) | relayer |  |  |
| 53-0p | `0xcd0caf49f2bC10358B102710A5156957EdDFEC7B` | `m/44'/60'/0'/0/15` | 5,000 | balance | MetaMask (Firefox) | direct |  |  |
| 53-0q | `0x5A1aCcB9E05fB6080fF98922ba33d61e7582A5b7` | `m/44'/60'/0'/0/16` | 5,000 | balance | MetaMask (Brave) | relayer |  |  |
| 53-0r | `0x513bdB61ac7BF747d079fE3D81aD48A86bf0f904` | `m/44'/60'/0'/0/17` | 5,000 | balance | MetaMask (Brave) | direct |  |  |
| 53-1a | `0x130378892760D3F9B903974Ba9a21d8090Bfa683` | `m/44'/60'/0'/0/18` | 1,000 | balance | Ledger Nano S Plus via MetaMask | relayer |  | the device shows the EIP-712 domain, account and deadline, and signs |
| 53-1b | `0xDa0FD6822AB6592d3f837E45A16F520b6F9D7D24` | `m/44'/60'/0'/0/19` | 1,000 | balance | Ledger Nano X via MetaMask | relayer |  | as 53-1a |
| 53-1c | `0xbdD23b5FebF26aa379293273dbd732b6c8B8E07c` | `m/44'/60'/0'/0/20` | 1,000 | balance | Ledger Stax via MetaMask | relayer |  | as 53-1a |
| 53-1d | `0x1009275cd01b52d6a1Ae7D57594eE3d14892a168` | `m/44'/60'/0'/0/21` | 1,000 | balance | Ledger Flex via MetaMask | relayer |  | as 53-1a |
| 53-2a | `0x5Ee3D68dC2DfC3D6Da211c9A2a9f1E0a41E4D034` | `m/44'/60'/0'/0/22` | 1,500 | balance | any | relayer |  | linked while the wallet is on another chain: the page asks to switch |
| 53-2b | `0x2F5dF1ffd26BED3267ba7445F14CeDCb0c3e7aBA` | `m/44'/60'/0'/0/23` | 1,500 | balance | any | direct |  | as 53-2a, claimed directly |
| 53-3a | `0xa69452F739fE0B7E0257506c574D12Fa890B7cF2` | `m/44'/60'/0'/0/24` | 1,500 | balance | any | any |  | mid-flow, switch from 53-3a to 53-3b in the wallet |
| 53-3b | `0x867838840bA0991Fc18E86a13E4943c9DF871C32` | `m/44'/60'/0'/0/25` | 2,500 | balance | any | any |  | the page shows its 2,500 ZIL; 53-3a's signature or transaction is discarded |
| 53-3c | `0xb6965655548a3F8909D8938DbaC38e8CDE0Ab3b3` | `m/44'/60'/0'/0/26` | not listed |  | any | - |  | switched to mid-flow: not in the list |

### #54: Claiming for legacy accounts with the ZKP app on Linux, WSL and macOS

Mnemonic: `outer season february visa off camp seed pool mandate round begin only`

| ID | Address | Path | ZIL | Sources | Wallet | Claim | #51 | Use |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 54-0a | `zil1truz363qa3w7nj3tlge0vz8af2tswe9855g3ph`<br>`0x58F828Ea20ec5De9ca2bFA32F608Fd4A970764a7` | `m/44'/313'/0'/0'/0'` | 50,000 | escrow, balance | Zillet + Ledger, ZKP app on Linux | relayer | L1 |  |
| 54-0b | `zil1ax5d3et8ssphftvefr2sumnaaxu094ua42nlux`<br>`0xE9A8D8e567840374AD9948D50E6E7De9b8F2d79D` | `m/44'/313'/1'/0'/0'` | 800 | balance | Zillet + Ledger, ZKP app on Linux | direct | L2 |  |
| 54-0c | `zil1c975t3exkxn34q6rs7eur6mc5fjqjxlvmqj752`<br>`0xC17d45c726b1a71A834387b3C1eB78a264091bEc` | `m/44'/313'/2'/0'/0'` | 50,000 | escrow, balance | Zillet + Ledger, ZKP app on WSL | relayer |  |  |
| 54-0d | `zil1w0ltm4asr2xytfcarr5l29qe8eekqny0r52x0q`<br>`0x73FeBDD7B01a8C45a71d18E9F514193e73604C8f` | `m/44'/313'/3'/0'/0'` | 800 | balance | Zillet + Ledger, ZKP app on WSL | direct |  |  |
| 54-0e | `zil10d7rrple30nxgjzct9rgesq6lczxna2qnmgd8j`<br>`0x7b7c3187F98be664485859468CC01afe0469F540` | `m/44'/313'/0'/0/0` | 7,000 | stake, rewards | Bearby, ZKP app on macOS | relayer | L3 |  |
| 54-0f | `zil1fpqklr4g4ssyj900w28x5lar6zvy2ta4hle70h`<br>`0x48416F8Ea8AC204915ef728e6a7fa3d098452fb5` | `m/44'/313'/0'/0/1` | 7,000 | balance | Bearby, ZKP app on macOS | direct | L4 |  |
| 54-0g | `zil1cxhgajhh2ad6suw85rg52md5xzvfgxsavvcjq4`<br>`0xC1AE8ECaf7575ba871c7a0D1456dB43098941a1D` | `m/44'/313'/0'/0/2` | 7,000 | stake, rewards | Bearby, ZKP app on Linux | relayer |  |  |
| 54-0h | `zil1j444lj3pzz7dvh8h8xxw88fq672h8xyq6mzky8`<br>`0x956b5fCA2110BcD65cf7398CE39d20D795739880` | `m/44'/313'/0'/0/3` | 7,000 | balance | Bearby, ZKP app on Linux | direct |  |  |
| 54-0i | `0x9BE6B35b2B0b919B098646095291D16177D1E062` | `m/44'/60'/0'/0/0` | not listed |  | MetaMask | - |  | the linked wallet: destination of every proof but 54-4a's |
| 54-1a | `zil1nkhy2pnd32d60l4u6jld5z8xtmjpknef60kwdd`<br>`0x9DAe45066d8a9BA7febcD4BEdA08e65Ee41b4F29` | `m/44'/313'/0'/0/4` | 1,500 | balance | Bearby | relayer |  | the ZKP app names Ethereum; its proof carries domain 11155111 |
| 54-2a | `zil1pa29zgyxtv3nvrfm895tdl46w8ph88eug5h8cy`<br>`0x0F545120865b23360d3b3968B6FEBa71C3739F3c` | `m/44'/313'/0'/0/5` | 1,500 | balance | Bearby | relayer |  | its calldata pasted into the page: source, destination, amount |
| 54-2b | `zil1kak8fq5sf2sm3n9jy4wsqtlu7m37v2nh6x8zkh`<br>`0xb76C7482904aA1b8CcB2255d002fFCF6e3e62A77` | `m/44'/313'/4'/0'/0'` | 1,500 | balance | Zillet + Ledger | direct |  | as 54-2a, submitted directly |
| 54-3a | `zil1trhz65a7q3qtmfdpwwcsa72hwhfxxzyl2425n2`<br>`0x58EE2d53Be0440BDa5a173B10eF95775d263089f` | `m/44'/313'/0'/0/6` | 1,500 | balance | Bearby | direct |  | zil-snapshot proof --zkp-calldata, zkClaimCalldata sent by 54-3c |
| 54-3b | `zil18xmzex8wdf9trz3nwmu0yg3f39rp5mrhva3068`<br>`0x39b62c98ee6a4ab18a3376f8f2222989461A6c77` | `m/44'/313'/5'/0'/0'` | 1,500 | balance | Zillet + Ledger | direct |  | as 54-3a |
| 54-3c | `0xDbE7169eac7ef693819C1e7f8922650be3776686` | `m/44'/60'/0'/0/1` | not listed |  | any | - |  | sends 54-3a and 54-3b's zkClaimCalldata (needs Sepolia ETH) |
| 54-4a | `zil1d6h9u8s29thu0l9yl4dcfkqathr9xcx4lerlw2`<br>`0x6EaE5E1e0a2AEFC7fCA4FD5b84D81d5DC65360d5` | `m/44'/313'/0'/0/7` | 1,500 | balance | Bearby | - |  | its proof commits to 54-4b while 54-0i is linked: refused |
| 54-4b | `0xEd5da0b4b193750a9f4C1796C2a512A4DE9a4beF` | `m/44'/60'/0'/0/2` | not listed |  | any | - |  | 54-4a's proof's destination |
| 54-5a | `zil1yzaykqhlr4mtqrf6348dyjlsrl29ufr2kz25qe`<br>`0x20Ba4B02FF1d76b00D3a8D4Ed24Bf01Fd45E246A` | `m/44'/313'/0'/0/8` | 1,500 | balance | Bearby | - |  | a proof from a release build (domain 1): refused, InvalidDomain |
| 54-5b | `zil1ep26uewnk7w84vas95tk6pc2wjrw0xya52emla`<br>`0xc855ae65d3b79c7Ab3b02D176d070A7486e7989D` | `m/44'/313'/6'/0'/0'` | 1,500 | balance | Zillet + Ledger | - |  | as 54-5a |
| 54-6a | `zil1vrlnvd8gs8jtrcetgne6f0s9txj3tgjlmmsrhf`<br>`0x60FF3634E881E4B1E32b44F3A4be0559A515a25F` | `m/44'/313'/0'/0/9` | 1,500 | balance | Bearby | relayer |  | claims, then its paid proof again: refused |
| 54-6b | `zil1779pqz9qqucufkerfekg7zud3vh2g7lsjdtt4w`<br>`0xF78a1008A00731C4DB234e6c8f0B8d8b2eA47Bf0` | `m/44'/313'/7'/0'/0'` | 1,500 | balance | Zillet + Ledger | direct |  | as 54-6a; then the paid proof to the relayer with curl: "nothing to claim" |

### #55: The claim page's and the relayer's refusals

Mnemonic: `fortune lemon viable submit merry quality museum mask path rate jacket chicken`

| ID | Address | Path | ZIL | Sources | Wallet | Claim | #51 | Use |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 55-1a | `0x40aB7106206681ad10D640b22e3ACEb2eb1b8F6B` | `m/44'/60'/0'/0/0` | 999.99 | balance | any | direct | E2 | Gasless Submission refused (below the minimum), then claimed directly |
| 55-1b | `0x00f457557b1CD9b1A9463A41e9dB23d0bEdf82b3` | `m/44'/60'/0'/0/1` | 999.99 | balance | any | direct |  | as 55-1a |
| 55-1c | `zil1fh24e68ckxn0tv82hxj6xuya6zz6nmjdyx3m4a`<br>`0x4Dd55ce8F8B1a6F5B0eAB9a5A3709dD085A9Ee4d` | `m/44'/313'/0'/0/0` | 999.99 | balance | Bearby | direct |  | as 55-1a, a ZK claim |
| 55-2a | `0x089EDA414AffFb33478d454C04FE8Afee435049f` | `m/44'/60'/0'/0/2` | 1,000 | balance | any | relayer |  | exactly the minimum: accepted |
| 55-2b | `0x6B7ee57959263865bD4f44b79585182020Aa9e3B` | `m/44'/60'/0'/0/3` | 1,000 | balance | any | relayer |  | as 55-2a |
| 55-3a | `0x16B2685D8d9f940b6be475466e7FBd4E01114eC5` | `m/44'/60'/0'/0/4` | 1,500 | balance | any | any |  | claims, then a second claim: 0 wei; NothingToClaim; "nothing to claim" or "Retry after" |
| 55-3b | `0xdc4f33Bd140758Db626Ac8e2A46554A597999639` | `m/44'/60'/0'/0/5` | 1,500 | balance | any | any |  | as 55-3a |
| 55-4a | `0x8580902AeA14b7Da6Ec0B07412AB06A589a04587` | `m/44'/60'/0'/0/6` | 1,500 | balance | any | relayer |  | a second relayer request within 24 h: "Retry after N seconds" |
| 55-4b | `0x532e94AbD850F51e11441dbb8B53669DE0e51f4F` | `m/44'/60'/0'/0/7` | 1,500 | balance | any | relayer |  | as 55-4a |
| 55-5a | `0xE07fd60C22dD3515E4f5c161B16F68cA8403d288` | `m/44'/60'/0'/0/8` | 1,500 | balance | any | direct |  | the relayer stopped: Gasless Submission disabled; the direct claim works |
| 55-5b | `0x41493D121bB6b0CA4d79c23F1F2921572768089b` | `m/44'/60'/0'/0/9` | 1,500 | balance | any | direct |  | as 55-5a |

### #56: The relayer's batches during pauses and freezes

Mnemonic: `process admit kiwi obvious debate consider license jaguar parent only response heavy`

| ID | Address | Path | ZIL | Sources | Wallet | Claim | #51 | Use |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 56-1a | `0xC6e29407e2db47f6e3B3E7122CEb035aEa2e55e5` | `m/44'/60'/0'/0/0` | 1,500 | balance | any | relayer | Q1 | sent first: goes out alone, straight to the escrow |
| 56-1b | `0xc3CcE624a0ddA9D7e55C96a5dA8134a020f30Df4` | `m/44'/60'/0'/0/1` | 1,500 | balance | any | relayer | Q2 | sent within seconds: batched in one Multicall3 aggregate3 |
| 56-1c | `0xd8746C242BFffabD0A102C4c418e09A6F8ffdf85` | `m/44'/60'/0'/0/2` | 1,500 | balance | any | relayer | Q3 | as 56-1b |
| 56-1d | `0x5ed366d5b26CFd6AfE28aFA71D23acd0eA319b79` | `m/44'/60'/0'/0/3` | 1,500 | balance | any | relayer | Q4 | as 56-1b |
| 56-1e | `zil1hv2htlcuuyex3mj6c6jrqyqlpc98kjkjqkja3a`<br>`0xBB1575FF1CE13268ee5ac6a430101f0e0A7b4Ad2` | `m/44'/313'/0'/0/0` | 1,500 | balance | Bearby | relayer |  | a ZK claim in the same batch as 56-1b to 56-1d |
| 56-1f | `0xC0ab0EC0D28DD78eDb0EBF08a6A7e585762c66a1` | `m/44'/60'/0'/0/4` | 1,500 | balance | any | relayer |  | spare, for a rerun |
| 56-1g | `0x85CB930a5c4C94d3c5cce977580BA1A0F75c69be` | `m/44'/60'/0'/0/5` | 1,500 | balance | any | relayer |  | spare, for a rerun |
| 56-2a | `0xa126C370262BF6fBAE5BF86FFF4839F97d985011` | `m/44'/60'/0'/0/6` | 1,500 | balance | any | relayer |  | sent while paused: waits, then goes out with 56-2b to 56-2d |
| 56-2b | `0x4A6a2a4BF0C8863749B0a267767Ca5a887358d8E` | `m/44'/60'/0'/0/7` | 1,500 | balance | any | relayer |  | as 56-2a |
| 56-2c | `0xf6fF2f5aA0c5146f861d7c501c635716a795FF60` | `m/44'/60'/0'/0/8` | 1,500 | balance | any | relayer |  | as 56-2a |
| 56-2d | `0xA70fF34aF51fCa96424268D6987022c991346665` | `m/44'/60'/0'/0/9` | 1,500 | balance | any | relayer |  | as 56-2a |
| 56-3a | `0xC32dDdc336b7ade0A0952A4059ac4735539a11A2` | `m/44'/60'/0'/0/10` | 10,000 | balance | any | relayer |  | frozen by #40: "claim simulation failed; dropping claim", then rate limited |
| 56-3b | `0x14e09380f7ca72f884B96827569549c265465278` | `m/44'/60'/0'/0/11` | 1,500 | balance | any | relayer | Q5 | sent with 56-3a: paid |
| 56-3c | `0x386980Bc33a0822C20dd4985A43A6736a0d3B3c8` | `m/44'/60'/0'/0/12` | 1,500 | balance | any | relayer | Q6 | sent with 56-3a: paid |
| 56-3d | `0x9a40d4C83EB12F9cC0dAD92fF98c7a71dfE153FC` | `m/44'/60'/0'/0/13` | 10,000 | balance | any | relayer |  | spare frozen key (a key is frozen once only), for a rerun |

<!-- end of accounts -->
