// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {AccessControlDefaultAdminRulesUpgradeable} from
    "@openzeppelin/contracts-upgradeable/access/extensions/AccessControlDefaultAdminRulesUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {EIP712Upgradeable} from "@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol";
import {Groth16Verifier} from "./verifier.sol";

/// @notice Ethereum escrow of the migrated ZIL, an ERC-20 (ZilToken). The migration list is committed by a Merkle root
///         that this implementation sets once (`setRoot` reverts with RootAlreadySet), though an upgrade could
///         change that. A leaf is `(keccak256(account), amount)`; a claim proves its leaf and is
///         released by a ZKP-app proof (pays the proof's destination), an EIP-712 signature (pays the account), or the
///         account itself (`claim`). Nothing is deducted from a payout: whoever submits a claim pays its gas.
///
///         A guardian can also claim for EVM accounts whose holders asked for it, e.g. exchanges (`claimFor`): it
///         pays each account to its own address, so the guardian chooses when, never to whom. Only for an address
///         whose holder uses the same key on Ethereum: the 0x… form of a legacy (zil1…) account has no Ethereum key,
///         and ZIL paid to it would be lost.
///
///         An amount means "still unclaimed". A key's override replaces its leaf: governance writes
///         one to correct an entitlement (`setEntitlement`), and a claim writes one with amount 0, so the same
///         mapping records both corrections and claims. A key with an override needs no Merkle proof.
///
///         A ZKP-app proof is paid once: the escrow records the public inputs of every proof it pays and refuses
///         them from then on. A paid proof is public, and a correction can give its account a new amount; without
///         the record anyone could resend the proof and have that amount paid to its old destination. The holder
///         claims it with a new proof, for another destination.
///
///         The escrow tracks one total, `outstanding`: the sum of all entitlements not yet claimed. Everything else it
///         holds is unallocated (`balance - outstanding`); the admin can release it (`sweepUnallocated`), but neither
///         that nor a correction can take the escrow below what is still owed.
///
///         Access is role-based: DEFAULT_ADMIN_ROLE, held by one account (the admin), governs (the root, corrections,
///         sweeps, upgrades, unpausing, and granting and revoking GUARDIAN_ROLE); GUARDIAN_ROLE pauses, freezes and claims
///         for EVM accounts (`claimFor`). In an emergency a
///         guardian pauses the claims at once (`pause`); only the admin, through the timelock's delay, unpauses them.
///         Governance (the root, corrections, sweeps, upgrades) is not paused. A guardian can also stop the claims
///         of a single key (`freeze`) for FREEZE_WINDOW, long enough for a correction of that key to pass the
///         timelock's delay: a reduction scheduled in public could otherwise be outrun by a claim.
/// @dev UUPS proxy (ERC-1967), administered by a TimelockController (DEFAULT_ADMIN_ROLE) whose proposer, executor and
///      canceller is a Safe; the Safe holds GUARDIAN_ROLE. OpenZeppelin's default admin rules keep DEFAULT_ADMIN_ROLE
///      with a single account and move it in two steps: the admin begins a transfer (`beginDefaultAdminTransfer`),
///      and the new admin accepts it (`acceptDefaultAdminTransfer`) once the admin delay has passed; `grantRole` and
///      `revokeRole` cannot move it. Renouncing it takes the same two steps, a transfer to address(0) and then
///      `renounceRole`; without an admin nobody could set the root, correct, sweep, upgrade or unpause again. The
///      token is an immutable of the implementation. Leaves use OpenZeppelin's
///      standard double hash, keccak256(bytes.concat(keccak256(abi.encode(key, amount)))), and proofs its sorted-pair hashing. CLAIM_WINDOW
///      is an immutable, part of the implementation's code, not of the proxy's storage.
contract L1Escrow is
    Initializable,
    UUPSUpgradeable,
    AccessControlDefaultAdminRulesUpgradeable,
    PausableUpgradeable,
    EIP712Upgradeable,
    Groth16Verifier
{
    using SafeERC20 for IERC20;

    uint64 public constant VERSION = 2;

    /// @notice Pauses the claims, and freezes a key's, without the timelock's delay; claims for EVM accounts
    ///         (`claimFor`).
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    /// @notice The migrated ZIL.
    IERC20 public immutable TOKEN;

    /// @notice The `domain` public input a ZKP-app proof must carry: this chain's ID, so a proof made for another chain,
    ///         such as one already used on Zilliqa 2, is refused here.
    function DOMAIN() public view returns (uint256) {
        return block.chainid;
    }

    /// @notice How far in the future an EIP-712 claim's deadline may lie.
    uint64 public immutable CLAIM_WINDOW;

    /// @notice How long the guardian's freeze stops a key's claims.
    uint64 public immutable FREEZE_WINDOW;

    bytes32 public constant CLAIM_TYPEHASH =
        keccak256("Claim(address account,uint64 deadline)");

    /// @notice A key's state once it no longer follows its leaf: a corrected amount, or 0 after a claim. In the same
    ///         storage slot, until when the guardian's freeze stops the key's claims.
    struct Override {
        uint128 amount; // unclaimed
        bool set; // replaces the leaf (corrected or claimed)
        uint64 frozenUntil; // no claim before this time; not 0: the guardian's freeze is used until the next correction
    }

    /// @custom:storage-location erc7201:zilliqa.l1escrow.storage
    struct L1EscrowStorage {
        bytes32 root;
        uint256 outstanding;
        mapping(bytes32 accountKey => Override) overrides;
        mapping(bytes32 publicInputs => bool) paidProofs; // by keccak256(abi.encode(pubSignals)) of a paid proof
    }

    // keccak256(abi.encode(uint256(keccak256("zilliqa.l1escrow.storage")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 public constant STORAGE_LOCATION =
        0xe229f40135f6004b88a83155c22cca143141c08068ce9dabbfb49dd25e7ce800;

    // Four ways to claim, recorded with three events: the ZK claim's (sender, from, to); the EIP-712 claim's and
    // the guardian's claimFor's (sender, from), told apart by the sender, which for claimFor is the guardian; the direct
    // claim's (sender)
    event ClaimEvent(
        address indexed sender,
        address indexed from,
        address indexed to,
        uint256 amount
    );
    event ClaimEvent(
        address indexed sender,
        address indexed from,
        uint256 amount
    );
    event ClaimEvent(address indexed sender, uint256 amount);
    event RootSet(address sender, bytes32 root, uint256 total);
    event SweepEvent(
        address indexed sender,
        address indexed to,
        uint256 amount
    );
    event Frozen(bytes32 indexed accountKey, uint64 until);
    /// @notice A guardian's `claimFor` passed over an account: it is frozen until `frozenUntil`, or, with
    ///         `frozenUntil` 0, it has nothing to claim (claimed, or corrected to 0).
    event ClaimSkipped(address indexed account, uint64 frozenUntil);
    event EntitlementConfigured(
        address sender,
        uint256 current,
        uint256 amount,
        bytes32 indexed accountKey
    );

    error InvalidDomain(uint256 domain);
    error ZeroAddress();
    error InvalidZkProof();
    error SignatureExpired();
    error InvalidSignature();
    error InvalidDeadline();
    error NothingToClaim();
    error ProofAlreadyPaid();
    error RootNotSet();
    error RootAlreadySet();
    error InvalidRoot();
    error InvalidMerkleProof();
    error AmountTooLarge();
    error ExceedsCap(uint256 unallocated);
    error BalanceChanged(uint256 current);
    error KeyFrozen(uint64 until);
    error FreezeUsed();
    error LengthMismatch();

    /// @param token The migrated ZIL (ZilToken), whose whole supply is minted to the proxy.
    /// @param claimWindow How far in the future an EIP-712 claim's deadline may lie, in seconds (e.g. 7 days), so a
    ///        signed claim outlives the relayer's queue while gas is above its ceiling.
    /// @param freezeWindow How long the guardian's freeze stops a key's claims, in seconds: longer than the timelock's
    ///        delay, so that a correction of the key can be scheduled and executed before the freeze ends.
    /// @custom:oz-upgrades-unsafe-allow constructor state-variable-immutable
    constructor(
        IERC20 token,
        uint64 claimWindow,
        uint64 freezeWindow
    ) {
        require(address(token) != address(0), ZeroAddress());
        TOKEN = token;
        CLAIM_WINDOW = claimWindow;
        FREEZE_WINDOW = freezeWindow;
        _disableInitializers();
    }

    /// @param admin_ The holder of DEFAULT_ADMIN_ROLE (the timelock). Its admin delay starts at 0: every transfer it
    ///        begins already waits for the timelock's delay; `changeDefaultAdminDelay` can raise it.
    /// @param guardian_ The holder of GUARDIAN_ROLE (the Safe), who can pause the claims and freeze a key without the
    ///        timelock's delay, and claim for EVM accounts (`claimFor`).
    function initialize(address admin_, address guardian_) external initializer {
        require(admin_ != address(0) && guardian_ != address(0), ZeroAddress());
        __AccessControlDefaultAdminRules_init(0, admin_);
        __Pausable_init();
        __EIP712_init("L1Escrow", "1");
        _grantRole(GUARDIAN_ROLE, guardian_);
    }

    function _s() private pure returns (L1EscrowStorage storage $) {
        assembly {
            $.slot := STORAGE_LOCATION
        }
    }

    /// @dev Only the admin can upgrade the implementation.
    function _authorizeUpgrade(address) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}

    // --- views ---

    /// @notice The Merkle root of the migration list; 0 until it is set.
    function root() external view returns (bytes32) {
        return _s().root;
    }

    /// @notice Sum of all entitlements not yet claimed: what the escrow still owes.
    function outstanding() external view returns (uint256) {
        return _s().outstanding;
    }

    /// @notice ZIL the escrow holds beyond what it still owes.
    function unallocated() public view returns (uint256) {
        uint256 owed = _s().outstanding;
        uint256 balance = TOKEN.balanceOf(address(this));
        return balance > owed ? balance - owed : 0;
    }

    /// @notice Until when the claims of a key are frozen; 0 or a time that has passed: they are not.
    function frozenUntil(bytes32 accountKey) external view returns (uint64) {
        return _s().overrides[accountKey].frozenUntil;
    }

    /// @notice A key's override: its unclaimed amount, and whether it replaces the leaf.
    function overrideOf(
        bytes32 accountKey
    ) external view returns (uint256 amount, bool set) {
        Override storage o = _s().overrides[accountKey];
        return (o.amount, o.set);
    }

    /// @notice What a key can claim now: its override's amount if it has one, otherwise `leafAmount` if the proof
    ///         shows that leaf, otherwise 0. A pause or a freeze of the key (`frozenUntil`) does not change it.
    function claimable(
        bytes32 accountKey,
        uint256 leafAmount,
        bytes32[] calldata proof
    ) external view returns (uint256) {
        Override storage o = _s().overrides[accountKey];
        if (o.set) return o.amount;
        return _isLeaf(accountKey, leafAmount, proof) ? leafAmount : 0;
    }

    /// @notice Whether a ZKP-app proof with these public inputs has been paid: the escrow refuses another claim with
    ///         them. `pubSignals` as in the ZK `claim`: [oldAddress, newAddress, domain, isHardened].
    function proofPaid(uint256[4] calldata pubSignals) external view returns (bool) {
        return _s().paidProofs[keccak256(abi.encode(pubSignals))];
    }

    /// @notice The EIP-712 digest an account signs to claim.
    function claimDigest(
        address account,
        uint64 deadline
    ) public view returns (bytes32) {
        return
            _hashTypedDataV4(
                keccak256(abi.encode(CLAIM_TYPEHASH, account, deadline))
            );
    }

    /// @notice The leaf of a key and amount, as the migration list's Merkle tree hashes it.
    function leaf(
        bytes32 accountKey,
        uint256 amount
    ) public pure returns (bytes32) {
        return
            keccak256(bytes.concat(keccak256(abi.encode(accountKey, amount))));
    }

    // --- governance ---

    /// @notice Stops all claims at once, without the timelock's delay. Only a guardian.
    function pause() external onlyRole(GUARDIAN_ROLE) {
        _pause();
    }

    /// @notice Resumes the claims. Only the admin, so it waits for the timelock's delay.
    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    /// @notice Stops the claims of one key at once, for FREEZE_WINDOW, so that a correction of the key can wait for the
    ///         timelock's delay without the key claiming first; every other key keeps claiming. Only a guardian,
    ///         and once per key: the freeze ends by itself, and only a correction of the key (`setEntitlement`) ends
    ///         it earlier or allows another.
    function freeze(bytes32 accountKey) external onlyRole(GUARDIAN_ROLE) {
        Override storage o = _s().overrides[accountKey];
        require(o.frozenUntil == 0, FreezeUsed());
        uint64 until = uint64(block.timestamp) + FREEZE_WINDOW;
        o.frozenUntil = until;
        emit Frozen(accountKey, until);
    }

    /// @notice Commits the migration list. Once only: corrections go through `setEntitlement`, so no published
    ///         proof ever goes stale. `total` is the list's sum; the escrow must hold at least that much.
    function setRoot(bytes32 root_, uint256 total) external onlyRole(DEFAULT_ADMIN_ROLE) {
        L1EscrowStorage storage $ = _s();
        require($.root == bytes32(0), RootAlreadySet());
        require(root_ != bytes32(0), InvalidRoot());
        uint256 free = unallocated();
        require(total <= free, ExceedsCap(free));
        $.root = root_;
        $.outstanding += total;
        emit RootSet(msg.sender, root_, total);
    }

    /// @notice Releases ZIL from the unallocated part. Never touches what is owed.
    function sweepUnallocated(address to, uint256 amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(to != address(0), ZeroAddress());
        uint256 free = unallocated();
        require(amount <= free, ExceedsCap(free));
        TOKEN.safeTransfer(to, amount);
        emit SweepEvent(msg.sender, to, amount);
    }

    /// @notice Corrects an account's entitlement: raises or lowers it, or sets one for an account that has none
    ///         (not in the list, or already claimed). Its current unclaimed amount is the override's if the key has
    ///         one; otherwise `leafAmount`, proven by `proof`, for a key in the list; otherwise 0 (pass leafAmount 0
    ///         and no proof). `expected` must equal it, so a claim that lands first makes the correction revert
    ///         instead of paying twice. An increase must be covered by the unallocated part; a reduction returns
    ///         the difference to it. A correction ends the key's freeze and lets a guardian freeze the key again.
    ///         A legacy account that has claimed is paid a correction only on a new proof, for another destination:
    ///         the proof it claimed with is not paid again (`proofPaid`).
    /// @dev A key that has a leaf but is corrected as if it had none keeps its leaf amount in `outstanding`, which
    ///      then overstates what is owed: the safe direction.
    function setEntitlement(
        bytes32 accountKey,
        uint256 expected,
        uint256 amount,
        uint256 leafAmount,
        bytes32[] calldata proof
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        L1EscrowStorage storage $ = _s();
        require($.root != bytes32(0), RootNotSet());
        require(amount <= type(uint128).max, AmountTooLarge());
        Override storage o = $.overrides[accountKey];
        uint256 current;
        if (o.set) {
            current = o.amount;
        } else if (leafAmount != 0) {
            require(
                _isLeaf(accountKey, leafAmount, proof),
                InvalidMerkleProof()
            );
            current = leafAmount;
        }
        require(current == expected, BalanceChanged(current));
        if (amount > current) {
            uint256 free = unallocated();
            require(amount - current <= free, ExceedsCap(free));
        }
        $.outstanding = $.outstanding - current + amount;
        o.amount = uint128(amount);
        o.set = true;
        o.frozenUntil = 0;
        emit EntitlementConfigured(msg.sender, current, amount, accountKey);
    }

    // --- claims ---

    /// @notice Pays the destination committed by a valid legacy-account proof. A proof is paid once: a claim with
    ///         public inputs that have been paid reverts with ProofAlreadyPaid, whatever the proof's bytes.
    /// @param pubSignals [oldAddress, newAddress, domain, isHardened]
    /// @param leafAmount, proof The account's leaf; ignored (pass 0 and no proof) if the key has an override.
    function claim(
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC,
        uint256[4] calldata pubSignals,
        uint256 leafAmount,
        bytes32[] calldata proof
    ) external whenNotPaused {
        (address account, address recipient) = _verifyZkClaim(
            pA,
            pB,
            pC,
            pubSignals
        );
        _recordPaidProof(pubSignals);
        uint256 amount = _payout(account, recipient, leafAmount, proof);
        emit ClaimEvent(msg.sender, account, recipient, amount);
    }

    /// @notice Pays an EVM account after verifying its EIP-712 signature.
    function claim(
        address account,
        uint64 deadline,
        bytes calldata signature,
        uint256 leafAmount,
        bytes32[] calldata proof
    ) external whenNotPaused {
        _verifySignedClaim(account, deadline, signature);
        uint256 amount = _payout(account, account, leafAmount, proof);
        emit ClaimEvent(msg.sender, account, amount);
    }

    /// @notice Pays the caller's entitlement directly.
    function claim(uint256 leafAmount, bytes32[] calldata proof) external whenNotPaused {
        uint256 amount = _payout(msg.sender, msg.sender, leafAmount, proof);
        emit ClaimEvent(msg.sender, amount);
    }

    /// @notice A guardian claims for EVM accounts, each paid to its own address, as if it had claimed directly
    ///         (`claim(leafAmount, proof)`): for holders who asked for it, e.g. exchanges. `leafAmounts[i]` and
    ///         `proofs[i]` are the leaf of `accounts[i]`, ignored (pass 0 and no proof) if its key has an override.
    ///         An account that has nothing to claim, or is frozen, is skipped (`ClaimSkipped`), so a holder's own
    ///         claim landing first does not sink the batch; a leaf that is not in the list reverts the whole call.
    ///         Only for an address whose holder uses the same key on Ethereum: the escrow cannot tell a legacy
    ///         (zil1…) account's address from an EVM account's, and ZIL paid to the former would be lost.
    /// @return paid The ZIL paid in all.
    function claimFor(
        address[] calldata accounts,
        uint256[] calldata leafAmounts,
        bytes32[][] calldata proofs
    ) external onlyRole(GUARDIAN_ROLE) whenNotPaused returns (uint256 paid) {
        require(
            accounts.length == leafAmounts.length && accounts.length == proofs.length,
            LengthMismatch()
        );
        L1EscrowStorage storage $ = _s();
        for (uint256 i; i < accounts.length; ++i) {
            address account = accounts[i];
            require(account != address(0), ZeroAddress());
            bytes32 key = _key(account);
            Override storage o = $.overrides[key];
            uint64 until = o.frozenUntil;
            uint256 amount;
            if (block.timestamp < until) {
                emit ClaimSkipped(account, until);
                continue;
            }
            if (o.set) {
                amount = o.amount;
            } else {
                require($.root != bytes32(0), RootNotSet());
                require(_isLeaf(key, leafAmounts[i], proofs[i]), InvalidMerkleProof());
                amount = leafAmounts[i];
                o.set = true;
            }
            if (amount == 0) {
                emit ClaimSkipped(account, 0); // not frozen: any freeze it had is over
                continue;
            }
            o.amount = 0;
            $.outstanding -= amount;
            paid += amount;
            TOKEN.safeTransfer(account, amount);
            emit ClaimEvent(msg.sender, account, amount);
        }
    }

    /// @dev Checks a ZKP-app proof and returns the legacy account it proves and the destination it commits to.
    /// @param pubSignals [oldAddress, newAddress, domain, isHardened]
    function _verifyZkClaim(
        uint256[2] calldata pA,
        uint256[2][2] calldata pB,
        uint256[2] calldata pC,
        uint256[4] calldata pubSignals
    ) private view returns (address account, address recipient) {
        require(pubSignals[2] == DOMAIN(), InvalidDomain(pubSignals[2]));
        account = address(uint160(pubSignals[0]));
        recipient = address(uint160(pubSignals[1]));
        require(
            account != address(0) && recipient != address(0),
            ZeroAddress()
        );
        require(verifyProof(pA, pB, pC, pubSignals), InvalidZkProof());
    }

    /// @dev Records a verified proof as paid, and reverts if it has been paid before. The record is by the proof's
    ///      public inputs: other proof bytes verify for the same inputs, e.g. (-A, -B, C). A claim that reverts
    ///      after this records nothing.
    function _recordPaidProof(uint256[4] calldata pubSignals) private {
        L1EscrowStorage storage $ = _s();
        bytes32 publicInputs = keccak256(abi.encode(pubSignals));
        require(!$.paidProofs[publicInputs], ProofAlreadyPaid());
        $.paidProofs[publicInputs] = true;
    }

    /// @dev Checks that `account` signed a claim whose deadline has not passed and lies within CLAIM_WINDOW.
    function _verifySignedClaim(
        address account,
        uint64 deadline,
        bytes calldata signature
    ) private view {
        // no zero-address check: ECDSA.recover never returns address(0), it reverts on an invalid signature
        require(block.timestamp <= deadline, SignatureExpired());
        require(deadline <= block.timestamp + CLAIM_WINDOW, InvalidDeadline());
        require(
            ECDSA.recover(claimDigest(account, deadline), signature) == account,
            InvalidSignature()
        );
    }

    /// @dev The migration list's key of an account: keccak256(address), the Zilliqa 2 state-trie key.
    function _key(address account) private pure returns (bytes32) {
        return keccak256(abi.encodePacked(account));
    }

    function _isLeaf(
        bytes32 accountKey,
        uint256 amount,
        bytes32[] calldata proof
    ) private view returns (bool) {
        bytes32 root_ = _s().root;
        return
            root_ != bytes32(0) &&
            MerkleProof.verifyCalldata(proof, root_, leaf(accountKey, amount));
    }

    function _payout(
        address account,
        address recipient,
        uint256 leafAmount,
        bytes32[] calldata proof
    ) private returns (uint256 amount) {
        L1EscrowStorage storage $ = _s();
        bytes32 key = _key(account);
        Override storage o = $.overrides[key];
        uint64 until = o.frozenUntil;
        require(block.timestamp >= until, KeyFrozen(until));
        if (o.set) {
            amount = o.amount;
        } else {
            require($.root != bytes32(0), RootNotSet());
            require(_isLeaf(key, leafAmount, proof), InvalidMerkleProof());
            amount = leafAmount;
            o.set = true;
        }
        require(amount != 0, NothingToClaim());
        o.amount = 0;
        $.outstanding -= amount;
        TOKEN.safeTransfer(recipient, amount);
    }
}
