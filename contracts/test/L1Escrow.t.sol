// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {L1Escrow} from "../src/L1Escrow_v2.sol";
import {L1Escrow as L1EscrowV1} from "../src/L1Escrow_v1.sol";
import {ZilToken} from "../src/ZilToken.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IAccessControlDefaultAdminRules} from
    "@openzeppelin/contracts/access/extensions/IAccessControlDefaultAdminRules.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";

interface Vm {
    function addr(uint256 privateKey) external returns (address);
    function chainId(uint256 newChainId) external;
    function expectRevert(bytes4 revertData) external;
    function expectRevert(bytes calldata revertData) external;
    function expectEmit() external;
    function getNonce(address account) external view returns (uint64);
    function prank(address sender) external;
    function sign(
        uint256 privateKey,
        bytes32 digest
    ) external returns (uint8 v, bytes32 r, bytes32 s);
    function warp(uint256 timestamp) external;
    function projectRoot() external view returns (string memory);
    function readFile(string calldata path) external view returns (string memory);
    function parseJsonBytes32(string calldata json, string calldata key) external pure returns (bytes32);
    function parseJsonBytes32Array(string calldata json, string calldata key) external pure returns (bytes32[] memory);
    function keyExistsJson(string calldata json, string calldata key) external view returns (bool);
    function parseJsonString(string calldata json, string calldata key) external pure returns (string memory);
    function parseJsonAddress(string calldata json, string calldata key) external pure returns (address);
    function parseUint(string calldata value) external pure returns (uint256);
    function toString(uint256 value) external pure returns (string memory);
}

/// @dev Builds a Merkle tree with OpenZeppelin's sorted-pair hashing; an odd node at the end of a level moves up
///      unchanged. Any tree with that hashing verifies with MerkleProof, so this need not be the list's exact layout.
library TestTree {
    function root(bytes32[] memory leaves) internal pure returns (bytes32) {
        bytes32[] memory level = leaves;
        while (level.length > 1) level = _up(level);
        return level[0];
    }

    function proof(
        bytes32[] memory leaves,
        uint256 index
    ) internal pure returns (bytes32[] memory path) {
        bytes32[] memory buf = new bytes32[](64);
        uint256 n;
        bytes32[] memory level = leaves;
        while (level.length > 1) {
            uint256 sibling = index ^ 1;
            if (sibling < level.length) buf[n++] = level[sibling];
            level = _up(level);
            index /= 2;
        }
        path = new bytes32[](n);
        for (uint256 i; i < n; ++i) path[i] = buf[i];
    }

    function _up(bytes32[] memory level) private pure returns (bytes32[] memory up) {
        up = new bytes32[]((level.length + 1) / 2);
        for (uint256 i; i < up.length; ++i) {
            if (2 * i + 1 < level.length) {
                (bytes32 a, bytes32 b) = (level[2 * i], level[2 * i + 1]);
                up[i] = a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
            } else {
                up[i] = level[2 * i];
            }
        }
    }
}

contract L1EscrowTest {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    event ClaimEvent(address indexed sender, address indexed from, uint256 amount);
    event ClaimSkipped(address indexed account, uint64 frozenUntil);

    uint256 private constant ACCOUNT_PRIVATE_KEY = 0xA11CE;
    address private constant ADMIN = address(0x0B0B);
    address private constant GUARDIAN = address(0x5AFE);
    address private constant RELAYER = address(0xBEEF);
    address private constant STRANGER = address(0xCAFE);
    // the ZKP-app fixture: a proof that SOURCE's seed phrase holder sends to DESTINATION on Ethereum mainnet (domain 1),
    // made with the ZKP app's prover and production proving key for a throwaway seed phrase
    address private constant SOURCE = 0x6d71564D78b96419c5322B6bc4079d09f1b6cBdD;
    address private constant DESTINATION = 0x38467F10a56226E8147bD5C8977CeFC61A027B07;
    // a second proof of the same seed phrase and account, for another destination
    address private constant DESTINATION2 = 0x73866fDd138728D9999183704B0Eb0306d9111c6;
    // the base field of the proof's curve points: (x, Q - y) is the negation of (x, y)
    uint256 private constant Q = 21888242871839275222246405745257275088696311157297823662689037894645226208583;
    uint256 private constant ZQ2_CHAIN_ID = 32769;
    uint64 private constant WINDOW = 7 days;
    uint64 private constant FREEZE = 5 days;

    uint256 private constant A_ACCOUNT = 1_000 ether; // the signing account, index 0
    uint256 private constant A_SOURCE = 2_000 ether; // the ZK fixture's account, index 1
    uint256 private constant A_DIRECT = 3_000 ether; // a direct claimer, index 2
    uint256 private constant A_OTHER = 4_000 ether; // index 3
    uint256 private constant A_LAST = 5_000 ether; // index 4: an odd leaf
    uint256 private constant TOTAL = A_ACCOUNT + A_SOURCE + A_DIRECT + A_OTHER + A_LAST;

    ZilToken private token;
    L1Escrow private escrow;
    address private account;
    address private direct = address(0xD1EC7);
    address private other = address(0x07E4);
    address private last = address(0x1A57);
    bytes32[] private leaves;

    function setUp() public {
        vm.chainId(1); // Ethereum mainnet
        account = vm.addr(ACCOUNT_PRIVATE_KEY);
        escrow = _deploy();
        token = ZilToken(address(escrow.TOKEN()));

        leaves.push(escrow.leaf(_key(account), A_ACCOUNT));
        leaves.push(escrow.leaf(_key(SOURCE), A_SOURCE));
        leaves.push(escrow.leaf(_key(direct), A_DIRECT));
        leaves.push(escrow.leaf(_key(other), A_OTHER));
        leaves.push(escrow.leaf(_key(last), A_LAST));
    }

    /// Deploys like the deployment script: implementation, proxy, then the token minting to the proxy, with the
    /// token's address predicted from the deployer's nonce.
    function _deploy() private returns (L1Escrow) {
        uint64 nonce = vm.getNonce(address(this));
        address predictedToken = _create(address(this), nonce + 2);
        L1Escrow implementation = new L1Escrow(IERC20(predictedToken), WINDOW, FREEZE);
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(implementation),
            abi.encodeCall(L1Escrow.initialize, (ADMIN, GUARDIAN))
        );
        ZilToken t = new ZilToken(address(proxy));
        require(address(t) == predictedToken, "token address prediction");
        return L1Escrow(address(proxy));
    }

    function _setRoot() private {
        vm.prank(ADMIN);
        escrow.setRoot(TestTree.root(leaves), TOTAL);
    }

    // --- token and deployment ---

    function test_tokenMintsTheFixedSupplyToTheEscrow() public view {
        require(token.totalSupply() == 21_000_000_000 ether, "supply");
        require(token.balanceOf(address(escrow)) == token.totalSupply(), "escrow holds the supply");
        require(keccak256(bytes(token.name())) == keccak256("Zilliqa"), "name");
        require(keccak256(bytes(token.symbol())) == keccak256("ZIL"), "symbol");
        require(token.decimals() == 18, "decimals");
    }

    function test_storageLocationIsTheErc7201Namespace() public view {
        bytes32 expected = keccak256(abi.encode(uint256(keccak256("zilliqa.l1escrow.storage")) - 1)) &
            ~bytes32(uint256(0xff));
        require(escrow.STORAGE_LOCATION() == expected, "storage location");
    }

    function test_settingsAndTypedDataDomain() public view {
        require(escrow.DOMAIN() == 1, "ZK domain");
        require(escrow.CLAIM_WINDOW() == WINDOW, "claim window");
        require(escrow.FREEZE_WINDOW() == FREEZE, "freeze window");
        (, string memory name, string memory version, uint256 chainId, address verifying, , ) = escrow.eip712Domain();
        require(keccak256(bytes(name)) == keccak256("L1Escrow"), "EIP-712 name");
        require(keccak256(bytes(version)) == keccak256("1"), "EIP-712 version");
        require(chainId == block.chainid, "EIP-712 chain");
        require(verifying == address(escrow), "EIP-712 verifying contract");
    }

    function test_initializeCannotBeCalledTwiceNorOnTheImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        escrow.initialize(STRANGER, STRANGER);

        L1Escrow implementation = new L1Escrow(IERC20(address(token)), WINDOW, FREEZE);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(STRANGER, STRANGER);
    }

    function test_upgradeRequiresAdmin() public {
        L1Escrow next = new L1Escrow(IERC20(address(token)), WINDOW, FREEZE);
        vm.prank(STRANGER);
        vm.expectRevert(_notAdmin(STRANGER));
        escrow.upgradeToAndCall(address(next), "");

        vm.prank(ADMIN);
        escrow.upgradeToAndCall(address(next), "");
    }

    /// An upgrade to a new implementation keeps everything in the proxy's storage: the root, what is owed, claims,
    /// corrections, freezes, the pause, the admin and the guardian; claims and governance work on afterwards.
    function test_upgradeKeepsTheState() public {
        _setRoot();
        vm.prank(direct);
        escrow.claim(A_DIRECT, TestTree.proof(leaves, 2));
        vm.prank(ADMIN);
        escrow.setEntitlement(_key(other), A_OTHER, A_OTHER + 1 ether, A_OTHER, TestTree.proof(leaves, 3));
        vm.prank(GUARDIAN);
        escrow.freeze(_key(last));
        vm.prank(GUARDIAN);
        escrow.pause();
        uint256 outstanding = escrow.outstanding();
        uint64 frozenUntil = escrow.frozenUntil(_key(last));

        L1Escrow next = new L1Escrow(IERC20(address(token)), WINDOW, FREEZE);
        vm.prank(ADMIN);
        escrow.upgradeToAndCall(address(next), "");

        require(escrow.root() == TestTree.root(leaves), "root");
        require(escrow.outstanding() == outstanding && outstanding == TOTAL - A_DIRECT + 1 ether, "outstanding");
        (uint256 claimedAmount, bool claimedSet) = escrow.overrideOf(_key(direct));
        require(claimedAmount == 0 && claimedSet, "a claim");
        (uint256 corrected, bool correctedSet) = escrow.overrideOf(_key(other));
        require(corrected == A_OTHER + 1 ether && correctedSet, "a correction");
        require(escrow.frozenUntil(_key(last)) == frozenUntil && frozenUntil > block.timestamp, "a freeze");
        require(escrow.paused(), "the pause");
        require(
            escrow.hasRole(escrow.DEFAULT_ADMIN_ROLE(), ADMIN) && escrow.hasRole(escrow.GUARDIAN_ROLE(), GUARDIAN),
            "admin and guardian"
        );

        vm.prank(ADMIN);
        escrow.unpause();
        vm.prank(other);
        escrow.claim(0, new bytes32[](0));
        require(token.balanceOf(other) == A_OTHER + 1 ether, "a claim after the upgrade");
        vm.prank(direct);
        vm.expectRevert(L1Escrow.NothingToClaim.selector);
        escrow.claim(A_DIRECT, TestTree.proof(leaves, 2));
    }

    function test_adminRoleMovesInTwoSteps() public {
        bytes32 admin = escrow.DEFAULT_ADMIN_ROLE();
        require(escrow.defaultAdmin() == ADMIN && escrow.owner() == ADMIN, "default admin");
        require(escrow.defaultAdminDelay() == 0, "admin delay");

        // the default admin role moves only by a transfer, not by grantRole or revokeRole
        vm.prank(ADMIN);
        vm.expectRevert(IAccessControlDefaultAdminRules.AccessControlEnforcedDefaultAdminRules.selector);
        escrow.grantRole(admin, STRANGER);
        vm.prank(ADMIN);
        vm.expectRevert(IAccessControlDefaultAdminRules.AccessControlEnforcedDefaultAdminRules.selector);
        escrow.revokeRole(admin, ADMIN);

        vm.prank(STRANGER);
        vm.expectRevert(_notAdmin(STRANGER));
        escrow.beginDefaultAdminTransfer(STRANGER);

        vm.prank(ADMIN);
        escrow.beginDefaultAdminTransfer(STRANGER);
        (address pending, uint48 schedule) = escrow.pendingDefaultAdmin();
        require(pending == STRANGER && schedule == block.timestamp, "pending admin");
        require(escrow.defaultAdmin() == ADMIN, "admin changed before acceptance");

        vm.warp(block.timestamp + 1);
        vm.prank(GUARDIAN);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControlDefaultAdminRules.AccessControlInvalidDefaultAdmin.selector, GUARDIAN)
        );
        escrow.acceptDefaultAdminTransfer();

        vm.prank(STRANGER);
        escrow.acceptDefaultAdminTransfer();
        require(escrow.defaultAdmin() == STRANGER && !escrow.hasRole(admin, ADMIN), "new admin");
        (pending,) = escrow.pendingDefaultAdmin();
        require(pending == address(0), "pending cleared");
        vm.prank(ADMIN);
        vm.expectRevert(_notAdmin(ADMIN));
        escrow.sweepUnallocated(ADMIN, 1);
        vm.prank(STRANGER);
        escrow.sweepUnallocated(STRANGER, 1);
    }

    /// The admin role is renounced only in the default admin rules' two steps: a transfer to address(0), then
    /// renounceRole once the admin delay has passed. Afterwards nobody can unpause, set the root, correct or upgrade.
    function test_adminRoleIsRenouncedOnlyInTwoSteps() public {
        bytes32 admin = escrow.DEFAULT_ADMIN_ROLE();
        vm.prank(ADMIN);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControlDefaultAdminRules.AccessControlEnforcedDefaultAdminDelay.selector, 0)
        );
        escrow.renounceRole(admin, ADMIN);

        _setRoot();
        vm.prank(GUARDIAN);
        escrow.pause();

        vm.prank(ADMIN);
        escrow.beginDefaultAdminTransfer(address(0));
        vm.prank(ADMIN);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControlDefaultAdminRules.AccessControlEnforcedDefaultAdminDelay.selector, block.timestamp
            )
        );
        escrow.renounceRole(admin, ADMIN);
        require(escrow.defaultAdmin() == ADMIN, "renounced before the delay");

        vm.warp(block.timestamp + 1);
        vm.prank(ADMIN);
        escrow.renounceRole(admin, ADMIN);
        require(escrow.defaultAdmin() == address(0) && !escrow.hasRole(admin, ADMIN), "renounced");
        vm.prank(ADMIN);
        vm.expectRevert(_notAdmin(ADMIN));
        escrow.unpause();
        require(escrow.paused(), "paused for good");

        // a guardian renounces its own role at once
        bytes32 guardian = escrow.GUARDIAN_ROLE();
        vm.prank(GUARDIAN);
        escrow.renounceRole(guardian, GUARDIAN);
        require(!escrow.hasRole(guardian, GUARDIAN), "guardian renounced");
    }

    // --- root ---

    function test_setRootOnceByAdminAndBackedByBalance() public {
        bytes32 r = TestTree.root(leaves);

        vm.prank(STRANGER);
        vm.expectRevert(_notAdmin(STRANGER));
        escrow.setRoot(r, TOTAL);

        vm.prank(ADMIN);
        vm.expectRevert(L1Escrow.InvalidRoot.selector);
        escrow.setRoot(bytes32(0), TOTAL);

        uint256 supply = token.totalSupply();
        vm.prank(ADMIN);
        vm.expectRevert(abi.encodeWithSelector(L1Escrow.ExceedsCap.selector, supply));
        escrow.setRoot(r, supply + 1);

        vm.prank(ADMIN);
        escrow.setRoot(r, TOTAL);
        require(escrow.root() == r, "root");
        require(escrow.outstanding() == TOTAL, "outstanding");
        require(escrow.unallocated() == supply - TOTAL, "unallocated");

        vm.prank(ADMIN);
        vm.expectRevert(L1Escrow.RootAlreadySet.selector);
        escrow.setRoot(r, TOTAL);
    }

    function test_nothingCanBeClaimedOrCorrectedBeforeTheRoot() public {
        bytes32[] memory proof = TestTree.proof(leaves, 2);
        vm.prank(direct);
        vm.expectRevert(L1Escrow.RootNotSet.selector);
        escrow.claim(A_DIRECT, proof);

        vm.prank(ADMIN);
        vm.expectRevert(L1Escrow.RootNotSet.selector);
        escrow.setEntitlement(_key(direct), 0, 1 ether, 0, new bytes32[](0));
    }

    // --- claims ---

    function test_claimDirectPaysCallerOnce() public {
        _setRoot();
        bytes32[] memory proof = TestTree.proof(leaves, 2);
        require(escrow.claimable(_key(direct), A_DIRECT, proof) == A_DIRECT, "claimable before");

        vm.prank(direct);
        escrow.claim(A_DIRECT, proof);

        require(token.balanceOf(direct) == A_DIRECT, "caller was not paid");
        require(escrow.outstanding() == TOTAL - A_DIRECT, "outstanding");
        (uint256 amount, bool set) = escrow.overrideOf(_key(direct));
        require(set && amount == 0, "claim recorded as a zero override");
        require(escrow.claimable(_key(direct), A_DIRECT, proof) == 0, "claimable after");

        vm.prank(direct);
        vm.expectRevert(L1Escrow.NothingToClaim.selector);
        escrow.claim(A_DIRECT, proof);
    }

    function test_claimOfTheOddLastLeaf() public {
        _setRoot();
        vm.prank(last);
        escrow.claim(A_LAST, TestTree.proof(leaves, 4));
        require(token.balanceOf(last) == A_LAST, "odd leaf paid");
    }

    function test_claimRejectsWrongAmountProofOrAccount() public {
        _setRoot();
        bytes32[] memory proof = TestTree.proof(leaves, 2);

        vm.prank(direct);
        vm.expectRevert(L1Escrow.InvalidMerkleProof.selector);
        escrow.claim(A_DIRECT + 1, proof);

        vm.prank(direct);
        vm.expectRevert(L1Escrow.InvalidMerkleProof.selector);
        escrow.claim(A_DIRECT, TestTree.proof(leaves, 3));

        vm.prank(STRANGER);
        vm.expectRevert(L1Escrow.InvalidMerkleProof.selector);
        escrow.claim(A_DIRECT, proof);

        require(escrow.claimable(_key(direct), A_DIRECT + 1, proof) == 0, "claimable of a wrong leaf");
    }

    function test_claimWithSignaturePaysTheSigningAccount() public {
        _setRoot();
        uint64 deadline = uint64(block.timestamp + WINDOW);
        bytes memory signature = _signClaim(account, deadline);

        vm.prank(RELAYER);
        escrow.claim(account, deadline, signature, A_ACCOUNT, TestTree.proof(leaves, 0));

        require(token.balanceOf(account) == A_ACCOUNT, "account was not paid");
        require(token.balanceOf(RELAYER) == 0, "relayer was paid");
    }

    function test_claimWithSignatureSurvivesAQueueWithinTheWindowOnly() public {
        _setRoot();
        bytes32[] memory proof = TestTree.proof(leaves, 0);

        uint64 tooLate = uint64(block.timestamp + WINDOW + 1);
        bytes memory overlong = _signClaim(account, tooLate);
        vm.expectRevert(L1Escrow.InvalidDeadline.selector);
        escrow.claim(account, tooLate, overlong, A_ACCOUNT, proof);

        uint64 deadline = uint64(block.timestamp + WINDOW);
        bytes memory signature = _signClaim(account, deadline);
        vm.warp(block.timestamp + WINDOW + 1);
        vm.expectRevert(L1Escrow.SignatureExpired.selector);
        escrow.claim(account, deadline, signature, A_ACCOUNT, proof);

        vm.warp(deadline);
        escrow.claim(account, deadline, signature, A_ACCOUNT, proof);
        require(token.balanceOf(account) == A_ACCOUNT, "paid at the deadline");
    }

    function test_claimWithSignatureRejectsAnotherSignerAndChain() public {
        _setRoot();
        bytes32[] memory proof = TestTree.proof(leaves, 0);
        uint64 deadline = uint64(block.timestamp + 1 hours);
        bytes memory signature = _signClaim(account, deadline);

        vm.expectRevert(L1Escrow.InvalidSignature.selector);
        escrow.claim(direct, deadline, signature, A_DIRECT, TestTree.proof(leaves, 2));

        vm.chainId(block.chainid + 1);
        vm.expectRevert(L1Escrow.InvalidSignature.selector);
        escrow.claim(account, deadline, signature, A_ACCOUNT, proof);
    }

    function test_claimWithZkProofPaysTheDestination() public {
        _setRoot();
        _claimZk(escrow, A_SOURCE, TestTree.proof(leaves, 1));

        require(token.balanceOf(DESTINATION) == A_SOURCE, "destination was not paid");
        require(escrow.outstanding() == TOTAL - A_SOURCE, "outstanding");

        vm.expectRevert(L1Escrow.ProofAlreadyPaid.selector);
        _claimZk(escrow, A_SOURCE, TestTree.proof(leaves, 1));
    }

    function test_claimWithZkProofRequiresThisChainsId() public {
        _setRoot();
        // a proof already used on Zilliqa 2 (domain 32769) cannot be replayed here
        (
            uint256[2] memory pA,
            uint256[2][2] memory pB,
            uint256[2] memory pC,
            uint256[4] memory pubSignals
        ) = abi.decode(_zq2Fixture(), (uint256[2], uint256[2][2], uint256[2], uint256[4]));
        vm.expectRevert(abi.encodeWithSelector(L1Escrow.InvalidDomain.selector, ZQ2_CHAIN_ID));
        escrow.claim(pA, pB, pC, pubSignals, A_SOURCE, TestTree.proof(leaves, 1));

        // the domain is the chain's ID, so this escrow's proofs are refused on any other chain
        vm.chainId(ZQ2_CHAIN_ID);
        require(escrow.DOMAIN() == ZQ2_CHAIN_ID, "domain follows the chain ID");
        vm.expectRevert(abi.encodeWithSelector(L1Escrow.InvalidDomain.selector, 1));
        _claimZk(escrow, A_SOURCE, TestTree.proof(leaves, 1));
    }

    function test_claimWithZkProofRejectsATamperedSourceDestinationOrHardenedFlag() public {
        _setRoot();
        bytes32[] memory proof = TestTree.proof(leaves, 1);
        // public signals 0, 1 and 3: the legacy account, the destination and isHardened, all bound by the proof
        uint256[3] memory tampered = [uint256(0), 1, 3];
        for (uint256 i; i < tampered.length; ++i) {
            (
                uint256[2] memory pA,
                uint256[2][2] memory pB,
                uint256[2] memory pC,
                uint256[4] memory pubSignals
            ) = abi.decode(_zkFixture(), (uint256[2], uint256[2][2], uint256[2], uint256[4]));
            pubSignals[tampered[i]] ^= 1;
            vm.expectRevert(abi.encodeWithSignature("Error(string)", "Zk-proof failed"));
            escrow.claim(pA, pB, pC, pubSignals, A_SOURCE, proof);
        }
    }

    function test_claimWithSignatureRejectsATamperedDeadlineAndAReplay() public {
        _setRoot();
        bytes32[] memory proof = TestTree.proof(leaves, 0);
        uint64 deadline = uint64(block.timestamp + WINDOW);
        bytes memory signature = _signClaim(account, deadline);

        vm.expectRevert(L1Escrow.InvalidSignature.selector);
        escrow.claim(account, deadline - 1, signature, A_ACCOUNT, proof);

        escrow.claim(account, deadline, signature, A_ACCOUNT, proof);
        vm.expectRevert(L1Escrow.NothingToClaim.selector);
        escrow.claim(account, deadline, signature, A_ACCOUNT, proof);
    }

    /// A proof that was paid is public. Once a correction gives its account a new amount, anyone could resend it and
    /// have that amount paid to the proof's old destination, which the holder may no longer want or control. The
    /// escrow refuses a paid proof in any encoding, and pays the holder's new proof, for another destination.
    function test_aPaidProofIsRefusedAndACorrectionIsClaimedWithANewProof() public {
        _setRoot();
        bytes32[] memory merkleProof = TestTree.proof(leaves, 1);
        require(!escrow.proofPaid(_signals(_zkFixture())), "paid before the claim");
        _claimZk(escrow, A_SOURCE, merkleProof);
        require(escrow.proofPaid(_signals(_zkFixture())), "the paid proof is not recorded");
        require(!escrow.proofPaid(_signals(_zkFixture2())), "the record is not by the proof's public inputs");

        vm.prank(ADMIN);
        escrow.setEntitlement(_key(SOURCE), 0, 500 ether, 0, new bytes32[](0));

        // anyone resends the old proof: as it was, without the leaf, and negated
        vm.prank(STRANGER);
        vm.expectRevert(L1Escrow.ProofAlreadyPaid.selector);
        this.claimZk(_zkFixture(), A_SOURCE, merkleProof);
        vm.prank(STRANGER);
        vm.expectRevert(L1Escrow.ProofAlreadyPaid.selector);
        this.claimZk(_zkFixture(), 0, new bytes32[](0));
        // (-A, -B, C) is other calldata that verifies for the same public inputs: were it not valid, the escrow
        // would revert with "Zk-proof failed" before it looks the proof up
        (
            uint256[2] memory pA,
            uint256[2][2] memory pB,
            uint256[2] memory pC,
            uint256[4] memory pubSignals
        ) = abi.decode(_zkFixture(), (uint256[2], uint256[2][2], uint256[2], uint256[4]));
        (pA[1], pB[1][0], pB[1][1]) = (Q - pA[1], Q - pB[1][0], Q - pB[1][1]);
        vm.expectRevert(L1Escrow.ProofAlreadyPaid.selector);
        escrow.claim(pA, pB, pC, pubSignals, 0, new bytes32[](0));
        require(token.balanceOf(DESTINATION) == A_SOURCE, "the old destination was paid again");
        require(escrow.outstanding() == TOTAL - A_SOURCE + 500 ether, "the correction is still owed");

        // the holder's new proof pays the correction to its destination, once
        vm.prank(RELAYER);
        this.claimZk(_zkFixture2(), 0, new bytes32[](0));
        require(token.balanceOf(DESTINATION2) == 500 ether, "the new destination was not paid");
        require(token.balanceOf(DESTINATION) == A_SOURCE, "the old destination");
        require(escrow.outstanding() == TOTAL - A_SOURCE, "outstanding");
        vm.expectRevert(L1Escrow.ProofAlreadyPaid.selector);
        this.claimZk(_zkFixture2(), 0, new bytes32[](0));
    }

    /// The negated proof is paid like the original while its public inputs have not been paid: the record must not
    /// be by the proof's bytes.
    function test_aNegatedProofIsThePaidProof() public {
        _setRoot();
        (
            uint256[2] memory pA,
            uint256[2][2] memory pB,
            uint256[2] memory pC,
            uint256[4] memory pubSignals
        ) = abi.decode(_zkFixture(), (uint256[2], uint256[2][2], uint256[2], uint256[4]));
        (pA[1], pB[1][0], pB[1][1]) = (Q - pA[1], Q - pB[1][0], Q - pB[1][1]);
        escrow.claim(pA, pB, pC, pubSignals, A_SOURCE, TestTree.proof(leaves, 1));
        require(token.balanceOf(DESTINATION) == A_SOURCE, "the negated proof was not paid");

        vm.prank(ADMIN);
        escrow.setEntitlement(_key(SOURCE), 0, 500 ether, 0, new bytes32[](0));
        vm.expectRevert(L1Escrow.ProofAlreadyPaid.selector);
        _claimZk(escrow, 0, new bytes32[](0));
    }

    /// A claim that reverts records nothing: the holder sends the same proof again once the claims resume.
    function test_aProofIsRecordedOnlyWhenItPays() public {
        _setRoot();
        bytes32[] memory merkleProof = TestTree.proof(leaves, 1);

        vm.prank(GUARDIAN);
        escrow.pause();
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        _claimZk(escrow, A_SOURCE, merkleProof);
        vm.prank(ADMIN);
        escrow.unpause();

        vm.prank(GUARDIAN);
        escrow.freeze(_key(SOURCE));
        vm.expectRevert(abi.encodeWithSelector(L1Escrow.KeyFrozen.selector, uint64(block.timestamp) + FREEZE));
        _claimZk(escrow, A_SOURCE, merkleProof);
        vm.warp(block.timestamp + FREEZE);

        vm.expectRevert(L1Escrow.InvalidMerkleProof.selector);
        _claimZk(escrow, A_SOURCE + 1, merkleProof);

        require(!escrow.proofPaid(_signals(_zkFixture())), "a claim that reverted used up its proof");
        _claimZk(escrow, A_SOURCE, merkleProof);
        require(token.balanceOf(DESTINATION) == A_SOURCE, "destination was not paid");
        require(escrow.proofPaid(_signals(_zkFixture())), "the paid proof is not recorded");
    }

    /// The record is part of the proxy's storage: an upgrade keeps it.
    function test_paidProofsSurviveAnUpgrade() public {
        _setRoot();
        _claimZk(escrow, A_SOURCE, TestTree.proof(leaves, 1));
        L1Escrow next = new L1Escrow(IERC20(address(token)), WINDOW, FREEZE);
        vm.prank(ADMIN);
        escrow.upgradeToAndCall(address(next), "");
        vm.prank(ADMIN);
        escrow.setEntitlement(_key(SOURCE), 0, 500 ether, 0, new bytes32[](0));
        vm.expectRevert(L1Escrow.ProofAlreadyPaid.selector);
        _claimZk(escrow, 0, new bytes32[](0));
    }

    // --- corrections ---

    function test_correctionLowersAnUnclaimedLeafAndTheClaimNeedsNoProof() public {
        _setRoot();
        bytes32[] memory proof = TestTree.proof(leaves, 2);
        uint256 lowered = A_DIRECT - 500 ether;

        vm.prank(ADMIN);
        escrow.setEntitlement(_key(direct), A_DIRECT, lowered, A_DIRECT, proof);
        require(escrow.outstanding() == TOTAL - 500 ether, "outstanding lowered");
        require(escrow.claimable(_key(direct), A_DIRECT, proof) == lowered, "override replaces the leaf");

        vm.prank(direct);
        escrow.claim(0, new bytes32[](0));
        require(token.balanceOf(direct) == lowered, "paid the corrected amount");
        require(escrow.outstanding() == TOTAL - A_DIRECT, "outstanding after claim");
    }

    function test_correctionRaisesAClaimedAccount() public {
        _setRoot();
        vm.prank(direct);
        escrow.claim(A_DIRECT, TestTree.proof(leaves, 2));

        vm.prank(ADMIN);
        escrow.setEntitlement(_key(direct), 0, 100 ether, 0, new bytes32[](0));
        require(escrow.outstanding() == TOTAL - A_DIRECT + 100 ether, "outstanding raised");

        vm.prank(direct);
        escrow.claim(0, new bytes32[](0));
        require(token.balanceOf(direct) == A_DIRECT + 100 ether, "paid the raise");
    }

    function test_correctionAddsAKeyNotInTheList() public {
        _setRoot();
        vm.prank(ADMIN);
        escrow.setEntitlement(_key(STRANGER), 0, 7 ether, 0, new bytes32[](0));

        vm.prank(STRANGER);
        escrow.claim(0, new bytes32[](0));
        require(token.balanceOf(STRANGER) == 7 ether, "new key paid");
    }

    function test_correctionOfAnOverriddenKeyUsesTheOverride() public {
        _setRoot();
        bytes32 key = _key(direct);
        bytes32[] memory proof = TestTree.proof(leaves, 2);
        vm.prank(ADMIN);
        escrow.setEntitlement(key, A_DIRECT, 10 ether, A_DIRECT, proof);

        vm.prank(ADMIN);
        vm.expectRevert(abi.encodeWithSelector(L1Escrow.BalanceChanged.selector, 10 ether));
        escrow.setEntitlement(key, A_DIRECT, 20 ether, A_DIRECT, proof);

        vm.prank(ADMIN);
        escrow.setEntitlement(key, 10 ether, 20 ether, 0, new bytes32[](0));
        require(escrow.claimable(key, 0, new bytes32[](0)) == 20 ether, "second correction");
    }

    function test_correctionRevertsWhenAClaimLandsFirst() public {
        _setRoot();
        bytes32[] memory proof = TestTree.proof(leaves, 2);
        vm.prank(direct);
        escrow.claim(A_DIRECT, proof);

        vm.prank(ADMIN);
        vm.expectRevert(abi.encodeWithSelector(L1Escrow.BalanceChanged.selector, 0));
        escrow.setEntitlement(_key(direct), A_DIRECT, A_DIRECT + 1 ether, A_DIRECT, proof);
    }

    function test_correctionRejectsABadProofStrangersAndOversizedAmounts() public {
        _setRoot();
        bytes32[] memory proof = TestTree.proof(leaves, 2);

        vm.prank(ADMIN);
        vm.expectRevert(L1Escrow.InvalidMerkleProof.selector);
        escrow.setEntitlement(_key(direct), A_DIRECT + 1, 0, A_DIRECT + 1, proof);

        vm.prank(STRANGER);
        vm.expectRevert(_notAdmin(STRANGER));
        escrow.setEntitlement(_key(direct), A_DIRECT, 0, A_DIRECT, proof);

        vm.prank(ADMIN);
        vm.expectRevert(L1Escrow.AmountTooLarge.selector);
        escrow.setEntitlement(_key(direct), A_DIRECT, uint256(type(uint128).max) + 1, A_DIRECT, proof);
    }

    function test_correctionIncreaseMustFitInUnallocated() public {
        _setRoot();
        uint256 free = escrow.unallocated();

        vm.prank(ADMIN);
        vm.expectRevert(abi.encodeWithSelector(L1Escrow.ExceedsCap.selector, free));
        escrow.setEntitlement(_key(STRANGER), 0, free + 1, 0, new bytes32[](0));

        vm.prank(ADMIN);
        escrow.setEntitlement(_key(STRANGER), 0, free, 0, new bytes32[](0));
        require(escrow.unallocated() == 0, "all allocated");
    }

    // --- pause ---

    function test_rolesAreGrantedAtInitializationAndGuardiansManagedByTheAdmin() public {
        bytes32 admin = escrow.DEFAULT_ADMIN_ROLE();
        bytes32 guardian = escrow.GUARDIAN_ROLE();
        require(escrow.hasRole(admin, ADMIN) && !escrow.hasRole(guardian, ADMIN), "admin");
        require(escrow.hasRole(guardian, GUARDIAN) && !escrow.hasRole(admin, GUARDIAN), "guardian");
        require(escrow.getRoleAdmin(guardian) == admin, "guardian role's admin");
        require(!escrow.paused(), "paused at start");

        uint64 nonce = vm.getNonce(address(this));
        L1Escrow implementation = new L1Escrow(IERC20(_create(address(this), nonce + 2)), WINDOW, FREEZE);
        vm.expectRevert(L1Escrow.ZeroAddress.selector);
        new ERC1967Proxy(address(implementation), abi.encodeCall(L1Escrow.initialize, (ADMIN, address(0))));
        vm.expectRevert(L1Escrow.ZeroAddress.selector);
        new ERC1967Proxy(address(implementation), abi.encodeCall(L1Escrow.initialize, (address(0), GUARDIAN)));

        vm.prank(STRANGER);
        vm.expectRevert(_notAdmin(STRANGER));
        escrow.grantRole(guardian, STRANGER);
        vm.prank(GUARDIAN);
        vm.expectRevert(_notAdmin(GUARDIAN));
        escrow.grantRole(guardian, STRANGER);

        vm.prank(ADMIN);
        escrow.grantRole(guardian, STRANGER);
        vm.prank(ADMIN);
        escrow.revokeRole(guardian, GUARDIAN);
        require(escrow.hasRole(guardian, STRANGER) && !escrow.hasRole(guardian, GUARDIAN), "replaced");
        vm.prank(GUARDIAN);
        vm.expectRevert(_notGuardian(GUARDIAN));
        escrow.pause();
        vm.prank(STRANGER);
        escrow.pause();
        require(escrow.paused(), "the new guardian pauses");
    }

    function test_onlyTheGuardianPausesAndItStopsEveryClaimPath() public {
        _setRoot();
        vm.prank(ADMIN);
        vm.expectRevert(_notGuardian(ADMIN));
        escrow.pause();
        vm.prank(STRANGER);
        vm.expectRevert(_notGuardian(STRANGER));
        escrow.pause();

        vm.prank(GUARDIAN);
        escrow.pause();

        vm.prank(direct);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        escrow.claim(A_DIRECT, TestTree.proof(leaves, 2));

        uint64 deadline = uint64(block.timestamp + WINDOW);
        bytes memory signature = _signClaim(account, deadline);
        bytes32[] memory proof = TestTree.proof(leaves, 0);
        vm.prank(RELAYER);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        escrow.claim(account, deadline, signature, A_ACCOUNT, proof);

        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        _claimZk(escrow, A_SOURCE, TestTree.proof(leaves, 1));

        require(escrow.outstanding() == TOTAL, "nothing paid");
    }

    function test_onlyAnAdminUnpauses() public {
        _setRoot();
        vm.prank(GUARDIAN);
        escrow.pause();

        vm.prank(GUARDIAN);
        vm.expectRevert(_notAdmin(GUARDIAN));
        escrow.unpause();

        vm.prank(ADMIN);
        escrow.unpause();
        vm.prank(direct);
        escrow.claim(A_DIRECT, TestTree.proof(leaves, 2));
        require(token.balanceOf(direct) == A_DIRECT, "claims resume");
    }

    function test_governanceIsNotPaused() public {
        vm.prank(GUARDIAN);
        escrow.pause();

        _setRoot();
        vm.prank(ADMIN);
        escrow.setEntitlement(_key(direct), A_DIRECT, 1 ether, A_DIRECT, TestTree.proof(leaves, 2));
        vm.prank(ADMIN);
        escrow.sweepUnallocated(STRANGER, 1 ether);
        L1Escrow next = new L1Escrow(IERC20(address(token)), WINDOW, FREEZE);
        vm.prank(ADMIN);
        escrow.upgradeToAndCall(address(next), "");

        require(escrow.paused(), "still paused after the upgrade");
        require(escrow.hasRole(escrow.GUARDIAN_ROLE(), GUARDIAN), "guardian kept");
        require(escrow.claimable(_key(direct), 0, new bytes32[](0)) == 1 ether, "corrected");
    }

    // --- freeze ---

    function test_onlyTheGuardianFreezesAKey() public {
        _setRoot();
        vm.prank(ADMIN);
        vm.expectRevert(_notGuardian(ADMIN));
        escrow.freeze(_key(direct));
        vm.prank(direct);
        vm.expectRevert(_notGuardian(direct));
        escrow.freeze(_key(direct));

        require(escrow.frozenUntil(_key(direct)) == 0, "frozen at start");
        vm.prank(GUARDIAN);
        escrow.freeze(_key(direct));
        require(escrow.frozenUntil(_key(direct)) == block.timestamp + FREEZE, "frozen for the window");
    }

    function test_freezeStopsEveryClaimPathOfItsKeyOnly() public {
        _setRoot();
        bytes memory frozen = abi.encodeWithSelector(L1Escrow.KeyFrozen.selector, uint64(block.timestamp + FREEZE));
        bytes32[3] memory keys = [_key(direct), _key(account), _key(SOURCE)];
        for (uint256 i; i < keys.length; ++i) {
            vm.prank(GUARDIAN);
            escrow.freeze(keys[i]);
        }

        vm.prank(direct);
        vm.expectRevert(frozen);
        escrow.claim(A_DIRECT, TestTree.proof(leaves, 2));

        uint64 deadline = uint64(block.timestamp + WINDOW);
        bytes memory signature = _signClaim(account, deadline);
        bytes32[] memory proof = TestTree.proof(leaves, 0);
        vm.prank(RELAYER);
        vm.expectRevert(frozen);
        escrow.claim(account, deadline, signature, A_ACCOUNT, proof);

        vm.expectRevert(frozen);
        _claimZk(escrow, A_SOURCE, TestTree.proof(leaves, 1));

        // the entitlements are as they were, and every other key claims
        require(escrow.claimable(_key(direct), A_DIRECT, TestTree.proof(leaves, 2)) == A_DIRECT, "claimable changed");
        (, bool set) = escrow.overrideOf(_key(direct));
        require(!set, "a freeze is not an override");
        require(escrow.outstanding() == TOTAL, "a frozen key was paid");
        vm.prank(other);
        escrow.claim(A_OTHER, TestTree.proof(leaves, 3));
        require(token.balanceOf(other) == A_OTHER, "another key was stopped");
    }

    /// No transaction ends a freeze: it runs out, and the guardian has none left for the key until a correction.
    function test_freezeEndsByItselfAndIsNotRenewed() public {
        _setRoot();
        bytes32[] memory proof = TestTree.proof(leaves, 2);
        vm.prank(GUARDIAN);
        escrow.freeze(_key(direct));
        uint64 until = uint64(block.timestamp + FREEZE);

        vm.prank(GUARDIAN);
        vm.expectRevert(L1Escrow.FreezeUsed.selector);
        escrow.freeze(_key(direct));

        vm.warp(until - 1);
        vm.prank(direct);
        vm.expectRevert(abi.encodeWithSelector(L1Escrow.KeyFrozen.selector, until));
        escrow.claim(A_DIRECT, proof);

        vm.warp(until);
        vm.prank(GUARDIAN);
        vm.expectRevert(L1Escrow.FreezeUsed.selector);
        escrow.freeze(_key(direct));
        vm.prank(direct);
        escrow.claim(A_DIRECT, proof);
        require(token.balanceOf(direct) == A_DIRECT, "paid once the freeze ran out");
    }

    /// What a freeze is for: the key cannot claim before its correction lands, and the correction ends the freeze.
    function test_correctionOfAFrozenKeyIsNotOutrunAndEndsTheFreeze() public {
        _setRoot();
        bytes32[] memory proof = TestTree.proof(leaves, 2);
        vm.prank(GUARDIAN);
        escrow.freeze(_key(direct));

        vm.prank(direct);
        vm.expectRevert(abi.encodeWithSelector(L1Escrow.KeyFrozen.selector, uint64(block.timestamp + FREEZE)));
        escrow.claim(A_DIRECT, proof);

        vm.warp(block.timestamp + 2 days); // a timelock's delay
        vm.prank(ADMIN);
        escrow.setEntitlement(_key(direct), A_DIRECT, 10 ether, A_DIRECT, proof);
        require(escrow.frozenUntil(_key(direct)) == 0, "the correction did not end the freeze");

        vm.prank(direct);
        escrow.claim(0, new bytes32[](0));
        require(token.balanceOf(direct) == 10 ether, "paid the corrected amount");

        vm.prank(GUARDIAN);
        escrow.freeze(_key(direct)); // a correction allows another freeze
        require(escrow.frozenUntil(_key(direct)) == block.timestamp + FREEZE, "not frozen again");
    }

    // --- the guardian's claims for EVM accounts (claimFor, VERSION 2) ---

    function test_versionIsTwo() public view {
        require(escrow.VERSION() == 2, "VERSION");
    }

    /// The guardian claims for several accounts in one call: each is paid to its own address, as if it had claimed
    /// directly, and cannot claim again.
    function test_claimForPaysEachAccountToItsOwnAddress() public {
        _setRoot();
        (address[] memory accounts, uint256[] memory amounts, bytes32[][] memory proofs) = _batch2(2, 3);

        vm.expectEmit();
        emit ClaimEvent(GUARDIAN, direct, A_DIRECT);
        vm.expectEmit();
        emit ClaimEvent(GUARDIAN, other, A_OTHER);
        vm.prank(GUARDIAN);
        uint256 paid = escrow.claimFor(accounts, amounts, proofs);

        require(paid == A_DIRECT + A_OTHER, "paid");
        require(token.balanceOf(direct) == A_DIRECT && token.balanceOf(other) == A_OTHER, "paid to the accounts");
        require(token.balanceOf(GUARDIAN) == 0, "nothing to the guardian");
        require(escrow.outstanding() == TOTAL - A_DIRECT - A_OTHER, "outstanding");
        (uint256 left, bool set) = escrow.overrideOf(_key(direct));
        require(left == 0 && set, "recorded as claimed");
        vm.prank(direct);
        vm.expectRevert(L1Escrow.NothingToClaim.selector);
        escrow.claim(A_DIRECT, TestTree.proof(leaves, 2));
    }

    function test_claimForIsTheGuardiansOnlyAndStopsWhenPaused() public {
        _setRoot();
        (address[] memory accounts, uint256[] memory amounts, bytes32[][] memory proofs) = _batch2(2, 3);
        vm.prank(ADMIN);
        vm.expectRevert(_notGuardian(ADMIN));
        escrow.claimFor(accounts, amounts, proofs);
        vm.prank(direct);
        vm.expectRevert(_notGuardian(direct));
        escrow.claimFor(accounts, amounts, proofs);

        vm.prank(GUARDIAN);
        escrow.pause();
        vm.prank(GUARDIAN);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        escrow.claimFor(accounts, amounts, proofs);
        require(escrow.outstanding() == TOTAL, "nothing paid");
    }

    /// An account that claimed itself first, or is frozen, is skipped without sinking the batch; the others are paid.
    function test_claimForSkipsAClaimedAndAFrozenAccount() public {
        _setRoot();
        vm.prank(direct);
        escrow.claim(A_DIRECT, TestTree.proof(leaves, 2));
        vm.prank(GUARDIAN);
        escrow.freeze(_key(last));
        uint64 until = escrow.frozenUntil(_key(last));

        address[] memory accounts = new address[](3);
        uint256[] memory amounts = new uint256[](3);
        bytes32[][] memory proofs = new bytes32[][](3);
        (accounts[0], amounts[0], proofs[0]) = (direct, A_DIRECT, TestTree.proof(leaves, 2));
        (accounts[1], amounts[1], proofs[1]) = (last, A_LAST, TestTree.proof(leaves, 4));
        (accounts[2], amounts[2], proofs[2]) = (other, A_OTHER, TestTree.proof(leaves, 3));
        vm.expectEmit();
        emit ClaimSkipped(direct, 0);
        vm.expectEmit();
        emit ClaimSkipped(last, until);
        vm.expectEmit();
        emit ClaimEvent(GUARDIAN, other, A_OTHER);
        vm.prank(GUARDIAN);
        uint256 paid = escrow.claimFor(accounts, amounts, proofs);

        require(paid == A_OTHER, "only the third is paid");
        require(token.balanceOf(direct) == A_DIRECT && token.balanceOf(last) == 0, "skipped ones unchanged");
        require(escrow.outstanding() == TOTAL - A_DIRECT - A_OTHER, "outstanding");
        require(escrow.claimable(_key(last), A_LAST, TestTree.proof(leaves, 4)) == A_LAST, "the frozen key keeps its leaf");

        vm.warp(until);
        vm.prank(GUARDIAN);
        escrow.claimFor(accounts, amounts, proofs);
        require(token.balanceOf(last) == A_LAST, "paid once the freeze ends");

        // all three have now claimed, one of them after a freeze that is over: none is reported as frozen
        vm.expectEmit();
        emit ClaimSkipped(direct, 0);
        vm.expectEmit();
        emit ClaimSkipped(last, 0);
        vm.expectEmit();
        emit ClaimSkipped(other, 0);
        vm.prank(GUARDIAN);
        require(escrow.claimFor(accounts, amounts, proofs) == 0, "nothing paid twice");
        require(token.balanceOf(last) == A_LAST && token.balanceOf(other) == A_OTHER, "balances unchanged");
    }

    /// A corrected key is paid its override's amount, without a proof.
    function test_claimForPaysACorrectionWithoutAProof() public {
        _setRoot();
        vm.prank(ADMIN);
        escrow.setEntitlement(_key(other), A_OTHER, A_OTHER + 1 ether, A_OTHER, TestTree.proof(leaves, 3));
        uint256 before = escrow.outstanding();
        address[] memory accounts = new address[](2);
        (accounts[0], accounts[1]) = (other, other); // listed twice: paid once
        vm.expectEmit();
        emit ClaimEvent(GUARDIAN, other, A_OTHER + 1 ether);
        vm.expectEmit();
        emit ClaimSkipped(other, 0);
        vm.prank(GUARDIAN);
        uint256 paid = escrow.claimFor(accounts, new uint256[](2), new bytes32[][](2));
        require(paid == A_OTHER + 1 ether && token.balanceOf(other) == A_OTHER + 1 ether, "the corrected amount, once");
        (uint256 left, bool set) = escrow.overrideOf(_key(other));
        require(left == 0 && set, "the correction is used up");
        require(escrow.outstanding() == before - A_OTHER - 1 ether, "outstanding");

        vm.prank(GUARDIAN);
        require(escrow.claimFor(accounts, new uint256[](2), new bytes32[][](2)) == 0, "nothing paid twice");
        require(token.balanceOf(other) == A_OTHER + 1 ether, "balance unchanged");
    }

    /// The guardian's input errors revert the whole call: a leaf that is not in the list, arrays of different
    /// lengths, the zero address, and any claim before the root.
    function test_claimForRevertsOnABadLeafMismatchedArraysOrNoRoot() public {
        (address[] memory accounts, uint256[] memory amounts, bytes32[][] memory proofs) = _batch2(2, 3);
        vm.prank(GUARDIAN);
        vm.expectRevert(L1Escrow.RootNotSet.selector);
        escrow.claimFor(accounts, amounts, proofs);

        _setRoot();
        amounts[1] = A_OTHER + 1;
        vm.prank(GUARDIAN);
        vm.expectRevert(L1Escrow.InvalidMerkleProof.selector);
        escrow.claimFor(accounts, amounts, proofs);
        amounts[1] = A_OTHER;
        accounts[1] = last; // the proof is other's
        vm.prank(GUARDIAN);
        vm.expectRevert(L1Escrow.InvalidMerkleProof.selector);
        escrow.claimFor(accounts, amounts, proofs);

        vm.prank(GUARDIAN);
        vm.expectRevert(L1Escrow.LengthMismatch.selector);
        escrow.claimFor(accounts, new uint256[](1), proofs);
        vm.prank(GUARDIAN);
        vm.expectRevert(L1Escrow.LengthMismatch.selector);
        escrow.claimFor(accounts, amounts, new bytes32[][](1));

        accounts[1] = address(0);
        vm.prank(GUARDIAN);
        vm.expectRevert(L1Escrow.ZeroAddress.selector);
        escrow.claimFor(accounts, amounts, proofs);
        require(escrow.outstanding() == TOTAL && token.balanceOf(direct) == 0, "nothing paid");
    }

    /// The upgrade of a running VERSION 1 escrow, as deployed: its state stays, and the guardian can then claim
    /// for its accounts.
    function test_upgradeFromVersionOneAddsClaimFor() public {
        L1EscrowV1 v1 = _deployV1();
        ZilToken t = ZilToken(address(v1.TOKEN()));
        vm.prank(ADMIN);
        v1.setRoot(TestTree.root(leaves), TOTAL);
        vm.prank(direct);
        v1.claim(A_DIRECT, TestTree.proof(leaves, 2));
        require(v1.VERSION() == 1, "VERSION 1");

        L1Escrow next = new L1Escrow(IERC20(address(t)), WINDOW, FREEZE);
        vm.prank(ADMIN);
        v1.upgradeToAndCall(address(next), "");
        L1Escrow v2 = L1Escrow(address(v1));
        require(v2.VERSION() == 2, "VERSION 2");
        require(v2.root() == TestTree.root(leaves) && v2.outstanding() == TOTAL - A_DIRECT, "state kept");

        (address[] memory accounts, uint256[] memory amounts, bytes32[][] memory proofs) = _batch2(2, 3);
        vm.prank(GUARDIAN);
        uint256 paid = v2.claimFor(accounts, amounts, proofs);
        require(paid == A_OTHER, "the claimed account is skipped, the other paid");
        require(t.balanceOf(other) == A_OTHER && t.balanceOf(direct) == A_DIRECT, "balances");
    }

    /// Two accounts of the test list, by their leaf indexes, with their amounts and proofs.
    function _batch2(uint256 i, uint256 j)
        private
        view
        returns (address[] memory accounts, uint256[] memory amounts, bytes32[][] memory proofs)
    {
        address[5] memory byIndex = [account, SOURCE, direct, other, last];
        uint256[5] memory amountByIndex = [A_ACCOUNT, A_SOURCE, A_DIRECT, A_OTHER, A_LAST];
        accounts = new address[](2);
        amounts = new uint256[](2);
        proofs = new bytes32[][](2);
        (accounts[0], amounts[0], proofs[0]) = (byIndex[i], amountByIndex[i], TestTree.proof(leaves, i));
        (accounts[1], amounts[1], proofs[1]) = (byIndex[j], amountByIndex[j], TestTree.proof(leaves, j));
    }

    /// Deploys VERSION 1, as on mainnet, like _deploy.
    function _deployV1() private returns (L1EscrowV1) {
        uint64 nonce = vm.getNonce(address(this));
        address predictedToken = _create(address(this), nonce + 2);
        L1EscrowV1 implementation = new L1EscrowV1(IERC20(predictedToken), WINDOW, FREEZE);
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(implementation),
            abi.encodeCall(L1EscrowV1.initialize, (ADMIN, GUARDIAN))
        );
        ZilToken t = new ZilToken(address(proxy));
        require(address(t) == predictedToken, "token address prediction");
        return L1EscrowV1(address(proxy));
    }

    // --- unallocated ---

    function test_sweepUnallocatedNeverTouchesWhatIsOwed() public {
        _setRoot();
        uint256 free = escrow.unallocated();

        vm.prank(STRANGER);
        vm.expectRevert(_notAdmin(STRANGER));
        escrow.sweepUnallocated(STRANGER, 1);

        vm.prank(ADMIN);
        vm.expectRevert(L1Escrow.ZeroAddress.selector);
        escrow.sweepUnallocated(address(0), 1);

        vm.prank(ADMIN);
        vm.expectRevert(abi.encodeWithSelector(L1Escrow.ExceedsCap.selector, free));
        escrow.sweepUnallocated(ADMIN, free + 1);

        vm.prank(ADMIN);
        escrow.sweepUnallocated(ADMIN, free);
        require(token.balanceOf(ADMIN) == free, "swept");
        require(token.balanceOf(address(escrow)) == TOTAL, "what is owed stays");

        vm.prank(direct);
        escrow.claim(A_DIRECT, TestTree.proof(leaves, 2));
        require(token.balanceOf(direct) == A_DIRECT, "claims still paid");
    }

    // --- the tree zil-snapshot builds ---

    /// snapshot/src/merkle.rs writes test/fixtures/merkle.json and checks it in its own tests: the escrow must accept
    /// the proofs of the two-level sharded tree, including the 12 hashes above the shard and zero (empty) shard roots,
    /// of every length a proof can have: 12 hashes (a leaf alone in its shard) to 21 (9 within a shard of 257 to 512
    /// leaves), including leaves that moved up a level without a sibling.
    function test_acceptsTheProofsOfTheSnapshotTool() public {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/merkle.json"));
        L1Escrow e = _deploy();
        vm.prank(ADMIN);
        e.setRoot(vm.parseJsonBytes32(json, ".root"), vm.parseUint(vm.parseJsonString(json, ".total")));

        uint256 lengths; // bit n: a proof of n hashes was accepted
        for (uint256 i; vm.keyExistsJson(json, string.concat(".entries[", vm.toString(i), "]")); ++i) {
            string memory at = string.concat(".entries[", vm.toString(i), "]");
            bytes32 key = vm.parseJsonBytes32(json, string.concat(at, ".key"));
            uint256 amount = vm.parseUint(vm.parseJsonString(json, string.concat(at, ".amount")));
            bytes32[] memory proof = vm.parseJsonBytes32Array(json, string.concat(at, ".proof"));
            require(e.claimable(key, amount, proof) == amount, "fixture proof rejected");
            require(e.claimable(key, amount + 1, proof) == 0, "fixture proof accepted for a wrong amount");
            lengths |= 1 << proof.length;
        }
        require(lengths == ((1 << 22) - 1) ^ ((1 << 12) - 1), "the fixture's proofs do not have every length from 12 to 21");

        // a claim with a fixture proof: the third entry is an address the test can act as
        address claimer = vm.parseJsonAddress(json, ".entries[2].account");
        uint256 claimed = vm.parseUint(vm.parseJsonString(json, ".entries[2].amount"));
        vm.prank(claimer);
        e.claim(claimed, vm.parseJsonBytes32Array(json, ".entries[2].proof"));
        require(IERC20(address(e.TOKEN())).balanceOf(claimer) == claimed, "fixture claim paid");
    }

    // --- helpers ---

    function _claimZk(L1Escrow target, uint256 leafAmount, bytes32[] memory proof) private {
        _claimZk(target, _zkFixture(), leafAmount, proof);
    }

    function _claimZk(L1Escrow target, bytes memory fixture, uint256 leafAmount, bytes32[] memory proof) private {
        (
            uint256[2] memory pA,
            uint256[2][2] memory pB,
            uint256[2] memory pC,
            uint256[4] memory pubSignals
        ) = abi.decode(fixture, (uint256[2], uint256[2][2], uint256[2], uint256[4]));
        target.claim(pA, pB, pC, pubSignals, leafAmount, proof);
    }

    /// A ZK claim sent by whoever calls this (vm.prank), so the escrow sees that account as the sender.
    function claimZk(bytes memory fixture, uint256 leafAmount, bytes32[] memory proof) external {
        _claimZk(escrow, fixture, leafAmount, proof);
    }

    /// A fixture proof's public inputs: [oldAddress, newAddress, domain, isHardened].
    function _signals(bytes memory fixture) private pure returns (uint256[4] memory pubSignals) {
        (,,, pubSignals) = abi.decode(fixture, (uint256[2], uint256[2][2], uint256[2], uint256[4]));
    }

    function _signClaim(address signer, uint64 deadline) private returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ACCOUNT_PRIVATE_KEY, escrow.claimDigest(signer, deadline));
        return abi.encodePacked(r, s, v);
    }

    // constants, not calls to the escrow, which would consume a pending vm.prank
    function _notAdmin(address a) private pure returns (bytes memory) {
        return abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, a, bytes32(0));
    }

    function _notGuardian(address a) private pure returns (bytes memory) {
        return abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, a, keccak256("GUARDIAN_ROLE")
        );
    }

    function _key(address a) private pure returns (bytes32) {
        return keccak256(abi.encodePacked(a));
    }

    function _create(address deployer, uint256 nonce) private pure returns (address) {
        require(nonce < 0x80 && nonce > 0, "nonce out of the test's range");
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xd6), bytes1(0x94), deployer, uint8(nonce))))));
    }

    /// A proof of the ZKP app (SOURCE -> DESTINATION, domain 1), its claim calldata without the selector.
    function _zkFixture() private pure returns (bytes memory) {
        return
            hex"061978267854fd5325cb049d3350a89407fa6eb3b0f085f4d02eaff69e9432752ea37e7f6c9482b4c5d9f9f418877a91317373d9463343c8977dfefaea0525322c6a1707bdecb736eb42c417530cee7ffe99031af3ada3062a0fca20edd978d00b7ab28a16ee975230713060c73cbc711f97ad1686aba61b6f87f8b6ff03286905dd0df2d25ebfa71f94ef4278321f7af496a436ea6328a691737611a48f2e532711b32a702e67a9eb2a98680c79eba9d14bfc221a857b0e7baf8f3a7b969b58076fb6417e498e78c376a1e9cbe21a81a26fbd021edfc067939c31ac35f15a9d2ed3f7980b5855b81d716b2619362796dcf589ef0830a6799429aa4dd6a2f4790000000000000000000000006d71564d78b96419c5322b6bc4079d09f1b6cbdd00000000000000000000000038467f10a56226e8147bd5c8977cefc61a027b0700000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000000";
    }

    /// A proof of the ZKP app made for Zilliqa 2 (domain 32769), its claim calldata without the selector.
    function _zq2Fixture() private pure returns (bytes memory) {
        return
            hex"1e8b379dcd92526ee5767559eb18f482301b6a452181580444666c4f203cae582751a05cd8a7b18e32de7f7966e87e22bd05f8d10ad3a57205a3516a6141aaea183bec4c43763668c7b0534ab3e41a2b05f0bc2edf34bcdb267b76f41ee254050c03797d6dbb4b2a62c985010e0509d7b13032d956092cc5ec068e2a682ad4f112028efa8be2e1537a79ea1de92e1abdb0e44a0c61804b4a296f2e4852eba046086bea21af1019b8952ba49f3d7fdef859266a91fab11d750b72c6e8e79252671d22394c2d7511eb60ff7f58f73665278d971f093fa847ee09a5a4af5a01e4ab131e567bc398131d10f912f1fd12561ea8ed8dd14854ebbba58b05119e8800d20000000000000000000000004d69cbf7cda2e4e47513afe79a19f4dd3949fa1300000000000000000000000038467f10a56226e8147bd5c8977cefc61a027b0700000000000000000000000000000000000000000000000000000000000080010000000000000000000000000000000000000000000000000000000000000001";
    }

    /// A second proof of the ZKP app for the same account (SOURCE -> DESTINATION2, domain 1), made like the first.
    function _zkFixture2() private pure returns (bytes memory) {
        return
            hex"2e4800a3d726cf7a9e559460f0f4c38321d5639c897cd2905939377ed71998750c3bc6a623578998c383c4ac8c7c9cef8b5506b8f914d6c923696b3610e56775237c72c85d495c32fe970d4999731174d0674cdbac97fcbb6893edae64576e5707c1bcae4f8a396f65b5058709269e80bc99c2426d01c98354a19659c413678a243cb49d40747c996dbf861c81b32030c235d0d0e0a89f6a8b305fb233cb6b8a094abf9c4062b9e3f7d52f56195236b0ff5c2486e261e6194f0e37117ebf98b219614ced0ab9a82129ac198d9f11cb1223addbbbc599e0afd871c189c8737b6f114df36d106368e46c182b5e0e37f244ac6dad388907f1ca8dc09f23b19a6fa70000000000000000000000006d71564d78b96419c5322b6bc4079d09f1b6cbdd00000000000000000000000073866fdd138728d9999183704b0eb0306d9111c600000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000000";
    }
}
