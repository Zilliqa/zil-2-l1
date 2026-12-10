import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:claim_app/models/claim_calldata.dart';
import 'package:claim_app/models/legacy_claim_calldata.dart';
import 'package:claim_app/models/merkle_proof.dart';
import 'package:claim_app/services/entitlement_service.dart';
import 'package:claim_app/widgets/entitlement_checker.dart';

// Expected calldata from cast (Foundry), an independent ABI encoder.
const _signature = '0x111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111b';
const _signed = '0xc9b5c5ca00000000000000000000000000000000000000000000000000000000000d1ec7000000000000000000000000000000000000000000000000000000006553f10000000000000000000000000000000000000000000000000000000000000000a000000000000000000000000000000000000000000000000000000000000003e800000000000000000000000000000000000000000000000000000000000001200000000000000000000000000000000000000000000000000000000000000041111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111b00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000201010101010101010101010101010101010101010101010101010101010101010202020202020202020202020202020202020202020202020202020202020202';
const _signedWithoutLeaf = '0xc9b5c5ca00000000000000000000000000000000000000000000000000000000000d1ec7000000000000000000000000000000000000000000000000000000006553f10000000000000000000000000000000000000000000000000000000000000000a0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001200000000000000000000000000000000000000000000000000000000000000041111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111111b000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000';
const _direct = '0x2f52ebb700000000000000000000000000000000000000000000000000000000000003e80000000000000000000000000000000000000000000000000000000000000040000000000000000000000000000000000000000000000000000000000000000201010101010101010101010101010101010101010101010101010101010101010202020202020202020202020202020202020202020202020202020202020202';
// the ZKP app's proof of the contract tests (contracts/test/L1Escrow.t.sol), and the same proof with a leaf appended
const _zkpAppCalldata = '0xcf1c94611e8b379dcd92526ee5767559eb18f482301b6a452181580444666c4f203cae582751a05cd8a7b18e32de7f7966e87e22bd05f8d10ad3a57205a3516a6141aaea183bec4c43763668c7b0534ab3e41a2b05f0bc2edf34bcdb267b76f41ee254050c03797d6dbb4b2a62c985010e0509d7b13032d956092cc5ec068e2a682ad4f112028efa8be2e1537a79ea1de92e1abdb0e44a0c61804b4a296f2e4852eba046086bea21af1019b8952ba49f3d7fdef859266a91fab11d750b72c6e8e79252671d22394c2d7511eb60ff7f58f73665278d971f093fa847ee09a5a4af5a01e4ab131e567bc398131d10f912f1fd12561ea8ed8dd14854ebbba58b05119e8800d20000000000000000000000004d69cbf7cda2e4e47513afe79a19f4dd3949fa1300000000000000000000000038467f10a56226e8147bd5c8977cefc61a027b0700000000000000000000000000000000000000000000000000000000000080010000000000000000000000000000000000000000000000000000000000000001';
const _zk = '0xdbe45fa31e8b379dcd92526ee5767559eb18f482301b6a452181580444666c4f203cae582751a05cd8a7b18e32de7f7966e87e22bd05f8d10ad3a57205a3516a6141aaea183bec4c43763668c7b0534ab3e41a2b05f0bc2edf34bcdb267b76f41ee254050c03797d6dbb4b2a62c985010e0509d7b13032d956092cc5ec068e2a682ad4f112028efa8be2e1537a79ea1de92e1abdb0e44a0c61804b4a296f2e4852eba046086bea21af1019b8952ba49f3d7fdef859266a91fab11d750b72c6e8e79252671d22394c2d7511eb60ff7f58f73665278d971f093fa847ee09a5a4af5a01e4ab131e567bc398131d10f912f1fd12561ea8ed8dd14854ebbba58b05119e8800d20000000000000000000000004d69cbf7cda2e4e47513afe79a19f4dd3949fa1300000000000000000000000038467f10a56226e8147bd5c8977cefc61a027b070000000000000000000000000000000000000000000000000000000000008001000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000003e800000000000000000000000000000000000000000000000000000000000001c0000000000000000000000000000000000000000000000000000000000000000201010101010101010101010101010101010101010101010101010101010101010202020202020202020202020202020202020202020202020202020202020202';
// the escrow's proofPaid(uint256[4]) for that proof's public inputs
const _proofPaidCall = '0xfde53bfb0000000000000000000000004d69cbf7cda2e4e47513afe79a19f4dd3949fa1300000000000000000000000038467f10a56226e8147bd5c8977cefc61a027b0700000000000000000000000000000000000000000000000000000000000080010000000000000000000000000000000000000000000000000000000000000001';

LeafProof _leaf() => LeafProof(
  amount: BigInt.from(1000),
  proof: [Uint8List(32)..fillRange(0, 32, 1), Uint8List(32)..fillRange(0, 32, 2)],
);

/// The fixture snapshot/src/merkle.rs writes and contracts/test/L1Escrow.t.sol verifies on-chain.
Map<String, dynamic> _fixture() =>
    jsonDecode(File('../contracts/test/fixtures/merkle.json').readAsStringSync()) as Map<String, dynamic>;

/// The published files of the fixture's list, as `zil-snapshot merkle` writes them.
({Map<String, String> shards, String top}) _publish(Map<String, dynamic> fixture) {
  final rows = <int, List<(Uint8List, BigInt)>>{};
  for (final e in [...fixture['entries'] as List, ...fixture['fill'] as List]) {
    final key = MerkleProof.fromHex(e['key'] as String);
    rows.putIfAbsent(MerkleProof.shardOf(key), () => []).add((key, BigInt.parse(e['amount'] as String)));
  }
  final shards = <String, String>{};
  final roots = <Uint8List>[];
  for (var shard = 0; shard < MerkleProof.shards; shard++) {
    final sorted = [...?rows[shard]]..sort((a, b) => MerkleProof.toHex(a.$1).compareTo(MerkleProof.toHex(b.$1)));
    shards[MerkleProof.shardName(shard)] = sorted.map((r) => '${MerkleProof.toHex(r.$1)},${r.$2}\n').join();
    roots.add(MerkleProof.rootOf([for (final (k, a) in sorted) MerkleProof.leaf(k, a)]));
  }
  return (shards: shards, top: roots.map((r) => '${MerkleProof.toHex(r)}\n').join());
}

/// The app's bundled list files (`merkle/shards/<prefix>.csv`, `merkle/top.txt`), from memory.
class _ListBundle extends CachingAssetBundle {
  _ListBundle(this.files);

  final Map<String, String> files;

  @override
  Future<ByteData> load(String key) async {
    final file = files[key];
    if (file == null) throw StateError('Unable to load asset: "$key".');
    return ByteData.sublistView(Uint8List.fromList(utf8.encode(file)));
  }
}

/// A [_ListBundle] that counts the reads of the top file, and can fail them.
class _CountingBundle extends _ListBundle {
  _CountingBundle(super.files);

  int topReads = 0;
  bool failTop = false;

  @override
  Future<String> loadString(String key, {bool cache = true}) async {
    if (key == 'merkle/top.txt') {
      topReads++;
      if (failTop) throw StateError('Unable to load asset: "$key".');
    }
    return super.loadString(key, cache: false);
  }
}

void main() {
  group('Merkle proofs', () {
    test('match the proofs zil-snapshot computed for the fixture', () {
      final fixture = _fixture();
      final published = _publish(fixture);
      final top = MerkleProof.parseTop(published.top);
      expect(MerkleProof.toHex(MerkleProof.rootOf(top)), fixture['root']);
      for (final e in fixture['entries'] as List) {
        final account = e['account'] as String;
        if (account.length != 42) continue; // a raw key, not an address
        expect(MerkleProof.toHex(MerkleProof.accountKey(account)), e['key'], reason: 'key of $account');
      }
    });

    test('a shard file and the top file give each account its proof', () {
      final fixture = _fixture();
      final published = _publish(fixture);
      final top = MerkleProof.parseTop(published.top);
      for (final e in fixture['entries'] as List) {
        final key = MerkleProof.fromHex(e['key'] as String);
        final leaf = MerkleProof.prove(
          key: key,
          shardCsv: published.shards[MerkleProof.shardName(MerkleProof.shardOf(key))]!,
          shardRoots: top,
        )!;
        expect(leaf.amount, BigInt.parse(e['amount'] as String));
        expect(leaf.proofHex, (e['proof'] as List).cast<String>());
        expect(MerkleProof.verify(leaf.proof, MerkleProof.fromHex(fixture['root'] as String), MerkleProof.leaf(key, leaf.amount)), isTrue);
      }
    });

    test('a key that is not in the list has no proof, and a tampered shard is refused', () {
      final published = _publish(_fixture());
      final top = MerkleProof.parseTop(published.top);
      final stranger = MerkleProof.accountKey('0x000000000000000000000000000000000000cafe');
      final shard = MerkleProof.shardName(MerkleProof.shardOf(stranger));
      expect(MerkleProof.prove(key: stranger, shardCsv: published.shards[shard]!, shardRoots: top), isNull);

      final key = MerkleProof.fromHex((_fixture()['entries'] as List)[0]['key'] as String);
      final own = MerkleProof.shardName(MerkleProof.shardOf(key));
      final tampered = published.shards[own]!.replaceFirst(RegExp(r',(\d+)'), ',1');
      expect(() => MerkleProof.prove(key: key, shardCsv: tampered, shardRoots: top), throwsStateError);
    });

    test('the async variants the app uses give the same root and proofs', () async {
      final fixture = _fixture();
      final published = _publish(fixture);
      final top = MerkleProof.parseTop(published.top);
      final tree = await MerkleProof.levelsAsync(top);
      expect(MerkleProof.toHex(tree.root), fixture['root']);
      expect((await MerkleProof.levelsAsync(const [])).root, Uint8List(32));
      for (final shard in [0, 1, 2047, 4094, 4095]) {
        expect(tree.pathOf(shard), MerkleProof.pathOf(top, shard));
      }
      // an odd level: the last node moves up without a sibling
      final odd = top.sublist(0, 5);
      final oddTree = await MerkleProof.levelsAsync(odd);
      expect(oddTree.root, MerkleProof.rootOf(odd));
      for (var i = 0; i < 5; i++) {
        expect(oddTree.pathOf(i), MerkleProof.pathOf(odd, i));
      }
      for (final e in fixture['entries'] as List) {
        final key = MerkleProof.fromHex(e['key'] as String);
        final leaf = (await MerkleProof.proveAsync(
          key: key,
          shardCsv: published.shards[MerkleProof.shardName(MerkleProof.shardOf(key))]!,
          top: tree,
        ))!;
        expect(leaf.amount, BigInt.parse(e['amount'] as String));
        expect(leaf.proofHex, (e['proof'] as List).cast<String>());
      }

      final stranger = MerkleProof.accountKey('0x000000000000000000000000000000000000cafe');
      final strangerShard = MerkleProof.shardName(MerkleProof.shardOf(stranger));
      expect(await MerkleProof.proveAsync(key: stranger, shardCsv: published.shards[strangerShard]!, top: tree), isNull);

      final key = MerkleProof.fromHex((fixture['entries'] as List)[0]['key'] as String);
      final own = MerkleProof.shardName(MerkleProof.shardOf(key));
      final tampered = published.shards[own]!.replaceFirst(RegExp(r',(\d+)'), ',1');
      await expectLater(MerkleProof.proveAsync(key: key, shardCsv: tampered, top: tree), throwsStateError);
    });
  });

  group('claim calldata', () {
    test('EIP-712 claim with and without a leaf', () {
      final signed = ClaimCalldata.encodeSigned(
        account: '0x00000000000000000000000000000000000D1EC7',
        deadline: 1700000000,
        signature: _signature,
        leaf: _leaf(),
      );
      expect(signed, _signed);
      final overridden = ClaimCalldata.encodeSigned(
        account: '0x00000000000000000000000000000000000D1EC7',
        deadline: 1700000000,
        signature: _signature,
        leaf: null,
      );
      expect(overridden, _signedWithoutLeaf);
    });

    test('direct claim', () {
      expect(ClaimCalldata.encodeDirect(leaf: _leaf()), _direct);
    });

    test('ZK claim from the ZKP app calldata', () {
      expect(ClaimCalldata.encodeZk(zkpAppCalldata: _zkpAppCalldata, leaf: _leaf()), _zk);
      expect(() => ClaimCalldata.encodeZk(zkpAppCalldata: '0x1234', leaf: _leaf()), throwsFormatException);
    });
  });

  group('EntitlementService', () {
    final fixture = _fixture();
    final published = _publish(fixture);
    final entry = (fixture['entries'] as List)[2] as Map<String, dynamic>;
    final account = entry['account'] as String;
    // the escrow's overrideOf(bytes32), called with the key the Rust fixture derived from the account
    final overrideCall = '0x23aa34a4${(entry['key'] as String).substring(2)}';

    final amount = BigInt.parse(entry['amount'] as String);
    final keyHex = (entry['key'] as String).toLowerCase();
    final shard = MerkleProof.shardName(MerkleProof.shardOf(MerkleProof.fromHex(keyHex)));
    // a breakdown of the entry: a third of it staked, the rest wallet balance
    final staked = amount ~/ BigInt.from(3);
    final files = {
      for (final MapEntry(:key, :value) in published.shards.entries) 'merkle/shards/$key.csv': value,
      'merkle/top.txt': published.top,
    };
    final bundle = _ListBundle({
      ...files,
      'merkle/components/$shard.csv': '$keyHex,${amount - staked},$staked,0,0,0,0,0\n',
    });

    // every eth_call's data, in the order the service made them
    final calls = <String>[];
    http.Client client({required String root, String overrideWord = '', bool paused = false, bool proofPaid = false}) =>
        MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final data = ((body['params'] as List)[0] as Map)['data'] as String;
      calls.add(data);
      final result = switch (data) {
        '0xebf0c717' => root,
        _ when data == overrideCall && overrideWord.isNotEmpty => '0x$overrideWord',
        '0x5c975abb' when paused => '0x${'1'.padLeft(64, '0')}',
        _proofPaidCall when proofPaid => '0x${'1'.padLeft(64, '0')}',
        _ => '0x${'0' * 128}',
      };
      return http.Response(jsonEncode({'jsonrpc': '2.0', 'id': body['id'], 'result': result}), 200);
    });

    EntitlementService service(http.Client c, {AssetBundle? withBundle}) => EntitlementService(
      rpcUrl: 'http://rpc.test',
      escrowAddress: '0x5555555555555555555555555555555555555555',
      bundle: withBundle ?? bundle,
      client: c,
    );

    test('reads the entry\'s breakdown when its parts add up to the leaf amount', () async {
      final result = await service(client(root: fixture['root'] as String)).fetch(account: account);
      expect(result.breakdown!.nonZero, [('Wallet balance', amount - staked), ('Staked in a delegation pool', staked)]);
    });

    test('no breakdown without the components files, or when its parts do not add up', () async {
      final none = await service(client(root: fixture['root'] as String), withBundle: _ListBundle(files))
          .fetch(account: account);
      expect(none.breakdown, isNull);
      expect(none.claimable, amount);

      final wrong = _ListBundle({...files, 'merkle/components/$shard.csv': '$keyHex,1,1,0,0,0,0,0\n'});
      final result = await service(client(root: fixture['root'] as String), withBundle: wrong).fetch(account: account);
      expect(result.breakdown, isNull);
    });

    test('reads the leaf from the bundled files and checks them against the escrow root', () async {
      final result = await service(client(root: fixture['root'] as String)).fetch(account: account);
      expect(result.overridden, isFalse);
      expect(result.paused, isFalse);
      expect(result.claimable, BigInt.parse(entry['amount'] as String));
      expect(result.leaf!.proofHex, (entry['proof'] as List).cast<String>());
    });

    test('the top tree is read and hashed once for every service on a bundle; a failed read is retried', () async {
      final counting = _CountingBundle(files)..failTop = true;
      await expectLater(
        service(client(root: fixture['root'] as String), withBundle: counting).fetch(account: account),
        throwsStateError,
      );
      counting.failTop = false;
      final first = service(client(root: fixture['root'] as String), withBundle: counting);
      final second = service(client(root: fixture['root'] as String), withBundle: counting);
      final results = await Future.wait([first.fetch(account: account), second.fetch(account: account)]);
      final leaf = await second.leaf(account: account);
      expect(counting.topReads, 2);
      expect([for (final r in results) r.leaf!.proofHex], everyElement((entry['proof'] as List).cast<String>()));
      expect(leaf!.proofHex, (entry['proof'] as List).cast<String>());
    });

    test('reads whether the escrow is paused', () async {
      final result = await service(client(root: fixture['root'] as String, paused: true)).fetch(account: account);
      expect(result.paused, isTrue);
      expect(result.claimable, BigInt.parse(entry['amount'] as String));
    });

    test('with a legacy claim\'s proof, reads whether the escrow has paid it, by its public inputs', () async {
      final proof = LegacyClaimCalldata.tryParse(_zkpAppCalldata)!;
      final paid = await service(client(root: fixture['root'] as String, proofPaid: true))
          .fetch(account: account, proof: proof);
      expect(paid.proofPaid, isTrue);
      expect(paid.claimable, amount);

      final unpaid = await service(client(root: fixture['root'] as String)).fetch(account: account, proof: proof);
      expect(unpaid.proofPaid, isFalse);

      // a proof of the same account for another destination has other public inputs
      final other = LegacyClaimCalldata.tryParse(
        _zkpAppCalldata.replaceFirst('38467f10a56226e8147bd5c8977cefc61a027b07', '73866fdd138728d9999183704b0eb0306d9111c6'),
      )!;
      final otherResult = await service(client(root: fixture['root'] as String, proofPaid: true))
          .fetch(account: account, proof: other);
      expect(otherResult.proofPaid, isFalse);

      // without a proof the escrow is not asked
      calls.clear();
      final none = await service(client(root: fixture['root'] as String, proofPaid: true)).fetch(account: account);
      expect(none.proofPaid, isFalse);
      expect(calls.where((call) => call.startsWith('0xfde53bfb')), isEmpty);
    });

    test('an override replaces the leaf\'s amount; the claim still carries the leaf for the relayer', () async {
      final word = '${BigInt.from(7).toRadixString(16).padLeft(64, '0')}${'1'.padLeft(64, '0')}';
      final result = await service(client(root: fixture['root'] as String, overrideWord: word)).fetch(account: account);
      expect(result.overridden, isTrue);
      expect(result.claimable, BigInt.from(7));
      expect(result.leaf!.proofHex, (entry['proof'] as List).cast<String>());
    });

    test('an account that has claimed: override 0, nothing to claim', () async {
      final word = '${'0' * 64}${'1'.padLeft(64, '0')}';
      final result = await service(client(root: fixture['root'] as String, overrideWord: word)).fetch(account: account);
      expect(result.overridden, isTrue);
      expect(result.claimable, BigInt.zero);
    });

    test('an escrow that cannot be read is EscrowUnreachable; the list files alone still give the entry', () async {
      final down = MockClient((_) async => http.Response('bad gateway', 502));
      await expectLater(service(down).fetch(account: account), throwsA(isA<EscrowUnreachable>()));
      final rpcError = MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final error = {'code': -32000, 'message': 'execution reverted'};
        return http.Response(jsonEncode({'jsonrpc': '2.0', 'id': body['id'], 'error': error}), 200);
      });
      await expectLater(service(rpcError).fetch(account: account), throwsA(isA<EscrowUnreachable>()));

      final listed = await service(down).listEntry(account: account);
      expect(listed.overridden, isFalse);
      expect(listed.claimable, amount);
      expect(listed.leaf!.proofHex, (entry['proof'] as List).cast<String>());
      expect(listed.breakdown!.nonZero, [('Wallet balance', amount - staked), ('Staked in a delegation pool', staked)]);

      final outside = await service(down).listEntry(account: '0x${'99' * 20}');
      expect(outside.leaf, isNull);
      expect(outside.claimable, BigInt.zero);
    });

    test('refuses files that do not lead to the escrow root, and an escrow without a root', () async {
      final otherRoot = '0x${'ab' * 32}';
      expect(service(client(root: otherRoot)).fetch(account: account), throwsStateError);
      expect(service(client(root: '0x${'0' * 64}')).fetch(account: account), throwsA(isA<RootNotSet>()));
    });

    test('before the escrow has a root, the check shows the list entry and says claims are not open', () async {
      final noRoot = service(client(root: '0x${'0' * 64}'));
      final listed = await checkEntitlement(noRoot, account);
      expect(listed.text, startsWith('In the migration list: '));
      expect(listed.warning, claimsNotOpenWarning);

      final outside = await checkEntitlement(noRoot, '0x${'99' * 20}');
      expect(outside.text, 'This address is not in the migration list.');
      expect(outside.warning, claimsNotOpenWarning);

      // an escrow that cannot be read: the same entry, with the other warning
      final down = await checkEntitlement(service(MockClient((_) async => http.Response('bad gateway', 502))), account);
      expect(down.text, listed.text);
      expect(down.warning, staleBalancesWarning);

      // once the root is set, the escrow's answer, without a warning
      final open = await checkEntitlement(service(client(root: fixture['root'] as String)), account);
      expect(open.text, startsWith('Claimable: '));
      expect(open.warning, isNull);
    });
  });
}
