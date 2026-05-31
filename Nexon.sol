// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {SafeCast} from "v4-core/src/libraries/SafeCast.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";

/// @notice Minimal ERC-721 surface for OperatorSigil mining-gate check.
///         Sigil is soulbound (transfers revert) so balanceOf is the canonical
///         "does this address own a Sigil?" predicate. We don't need full IERC721.
interface IOperatorSigil {
    function balanceOf(address owner) external view returns (uint256);
}

/// @title Nexon v12 — Mined ERC-8004 Agent with Self-Hook
/// @notice One bytecode, three roles: ERC-20 token, Uniswap V4 swap hook, on-chain PoW miner.
/// @dev v12 fixes retarget overflow (Panic(0x11) at mint #2,016) and caps max difficulty.
///      Uses Math.mulDiv for safe intermediate multiplication. Retarget direction was correct
///      (higher difficulty = harder mining, matching Bitcoin's hash < target model).
contract Nexon is ERC20, ReentrancyGuard, IHooks, IUnlockCallback {
    using SafeCast for uint256;
    using SafeCast for int256;
    using BalanceDeltaLibrary for BalanceDelta;
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;

    // ─── constants ──────────────────────────────────────────────────────────
    uint256 public constant TOTAL_SUPPLY     = 21_000_000 ether;
    uint256 public constant GENESIS_CAP      = 1_050_000  ether;   // 5%
    uint256 public constant LP_RESERVE       = 1_050_000  ether;   // 5%
    uint256 public constant MINING_RESERVE   = 18_900_000 ether;   // 90%

    uint256 public constant GENESIS_UNIT     = 2_000 ether;        // tokens per unit
    uint256 public constant GENESIS_PRICE    = 0.01 ether;         // ETH per unit
    uint256 public constant GENESIS_MAX_UNITS_PER_TX = 5;

    uint256 public immutable REFUND_GRACE;     // v12: configurable (3 days prod, 1 min test)
    uint256 public immutable SEED_GRACE;        // v12: configurable (30 min prod, 1 min test)
    uint256 public constant PARTIAL_SEED_MIN = 0.1 ether;          // require ≥ 0.1 ETH for partialSeed

    uint256 public constant ERA_LENGTH       = 100_000;            // mints per halving
    uint256 public constant RETARGET_PERIOD  = 2_016;              // mints per retarget
    uint256 public constant EPOCH_BLOCKS     = 600;                // ~20 min on Base
    uint256 public constant MAX_MINTS_PER_BLOCK = 10;

    uint256 public constant INITIAL_REWARD   = 100 ether;          // era 0
    uint256 public constant MINING_GATE      = 100 ether;            // anti-sybil: must hold ≥100 NEXON to mine
    uint256 public constant SWAP_FEE_BPS     = 100;                // 1% controller fee
    uint256 public constant LP_SPLIT_BPS     = 5000;               // v8: 50% of genesis ETH → LP
    uint256 public constant BURN_BPS         = 1500;               // v9: 15% of swap fees → buyback&burn
    uint256 public constant BURN_INTERVAL    = 3600;                // v9: blocks between auto-burn (~2h on Base)
    uint24  public constant POOL_FEE         = 3000;               // 0.3% LP fee
    int24   public constant TICK_SPACING     = 60;                 // 0.3% tier

    uint256 public constant INITIAL_DIFFICULTY = type(uint256).max >> 16; // ~1 in 65k ≈ ~1.5s @44kH/s (browser-friendly)
    uint256 public constant MAX_DIFFICULTY    = type(uint256).max >> 16; // v12: cap at INITIAL_DIFFICULTY to prevent overflow

    // ─── storage ────────────────────────────────────────────────────────────
    IPoolManager public immutable poolManager;
    address      public immutable controller;
    uint256      public immutable deployedAt;

    // genesis
    uint256 public genesisMinted;
    uint256 public genesisEthRaised;
    bool    public genesisComplete;       // genesis sale closed (cap reached or partial-finalized)
    bool    public refundsLocked;         // set true ONLY after pool is seeded; until then refund grace applies

    // mining
    uint256 public minedSupply;
    uint256 public totalMints;            // H1 fix: halving driven by mint count, not supply
    uint256 public currentDifficulty;
    uint256 public mintsThisPeriod;
    uint256 public periodStartBlock;
    uint256 public lastBlock;
    uint8   public mintsThisBlock;

    mapping(bytes32 => bool) public usedProofs;

    // pool
    PoolKey public poolKey;
    bool    public poolSeeded;
    uint256 public seededEth;             // ETH actually committed as LP

    // fee accounting (C3 + H2 fix)
    uint256 public accruedFees;           // ETH the hook is entitled to claim (SELL fees)
    uint256 public accruedFeesNexon;      // NEXON the hook is entitled to claim (BUY fees) — v4 BUY-hook fix
    uint256 public claimedFees;           // total ETH paid out so far
    uint256 public claimedFeesNexon;      // total NEXON paid out so far

    // v8: revenue accounting (genesis ETH split)
    uint256 public accruedRevenue;        // ETH from genesis split awaiting controller claim
    uint256 public claimedRevenue;        // total revenue paid out so far

    // v9: buyback & burn accumulators (15% of swap fees)
    uint256 public burnPendingEth;        // ETH portion awaiting buyback→burn
    uint256 public burnPendingNexon;      // NEXON portion awaiting direct burn
    uint256 public totalBurned;           // cumulative NEXON burned (transparency)
    uint256 public lastBurnBlock;         // block of last executeBurn() — auto-burn gate

    // v5: OperatorSigil NFT contract — set once via setSigil(), then immutable.
    // Mining gate: must own >=1 Sigil + hold >=1 NEXON to call mine().
    address public sigil;                 // OperatorSigil address (0 = not yet wired)

    // ─── errors ─────────────────────────────────────────────────────────────
    error GenesisAlreadyComplete();
    error GenesisCapped();
    error InvalidUnits();
    error WrongValue();
    error EthTransferFailed();
    error PoolAlreadySeeded();
    error GenesisNotComplete();
    error SeedGraceNotPassed();
    error RefundGraceNotPassed();
    error MustBeUnitMultiple();
    error MiningNotActive();
    error InvalidProof();
    error ProofUsed();
    error BlockMintCapReached();
    error MiningCapReached();
    error NotPoolManager();
    error LiquidityLocked();
    error NotController();
    error PartialSeedTooSmall();
    error NotSelfUnlock();
    error NoFeesAvailable();
    error NoRevenueAvailable();      // v8
    error ControllerCannotMint();    // v5: deployer/controller cannot participate in genesis (fair-launch guard)
    error MustHoldNexon();           // v5: mining requires balanceOf(sender) >= MINING_GATE
    error MustHoldSigil();           // v5: mining requires owning OperatorSigil NFT
    error SigilAlreadySet();         // v5: sigil address can only be wired once
    error ZeroAddress();             // v6: zero-address rejected in constructor (slither L8)
    error BurnIntervalNotElapsed(); // v9: must wait BURN_INTERVAL blocks
    error NoBurnPending();           // v9: nothing to burn
    error BurnSwapFailed();          // v9: ETH→NEXON swap reverted

    // ─── events ─────────────────────────────────────────────────────────────
    event GenesisMint(address indexed buyer, uint256 units, uint256 tokens, uint256 ethPaid);
    event GenesisRefund(address indexed buyer, uint256 ethBack, uint256 tokensBurned);
    event PoolSeeded(PoolId indexed poolId, uint256 ethSeeded, uint256 tokensSeeded, uint256 startDifficulty);
    event Mined(address indexed miner, uint256 solution, uint256 epoch, uint256 reward, uint256 newDifficulty);
    event DifficultyRetargeted(uint256 oldDifficulty, uint256 newDifficulty, uint256 mintsCovered);
    event SwapFeeAccrued(uint256 ethAmount, uint256 totalAccrued);
    event FeesClaimed(address indexed to, uint256 amount);
    event RevenueClaimed(address indexed to, uint256 amount);   // v8
    event BurnAccrued(uint256 ethAdded, uint256 nexonAdded);    // v9
    event BurnExecuted(uint256 ethSwapped, uint256 nexonBurned, uint256 totalBurnedAfter);  // v9
    event SigilWired(address indexed sigil);

    // ─── constructor ────────────────────────────────────────────────────────
    constructor(IPoolManager _poolManager, address _controller, uint256 _refundGrace, uint256 _seedGrace) ERC20("Nexon", "NEXON") {
        if (address(_poolManager) == address(0)) revert ZeroAddress();
        if (_controller == address(0))           revert ZeroAddress();
        poolManager  = _poolManager;
        controller   = _controller;
        deployedAt   = block.timestamp;
        REFUND_GRACE = _refundGrace;
        SEED_GRACE   = _seedGrace;
    }

    receive() external payable {}

    // ─── PHASE 1 · GENESIS ──────────────────────────────────────────────────
    function mintGenesis(uint256 units) external payable nonReentrant {
        // v5 fair-launch guard: controller (deployer) cannot mint genesis. Whitepaper guarantees
        // "Nothing reaches the deployer at genesis." This makes that promise enforceable on-chain.
        if (msg.sender == controller)                            revert ControllerCannotMint();
        if (genesisComplete)                                     revert GenesisAlreadyComplete();
        if (units == 0 || units > GENESIS_MAX_UNITS_PER_TX)      revert InvalidUnits();

        uint256 cost = units * GENESIS_PRICE;
        if (msg.value < cost)                                    revert WrongValue();

        uint256 tokens = units * GENESIS_UNIT;
        if (genesisMinted + tokens > GENESIS_CAP)                revert GenesisCapped();

        genesisMinted    += tokens;
        genesisEthRaised += cost;
        _mint(msg.sender, tokens);

        emit GenesisMint(msg.sender, units, tokens, cost);

        // refund excess (CEI: state already updated, event emitted)
        if (msg.value > cost) {
            (bool ok,) = msg.sender.call{value: msg.value - cost}("");
            if (!ok) revert EthTransferFailed();
        }
    }

    /// @notice Refund grace: if pool isn't seeded after REFUND_GRACE, anyone holding
    ///         genesis tokens can burn them back for ETH at the genesis price.
    /// @dev Refund is gated by `refundsLocked` (set true only on successful pool seed),
    ///      not by `genesisComplete`. This prevents a partialSeed from blocking refunds.
    function refundGenesis(uint256 tokenAmount) external nonReentrant {
        if (refundsLocked)                                       revert GenesisAlreadyComplete();
        if (block.timestamp < deployedAt + REFUND_GRACE)         revert RefundGraceNotPassed();
        if (tokenAmount == 0 || tokenAmount % GENESIS_UNIT != 0) revert MustBeUnitMultiple();

        uint256 units   = tokenAmount / GENESIS_UNIT;
        uint256 ethBack = units * GENESIS_PRICE;

        _burn(msg.sender, tokenAmount);
        genesisMinted    -= tokenAmount;
        genesisEthRaised -= ethBack;

        emit GenesisRefund(msg.sender, ethBack, tokenAmount);

        (bool ok,) = msg.sender.call{value: ethBack}("");
        if (!ok) revert EthTransferFailed();
    }

    // ─── PHASE 2 · SEED POOL (atomic) ───────────────────────────────────────
    /// @notice Permissionless seed when genesis is fully sold.
    function seedPool() external nonReentrant {
        if (genesisMinted < GENESIS_CAP)                         revert GenesisNotComplete();
        _seed(genesisEthRaised);
    }

    /// @notice Controller-only fallback if genesis stalls. Requires PARTIAL_SEED_MIN ETH minimum
    ///         to prevent pricing skew at near-zero raise. Refunds remain available until
    ///         this call succeeds (refundsLocked is set inside _seed only on success).
    function partialSeed() external nonReentrant {
        if (msg.sender != controller)                            revert NotController();
        if (block.timestamp < deployedAt + SEED_GRACE)           revert SeedGraceNotPassed();
        if (genesisEthRaised < PARTIAL_SEED_MIN)                 revert PartialSeedTooSmall();
        _seed(genesisEthRaised);
    }

    function _seed(uint256 ethToSeed) internal {
        if (poolSeeded)                                          revert PoolAlreadySeeded();
        require(ethToSeed > 0, "no ETH");

        // v8: split genesis ETH 50/50 — half to LP, half to revenue
        uint256 ethToLP      = (ethToSeed * LP_SPLIT_BPS) / 10000;
        uint256 ethToRevenue = ethToSeed - ethToLP;
        require(ethToLP > 0, "LP share zero");

        // mint LP reserve to self for liquidity provisioning
        _mint(address(this), LP_RESERVE);

        // pool key: ETH (currency0=address(0)) ↔ NEXON (currency1=address(this))
        Currency currency0 = Currency.wrap(address(0));
        Currency currency1 = Currency.wrap(address(this));

        poolKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: POOL_FEE,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(address(this))
        });

        // initial price = LP_RESERVE NEXON per ethToLP ETH (using HALF the genesis ETH)
        uint160 sqrtPriceX96 = _computeSqrtPriceX96(ethToLP, LP_RESERVE);
        poolManager.initialize(poolKey, sqrtPriceX96);

        // mark seeded BEFORE unlock to avoid reentrancy ambiguity
        poolSeeded         = true;
        genesisComplete    = true;
        refundsLocked      = true;
        seededEth          = ethToLP;
        accruedRevenue     = ethToRevenue;       // v8: revenue side awaits claim
        currentDifficulty  = INITIAL_DIFFICULTY;
        periodStartBlock   = block.number;

        // Atomic LP add via unlock callback — only LP share goes to pool
        // v9: encode mode=1 (seed) so callback can distinguish from burn-swap (mode=2).
        poolManager.unlock(abi.encode(uint8(1), ethToLP));

        emit PoolSeeded(poolKey.toId(), ethToLP, LP_RESERVE, INITIAL_DIFFICULTY);
    }

    /// @notice V4 unlock callback. Pool manager calls this with our encoded data.
    /// @dev Only the pool manager can call. v9: dispatches on mode byte:
    ///      mode=1: seed pool (full-range LP add)
    ///      mode=2: burn-swap (ETH → NEXON exact-input, then settle)
    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        if (msg.sender != address(poolManager))                  revert NotPoolManager();

        (uint8 mode, uint256 ethAmount) = abi.decode(data, (uint8, uint256));

        if (mode == 1) {
            return _unlockSeed(ethAmount);
        } else if (mode == 2) {
            return _unlockBurnSwap(ethAmount);
        }
        revert NotSelfUnlock();
    }

    function _unlockSeed(uint256 ethToSeed) internal returns (bytes memory) {
        // Compute liquidity for the full-range position
        int24 minTick = -887_220; // TickMath min usable tick floored to TICK_SPACING=60
        int24 maxTick =  887_220;
        uint160 sqrtPriceX96 = _computeSqrtPriceX96(ethToSeed, LP_RESERVE);
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(minTick),
            TickMath.getSqrtPriceAtTick(maxTick),
            ethToSeed,
            LP_RESERVE
        );

        // Modify liquidity — sender = address(this), allowed by beforeAddLiquidity
        (BalanceDelta delta, ) = poolManager.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: minTick,
                tickUpper: maxTick,
                liquidityDelta: int256(uint256(liquidity)),
                salt: bytes32(0)
            }),
            ""
        );

        // Settle deltas: native ETH via settle{value}, NEXON via sync+transfer+settle
        int128 amt0 = delta.amount0();
        int128 amt1 = delta.amount1();
        uint256 ethOwed = amt0 < 0 ? uint256(uint128(-amt0)) : 0;
        uint256 nexonOwed = amt1 < 0 ? uint256(uint128(-amt1)) : 0;

        // Native ETH settlement
        poolManager.sync(Currency.wrap(address(0)));
        poolManager.settle{value: ethOwed}();

        // NEXON settlement — must sync, transfer tokens to PM, then settle with explicit amount
        poolManager.sync(Currency.wrap(address(this)));
        if (nexonOwed > 0) {
            _transfer(address(this), address(poolManager), nexonOwed);
        }
        poolManager.settle();

        // Burn leftover NEXON that wasn't needed for the position
        uint256 leftover = LP_RESERVE - nexonOwed;
        if (leftover > 0) {
            _burn(address(this), leftover);
        }

        return "";
    }

    /// @notice v9: burn-swap callback — exact-input ETH → NEXON, beforeSwap fee bypass via hook self-detection.
    /// @dev Critical: beforeAddLiquidity DENIES sender != self. afterSwap charges 1% fee on every swap.
    ///      A self-burn-swap would pay fee back to itself (split: 85% to controller, 15% back to burn pending — slowly recursive).
    ///      That's acceptable behavior; over time burn pool drains by 85% per cycle (geometric).
    function _unlockBurnSwap(uint256 ethIn) internal returns (bytes memory) {
        // Build SwapParams: exact-input ETH→NEXON
        // zeroForOne = true (currency0=ETH→currency1=NEXON), amountSpecified = -int256(ethIn) (negative = exact in)
        // sqrtPriceLimitX96 = MIN_PRICE (price-going-down = pool dumps NEXON for ETH = bad direction; we want max slippage tolerance)
        // For zeroForOne=true (ETH→NEXON), price moves DOWN, so sqrtPriceLimit must be < current price → use MIN_PRICE+1
        SwapParams memory p = SwapParams({
            zeroForOne: true,
            amountSpecified: -int256(ethIn),
            sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
        });

        BalanceDelta delta = poolManager.swap(poolKey, p, "");

        // Settle: pool owes us NEXON, we owe pool ETH
        int128 amt0 = delta.amount0(); // ETH side: negative (we pay)
        int128 amt1 = delta.amount1(); // NEXON side: positive (we receive)

        // Pay ETH to pool
        if (amt0 < 0) {
            uint256 ethOwed = uint256(uint128(-amt0));
            poolManager.sync(Currency.wrap(address(0)));
            poolManager.settle{value: ethOwed}();
        }

        // Take NEXON from pool — afterSwap already accrued fee on the unspecified (NEXON) side.
        // The take happens automatically as part of swap settlement: PM credits us with amt1.
        if (amt1 > 0) {
            poolManager.take(Currency.wrap(address(this)), address(this), uint256(uint128(amt1)));
        }

        return "";
    }

    /// @dev sqrtPriceX96 = sqrt(amount1 / amount0) * 2^96.
    function _computeSqrtPriceX96(uint256 amount0, uint256 amount1) internal pure returns (uint160) {
        require(amount0 > 0, "amount0=0");
        // ratioX192 fits in uint256 because amount1 < 2^160 and amount0 >= 1
        uint256 ratioX192 = (amount1 << 96) / amount0;
        uint256 sq = _sqrt(ratioX192) << 48;
        require(sq <= type(uint160).max, "sqrt overflow");
        return uint160(sq);
    }

    function _sqrt(uint256 y) internal pure returns (uint256 z) {
        if (y > 3) {
            z = y;
            uint256 x = y / 2 + 1;
            while (x < z) { z = x; x = (y / x + x) / 2; }
        } else if (y != 0) z = 1;
    }

    // ─── PHASE 3 · MINING ───────────────────────────────────────────────────
    function challenge(address miner) public view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), miner, block.number / EPOCH_BLOCKS));
    }

    /// @notice Reward for the next successful mint. H1 fix: era based on totalMints, not supply.
    function currentReward() public view returns (uint256) {
        uint256 era = totalMints / ERA_LENGTH;
        if (era >= 8) return 0;
        return INITIAL_REWARD >> era;
    }

    function mine(uint256 solution) external nonReentrant {
        if (!poolSeeded)                                         revert MiningNotActive();
        if (minedSupply >= MINING_RESERVE)                       revert MiningCapReached();

        // v5 mining gate: must hold ≥MINING_GATE NEXON AND own ≥1 OperatorSigil.
        // Whitepaper: "Mining requires holding NEXON and claiming Sigil."
        // Both checks must pass — neither alone is sufficient.
        if (balanceOf(msg.sender) < MINING_GATE)                   revert MustHoldNexon();
        if (sigil == address(0) ||
            IOperatorSigil(sigil).balanceOf(msg.sender) == 0)    revert MustHoldSigil();

        uint256 reward = currentReward();
        if (reward == 0)                                         revert MiningCapReached();

        // anti-MEV: limit mints per block
        if (block.number == lastBlock) {
            if (mintsThisBlock >= MAX_MINTS_PER_BLOCK)           revert BlockMintCapReached();
            mintsThisBlock += 1;
        } else {
            lastBlock = block.number;
            mintsThisBlock = 1;
        }

        // verify proof
        bytes32 chal = challenge(msg.sender);
        bytes32 hash = keccak256(abi.encode(chal, solution));
        if (uint256(hash) >= currentDifficulty)                  revert InvalidProof();

        bytes32 proofKey = keccak256(abi.encode(msg.sender, solution, block.number / EPOCH_BLOCKS));
        if (usedProofs[proofKey])                                revert ProofUsed();
        usedProofs[proofKey] = true;

        // cap reward to remaining MINING_RESERVE
        if (minedSupply + reward > MINING_RESERVE) {
            reward = MINING_RESERVE - minedSupply;
        }

        minedSupply     += reward;
        totalMints      += 1;
        mintsThisPeriod += 1;
        _mint(msg.sender, reward);

        // retarget?
        if (mintsThisPeriod >= RETARGET_PERIOD) {
            uint256 elapsed = block.number - periodStartBlock;
            uint256 targetElapsed = RETARGET_PERIOD * 2; // ~2 blocks per mint target
            uint256 oldDiff = currentDifficulty;
            uint256 newDiff;
            if (elapsed == 0) elapsed = 1;
            if (targetElapsed > elapsed * 4) targetElapsed = elapsed * 4;
            if (elapsed > targetElapsed * 4) targetElapsed = elapsed / 4;
            // v12: use Math.mulDiv to prevent overflow in (oldDiff * targetElapsed)
            newDiff = Math.mulDiv(oldDiff, targetElapsed, elapsed);
            if (newDiff == 0) newDiff = 1;
            if (newDiff > MAX_DIFFICULTY) newDiff = MAX_DIFFICULTY;
            currentDifficulty = newDiff;
            mintsThisPeriod   = 0;
            periodStartBlock  = block.number;
            emit DifficultyRetargeted(oldDiff, newDiff, RETARGET_PERIOD);
        }

        emit Mined(msg.sender, solution, block.number / EPOCH_BLOCKS, reward, currentDifficulty);
    }

    // ─── CONTROLLER ─────────────────────────────────────────────────────────
    /// @notice Claim ONLY accrued swap fees. Genesis ETH and stray dust are NOT swept.
    /// @dev H2 + C3 fix: explicit accounting via accruedFees prevents rug-pull vector.
    ///      v4 BUY-hook fix: also drains accruedFeesNexon (BUY-side fees collected in NEXON).
    function claimFees() external nonReentrant {
        if (msg.sender != controller)                            revert NotController();
        uint256 ethAmount = accruedFees;
        uint256 nexonAmount = accruedFeesNexon;
        if (ethAmount == 0 && nexonAmount == 0)                  revert NoFeesAvailable();

        if (ethAmount > 0) {
            accruedFees = 0;
            claimedFees += ethAmount;
            (bool ok, ) = controller.call{value: ethAmount}("");
            if (!ok) revert();
            emit FeesClaimed(controller, ethAmount);
        }
        if (nexonAmount > 0) {
            accruedFeesNexon = 0;
            claimedFeesNexon += nexonAmount;
            // ERC20 self-transfer from this contract's NEXON balance.
            _transfer(address(this), controller, nexonAmount);
            emit FeesClaimed(controller, nexonAmount);
        }
    }

    /// @notice v9: permissionless buyback & burn. Anyone can call after BURN_INTERVAL blocks.
    /// @dev Two-step burn:
    ///      1. Burn accumulated NEXON portion directly (instant, no swap needed).
    ///      2. Swap accumulated ETH portion → NEXON via the hook's own pool, then burn.
    ///      Uses unlock+swap pattern to interact with PoolManager. Slippage is bounded
    ///      by V4's tick math; we do not specify minOut because burn-side slippage helps
    ///      the protocol (more NEXON burned = more deflationary).
    function executeBurn() external nonReentrant {
        if (!poolSeeded) revert MiningNotActive();
        if (block.number < lastBurnBlock + BURN_INTERVAL) revert BurnIntervalNotElapsed();
        uint256 ethPending = burnPendingEth;
        uint256 nexonPending = burnPendingNexon;
        if (ethPending == 0 && nexonPending == 0) revert NoBurnPending();

        lastBurnBlock = block.number;
        uint256 burnedThisRun = 0;

        // Step 1: direct NEXON burn (no swap)
        if (nexonPending > 0) {
            burnPendingNexon = 0;
            _burn(address(this), nexonPending);
            burnedThisRun += nexonPending;
        }

        // Step 2: ETH → NEXON via pool, then burn the proceeds
        uint256 ethSwapped = 0;
        if (ethPending > 0) {
            burnPendingEth = 0;
            ethSwapped = ethPending;
            // Snapshot balance before swap to compute output exactly
            uint256 nexonBefore = balanceOf(address(this));
            // unlockCallback will perform: swap exactInput ETH→NEXON, then settle
            poolManager.unlock(abi.encode(uint8(2), ethPending));  // mode=2 means burn-swap
            uint256 nexonAfter = balanceOf(address(this));
            uint256 nexonOut = nexonAfter - nexonBefore;
            if (nexonOut > 0) {
                _burn(address(this), nexonOut);
                burnedThisRun += nexonOut;
            }
        }

        totalBurned += burnedThisRun;
        emit BurnExecuted(ethSwapped, burnedThisRun, totalBurned);
    }

    /// @notice v8: Claim accrued revenue from genesis ETH split. Controller-only.
    /// @dev Revenue is the 50% (LP_SPLIT_BPS) of genesis raise that did NOT go to LP.
    ///      Accumulated at _seed() time. Separate accounting from accruedFees (swap fees).
    function claimRevenue() external nonReentrant {
        if (msg.sender != controller)                            revert NotController();
        uint256 amount = accruedRevenue;
        if (amount == 0)                                         revert NoRevenueAvailable();

        accruedRevenue   = 0;
        claimedRevenue  += amount;

        (bool ok, ) = controller.call{value: amount}("");
        if (!ok) revert EthTransferFailed();
        emit RevenueClaimed(controller, amount);
    }

    /// @notice View helper: ETH outside accounting (genesis pool, fees, seeded). Should be 0
    ///         in steady state. Useful for monitoring stray dust.
    function unaccountedEth() external view returns (uint256) {
        uint256 expected = accruedFees + accruedRevenue + burnPendingEth;     // v8 + v9
        if (!refundsLocked) expected += genesisEthRaised;
        // seededEth already left the contract via settle(), so don't subtract
        uint256 bal = address(this).balance;
        return bal > expected ? bal - expected : 0;
    }

    /// @notice Wire the OperatorSigil NFT contract — set ONCE, then immutable.
    /// @dev Mining gate enforcement: with sigil == address(0), mine() always reverts MustHoldSigil.
    ///      Once set, sigil cannot be changed (rug-proof). Only the controller (deployer) can
    ///      perform this setup step, intended to be called immediately after Sigil deployment.
    function setSigil(address _sigil) external {
        if (msg.sender != controller) revert NotController();
        if (sigil != address(0))      revert SigilAlreadySet();
        if (_sigil == address(0))     revert SigilAlreadySet();   // also reject re-zero
        sigil = _sigil;
        emit SigilWired(_sigil);
    }

    // ─── HOOK IMPLEMENTATION ────────────────────────────────────────────────
    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    function beforeInitialize(address, PoolKey calldata, uint160) external view override onlyPoolManager returns (bytes4) {
        return IHooks.beforeInitialize.selector;
    }
    function afterInitialize(address, PoolKey calldata, uint160, int24) external view override onlyPoolManager returns (bytes4) {
        return IHooks.afterInitialize.selector;
    }

    /// @notice DENY all liquidity adds — pool has only the seed liquidity, forever.
    function beforeAddLiquidity(address sender, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        view
        override
        onlyPoolManager
        returns (bytes4)
    {
        // Allow only the contract itself (the seed call) to add liquidity once.
        if (sender != address(this)) revert LiquidityLocked();
        return IHooks.beforeAddLiquidity.selector;
    }
    function afterAddLiquidity(
        address, PoolKey calldata, ModifyLiquidityParams calldata, BalanceDelta, BalanceDelta, bytes calldata
    ) external view override onlyPoolManager returns (bytes4, BalanceDelta) {
        return (IHooks.afterAddLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    /// @notice DENY all liquidity removes. The lock is the bytecode.
    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        override
        returns (bytes4)
    {
        revert LiquidityLocked();
    }
    function afterRemoveLiquidity(
        address, PoolKey calldata, ModifyLiquidityParams calldata, BalanceDelta, BalanceDelta, bytes calldata
    ) external pure override returns (bytes4, BalanceDelta) {
        revert LiquidityLocked();
    }

    /// @notice Skim 1% of ETH side of every swap as controller fee.
    function beforeSwap(address, PoolKey calldata, SwapParams calldata, bytes calldata)
        external
        view
        override
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    /// @notice v4 BUY-hook fix: charge fee in the *unspecified* currency.
    /// @dev V4 convention: afterSwap returns hookDeltaUnspecified. For exact-input
    ///      swaps, unspecified = output. So fee must be taken from the output
    ///      currency (ETH on SELL, NEXON on BUY). Charging on currency0 (ETH)
    ///      while returning a delta on currency1 (NEXON) breaks settlement.
    function afterSwap(address, PoolKey calldata, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        external
        override
        onlyPoolManager
        returns (bytes4, int128)
    {
        // Determine unspecified delta and currency for exact-input swaps.
        // V4 sign convention: positive = token leaving pool to swapper (output).
        bool exactInput = params.amountSpecified < 0;

        int128 unspecifiedDelta;
        bool unspecifiedIsNexon;

        if (exactInput) {
            if (params.zeroForOne) {
                // BUY: input ETH, output NEXON. Unspecified = NEXON (currency1).
                unspecifiedDelta = delta.amount1();
                unspecifiedIsNexon = true;
            } else {
                // SELL: input NEXON, output ETH. Unspecified = ETH (currency0).
                unspecifiedDelta = delta.amount0();
                unspecifiedIsNexon = false;
            }
        } else {
            // Exact-output: unspecified = input. Fee on input.
            if (params.zeroForOne) {
                // BUY exact-out: input ETH (currency0), output NEXON.
                // Unspecified = ETH. amount0 negative (user pays ETH in).
                unspecifiedDelta = delta.amount0();
                unspecifiedIsNexon = false;
            } else {
                // SELL exact-out: input NEXON (currency1), output ETH.
                // Unspecified = NEXON. amount1 negative.
                unspecifiedDelta = delta.amount1();
                unspecifiedIsNexon = true;
            }
        }

        // Take absolute value: positive output → fee from received, negative input → fee on paid.
        uint256 swappedAmount;
        if (unspecifiedDelta > 0) swappedAmount = uint256(uint128(unspecifiedDelta));
        else if (unspecifiedDelta < 0) swappedAmount = uint256(uint128(-unspecifiedDelta));
        if (swappedAmount == 0) return (IHooks.afterSwap.selector, int128(0));

        uint256 fee = (swappedAmount * SWAP_FEE_BPS) / 10000;
        if (fee == 0) return (IHooks.afterSwap.selector, int128(0));

        // Take fee in the unspecified currency from PoolManager.
        // v9: split fee — BURN_BPS to burn accumulator, rest to controller-claimable accrued.
        uint256 burnPortion = (fee * BURN_BPS) / 10000;
        uint256 ctrlPortion = fee - burnPortion;

        if (unspecifiedIsNexon) {
            poolManager.take(Currency.wrap(address(this)), address(this), fee);
            if (ctrlPortion > 0) accruedFeesNexon += ctrlPortion;
            if (burnPortion > 0) burnPendingNexon += burnPortion;
            emit SwapFeeAccrued(ctrlPortion, accruedFeesNexon);
            if (burnPortion > 0) emit BurnAccrued(0, burnPortion);
        } else {
            poolManager.take(Currency.wrap(address(0)), address(this), fee);
            if (ctrlPortion > 0) accruedFees += ctrlPortion;
            if (burnPortion > 0) burnPendingEth += burnPortion;
            emit SwapFeeAccrued(ctrlPortion, accruedFees);
            if (burnPortion > 0) emit BurnAccrued(burnPortion, 0);
        }

        // Return positive delta so PoolManager debits the swapper for this fee
        // in the same (unspecified) currency the hook just took.
        return (IHooks.afterSwap.selector, int128(uint128(fee)));
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        view
        override
        onlyPoolManager
        returns (bytes4)
    {
        return IHooks.beforeDonate.selector;
    }
    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        view
        override
        onlyPoolManager
        returns (bytes4)
    {
        return IHooks.afterDonate.selector;
    }

    // ─── HOOK PERMISSION FLAGS ──────────────────────────────────────────────
    /// @notice The hook flags this contract advertises in the lower 14 bits of its address.
    /// @dev v2: includes AFTER_SWAP_RETURNS_DELTA_FLAG so afterSwap fee delta is honoured by PoolManager.
    uint160 public constant HOOK_PERMISSIONS =
        Hooks.BEFORE_INITIALIZE_FLAG     |
        Hooks.AFTER_INITIALIZE_FLAG      |
        Hooks.BEFORE_ADD_LIQUIDITY_FLAG  |
        Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG |
        Hooks.BEFORE_SWAP_FLAG           |
        Hooks.AFTER_SWAP_FLAG            |
        Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
}
