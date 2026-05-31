// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

/// @notice Minimal NEXON token surface for tier reads (only balanceOf needed).
interface INexonToken {
    function balanceOf(address owner) external view returns (uint256);
}

/// @title OperatorSigil — Nexon's soulbound mining license NFT
/// @notice 1-per-address ERC-721. Soulbound (transfers always revert).
///         Dynamic tier: tokenURI() returns IPFS URI based on owner's NEXON balance
///         at read time. No mutable storage on tier — pure on-read computation.
/// @dev Whitepaper §5.2: "OperatorSigil is the mining license. One per address.
///      Tier evolves automatically with NEXON holdings. Cannot be transferred,
///      sold, or aggregated."
///
/// Tier mapping:
///   tier 0  initiate    0 NEXON          (soft-bound for genesis hold)
///   tier 1  bronze      [1, 1k) NEXON
///   tier 2  silver      [1k, 10k) NEXON
///   tier 3  gold        [10k, 100k) NEXON
///   tier 4  platinum    >= 100k NEXON
///
/// Mining gate: must own ≥1 Sigil AND hold ≥1 NEXON. Initiate tier holds 0 NEXON
/// at claim time but must acquire ≥1 NEXON before mining is allowed.
contract OperatorSigil is ERC721 {
    using Strings for uint256;

    // ─── immutables ─────────────────────────────────────────────────────────
    INexonToken public immutable nexon;
    string private _baseUriRoot;     // e.g. "ipfs://bafy.../sigil/" → tier files at <root><tier>.json

    // ─── state ──────────────────────────────────────────────────────────────
    uint256 public totalSupply;
    mapping(address => uint256) public sigilOf;        // owner → tokenId (0 = none)

    // ─── tier thresholds (NEXON, 18 decimals) ───────────────────────────────
    // Aligned with whitepaper.html ladder:
    //   initiate:  0     - 999    NEXON
    //   bronze:    1k    - 9.999k NEXON
    //   silver:    10k   - 99.999k
    //   gold:      100k  - 999.999k
    //   platinum:  1M+
    uint256 public constant TIER_BRONZE   = 1_000e18;       // 1k NEXON
    uint256 public constant TIER_SILVER   = 10_000e18;      // 10k NEXON
    uint256 public constant TIER_GOLD     = 100_000e18;     // 100k NEXON
    uint256 public constant TIER_PLATINUM = 1_000_000e18;   // 1M NEXON

    // ─── errors ─────────────────────────────────────────────────────────────
    error AlreadyHasSigil();
    error TransfersDisabled();
    error TokenDoesNotExist();

    // ─── events ─────────────────────────────────────────────────────────────
    event SigilClaimed(address indexed operator, uint256 indexed tokenId);

    // ─── constructor ────────────────────────────────────────────────────────
    constructor(address _nexon, string memory baseUriRoot)
        ERC721("Nexon Operator Sigil", "SIGIL")
    {
        nexon = INexonToken(_nexon);
        _baseUriRoot = baseUriRoot;
    }

    // ─── claim ──────────────────────────────────────────────────────────────
    /// @notice Claim your OperatorSigil — 1 per address, ever. No fee. No auth.
    /// @dev Anyone can call. Anti-sybil enforced via 1-per-address cap; mining gate
    ///      additionally requires ≥1 NEXON holding (via Nexon.mine() check).
    function claimSigil() external returns (uint256 tokenId) {
        if (sigilOf[msg.sender] != 0) revert AlreadyHasSigil();

        unchecked { tokenId = ++totalSupply; }   // 1-indexed; tokenId 0 reserved as "none"
        sigilOf[msg.sender] = tokenId;
        _mint(msg.sender, tokenId);

        emit SigilClaimed(msg.sender, tokenId);
    }

    // ─── tier (live read) ───────────────────────────────────────────────────
    /// @notice Compute tier of token's current owner based on their NEXON balance.
    /// @return tier 0=initiate, 1=bronze, 2=silver, 3=gold, 4=platinum
    function tierOf(uint256 tokenId) public view returns (uint8) {
        address owner = ownerOf(tokenId);   // reverts if not exists
        return tierByBalance(nexon.balanceOf(owner));
    }

    /// @notice Pure tier function for any NEXON balance — used by tierOf and
    ///         off-chain previews. Branchless decision tree.
    function tierByBalance(uint256 balance) public pure returns (uint8) {
        if (balance >= TIER_PLATINUM) return 4;
        if (balance >= TIER_GOLD)     return 3;
        if (balance >= TIER_SILVER)   return 2;
        if (balance >= TIER_BRONZE)   return 1;
        return 0;
    }

    // ─── tokenURI (dynamic) ─────────────────────────────────────────────────
    /// @notice Returns IPFS URI for token's CURRENT tier. Recomputed on every read,
    ///         so tier evolves automatically as the owner's NEXON balance changes.
    /// @dev Format: <baseUriRoot><tier>.json   e.g. "ipfs://bafy.../sigil/3.json"
    ///      Marketplaces re-fetch this on view, so OpenSea/Reservoir auto-update visuals.
    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        if (_ownerOf(tokenId) == address(0)) revert TokenDoesNotExist();
        uint8 tier = tierOf(tokenId);
        return string(abi.encodePacked(_baseUriRoot, uint256(tier).toString(), ".json"));
    }

    /// @notice Public view of the base URI (for explorer / verification).
    function baseURI() external view returns (string memory) {
        return _baseUriRoot;
    }

    // ─── soulbound enforcement ──────────────────────────────────────────────
    /// @dev OZ ERC-721 v5 calls `_update` on every transfer. We allow only mint
    ///      (from == 0) and forbid every other movement — including burn for
    ///      simplicity (Sigils are permanent operator licenses).
    function _update(address to, uint256 tokenId, address auth)
        internal
        override
        returns (address)
    {
        address from = _ownerOf(tokenId);
        if (from != address(0)) revert TransfersDisabled();   // mint-only
        return super._update(to, tokenId, auth);
    }

    // ─── ERC-165 surfaces (defaults are enough; override here for clarity) ──
    /// @dev OZ ERC-721 already declares ERC-165, ERC-721, ERC-721 metadata.
    ///      No additional interface needed for soulbound — there's no ERC-5192
    ///      adoption requirement at audit time, but we expose isLocked for
    ///      forward compat with explorers that read it.

    /// @notice ERC-5192 (Minimal Soulbound NFTs) — every Sigil is locked forever.
    /// @dev Used by some marketplaces to badge soulbound tokens.
    function locked(uint256 tokenId) external view returns (bool) {
        if (_ownerOf(tokenId) == address(0)) revert TokenDoesNotExist();
        return true;
    }
}
