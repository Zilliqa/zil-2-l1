// SPDX-License-Identifier: MIT OR Apache-2.0
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice ZIL on Ethereum: a fixed supply of 21bn ZIL with 18 decimals, all minted to the escrow (L1Escrow) at
///         deployment. No owner, no mint and no pause.
contract ZilToken is ERC20 {
    uint256 public constant SUPPLY = 21_000_000_000 ether;

    error ZeroAddress();

    /// @param escrow The L1Escrow proxy, which receives the whole supply.
    constructor(address escrow) ERC20("Zilliqa", "ZIL") {
        require(escrow != address(0), ZeroAddress());
        _mint(escrow, SUPPLY);
    }
}
