// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC1155} from "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import {ERC1155Supply} from "@openzeppelin/contracts/token/ERC1155/extensions/ERC1155Supply.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPredictionMarket} from "./interfaces/IPredictionMarket.sol";

/// @title PredictionMarket
/// @notice USDG-collateralized binary prediction market deployed as an EIP-1167 minimal proxy clone
///         with a Fixed-Product Market Maker (FPMM), 1:1 complete-set mint/merge, LP swap-fee
///         accounting, slippage protection on all liquidity/swap paths, and trustless Chainlink settlement.
/// @dev Assumes a standard non-fee-on-transfer, non-rebasing ERC-20 collateral (e.g., Paxos USDG, 6 decimals).
///      YES (id = 1) and NO (id = 2) outcome shares are minted 1:1 in collateral base units.
contract PredictionMarket is ERC1155Supply, ReentrancyGuard, IPredictionMarket {
    using SafeERC20 for IERC20;

    uint256 public constant YES_ID = 1;
    uint256 public constant NO_ID = 2;

    /// @notice Permanently locked initial LP shares to prevent first-depositor inflation attacks.
    uint256 public constant MINIMUM_LIQUIDITY = 1_000;
    address public constant DEAD_ADDRESS = address(0x000000000000000000000000000000000000dEaD);

    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint256 public constant MAX_FEE_BPS = 500; // 5.00% hard cap
    uint256 public constant FEE_SCALE = 1e18;
    uint32 public constant MIN_RESOLVE_BUFFER = 5 minutes;
    uint32 public constant MIN_GRACE_BUFFER = 1 hours;

    bool private _initialized;
    address public factory;
    MarketConfig private _config;

    Outcome public override outcome;
    uint256 public settlementPrice;
    uint80 public settlementRoundId;

    /// @notice Outcome shares held internally by the FPMM pool (not minted as ERC-1155 to `address(this)`).
    uint256 public reserveYes;
    uint256 public reserveNo;

    /// @notice Exact collateral reserved to back all unredeemed outcome claims (circulating + AMM reserves).
    uint256 public collateralBalance;

    /// @notice Exact collateral reserved to back LP swap fees.
    uint256 public lpFeesBalance;

    /// @notice LP share accounting (MasterChef-style cumulative fee-per-share).
    uint256 public totalLpSupply;
    uint256 public accFeePerShare;
    mapping(address => uint256) public lpBalanceOf;
    mapping(address => uint256) public lpFeeDebt;
    mapping(address => uint256) public claimableFees;

    event LiquidityAdded(
        address indexed provider,
        uint256 usdgIn,
        uint256 lpMinted,
        uint256 excessYesReturned,
        uint256 excessNoReturned
    );
    event LiquidityRemoved(
        address indexed provider,
        uint256 lpBurned,
        uint256 usdgOut,
        uint256 yesReturned,
        uint256 noReturned,
        uint256 feesPaid
    );
    event CompleteSetMinted(address indexed account, uint256 amount);
    event CompleteSetMerged(address indexed account, uint256 amount);
    event SharesBought(
        address indexed buyer, bool indexed buyYes, uint256 usdgIn, uint256 fee, uint256 sharesOut
    );
    event SharesSold(
        address indexed seller, bool indexed sellYes, uint256 sharesIn, uint256 fee, uint256 usdgOut
    );
    event LpFeesClaimed(address indexed provider, uint256 amount);
    event MarketResolved(Outcome indexed finalOutcome, uint256 settlementPrice, uint80 roundId);
    event Redeemed(address indexed account, uint256 yesBurned, uint256 noBurned, uint256 usdgPayout);

    error AlreadyInitialized();
    error OnlyFactory();
    error OnlyResolver();
    error MarketNotOpen();
    error MarketAlreadyResolved();
    error MarketNotResolved();
    error InvalidOutcome();
    error InvalidConfig();
    error PoolNotInitialized();
    error PoolAlreadyInitialized();
    error ZeroAmount();
    error InsufficientInitialLiquidity();
    error InsufficientLpBalance();
    error ZeroLpMinted();
    error ZeroOutput();
    error SlippageExceeded(uint256 actual, uint256 minimum);
    error AmountOverflow();
    error NothingToRedeem();
    error NoClaimableFees();
    error InvalidRecipient();

    modifier onlyOpen() {
        // forge-lint: disable-next-line(block-timestamp)
        if (!_initialized || outcome != Outcome.Unresolved || block.timestamp >= _config.bettingCloseTime) {
            revert MarketNotOpen();
        }
        _;
    }

    /// @dev Implementation contract locks itself on deployment so clones must call `initialize`.
    constructor() ERC1155("") {
        _initialized = true;
    }

    /// @notice One-time initializer called atomically by `MarketFactory` upon cloning.
    function initialize(MarketConfig calldata cfg, string calldata uri_) external {
        if (_initialized) revert AlreadyInitialized();
        if (
            cfg.collateral == address(0) || cfg.resolver == address(0) || cfg.priceFeed == address(0)
                || cfg.strikePrice == 0 || cfg.feeBps > MAX_FEE_BPS
                // forge-lint: disable-next-line(block-timestamp)
                || cfg.bettingCloseTime <= block.timestamp
                || cfg.resolveTime < uint256(cfg.bettingCloseTime) + uint256(MIN_RESOLVE_BUFFER)
                || cfg.maxStaleness == 0
                || cfg.invalidGracePeriod < uint256(cfg.maxStaleness) + uint256(MIN_GRACE_BUFFER)
        ) {
            revert InvalidConfig();
        }
        if (cfg.stripMultiplier && cfg.stockToken == address(0)) {
            revert InvalidConfig();
        }

        _initialized = true;
        factory = msg.sender;
        _config = cfg;
        _setURI(uri_);
    }

    function getConfig() external view override returns (MarketConfig memory) {
        return _config;
    }

    function collateral() external view returns (address) {
        return _config.collateral;
    }

    /// @notice Implied YES probability scaled by 1e6 (500_000 = 50.00%). Returns 0 if uninitialized.
    function impliedYesProbabilityE6() external view returns (uint256) {
        uint256 total = reserveYes + reserveNo;
        if (total == 0) return 0;
        return Math.mulDiv(reserveNo, 1e6, total);
    }

    /// @notice View pending unclaimed LP fees for `account`.
    function pendingLpFees(address account) external view returns (uint256) {
        uint256 bal = lpBalanceOf[account];
        uint256 pending = claimableFees[account];
        if (bal > 0) {
            uint256 entitled = Math.mulDiv(bal, accFeePerShare, FEE_SCALE);
            if (entitled > lpFeeDebt[account]) {
                pending += entitled - lpFeeDebt[account];
            }
        }
        return pending;
    }

    /// @notice Preview LP shares and any surplus outcome tokens returned when calling `addLiquidity(usdgAmount, ...)`.
    function quoteAddLiquidity(uint256 usdgAmount)
        external
        view
        returns (uint256 lpMinted, uint256 excessYes, uint256 excessNo)
    {
        // forge-lint: disable-next-line(block-timestamp)
        if (!_initialized || outcome != Outcome.Unresolved || block.timestamp >= _config.bettingCloseTime) {
            return (0, 0, 0);
        }
        if (usdgAmount == 0) return (0, 0, 0);
        if (totalLpSupply == 0) {
            if (usdgAmount <= MINIMUM_LIQUIDITY) return (0, 0, 0);
            return (usdgAmount - MINIMUM_LIQUIDITY, 0, 0);
        }
        uint256 rYes = reserveYes;
        uint256 rNo = reserveNo;
        if (rNo >= rYes) {
            uint256 addYes = Math.mulDiv(usdgAmount, rYes, rNo, Math.Rounding.Ceil);
            if (addYes > usdgAmount) addYes = usdgAmount;
            excessYes = usdgAmount - addYes;
            lpMinted = Math.mulDiv(usdgAmount, totalLpSupply, rNo, Math.Rounding.Floor);
        } else {
            uint256 addNo = Math.mulDiv(usdgAmount, rNo, rYes, Math.Rounding.Ceil);
            if (addNo > usdgAmount) addNo = usdgAmount;
            excessNo = usdgAmount - addNo;
            lpMinted = Math.mulDiv(usdgAmount, totalLpSupply, rYes, Math.Rounding.Floor);
        }
    }

    /// @notice Preview shares received when buying `buyYes` with `usdgIn`. Returns (0, 0) when market is closed/resolved.
    function quoteBuy(bool buyYes, uint256 usdgIn) external view returns (uint256 sharesOut, uint256 fee) {
        // forge-lint: disable-next-line(block-timestamp)
        if (totalLpSupply == 0 || usdgIn == 0 || outcome != Outcome.Unresolved || block.timestamp >= _config.bettingCloseTime) {
            return (0, 0);
        }
        fee = Math.mulDiv(usdgIn, _config.feeBps, BPS_DENOMINATOR, Math.Rounding.Ceil);
        if (fee >= usdgIn) return (0, fee);
        uint256 netIn = usdgIn - fee;
        (uint256 rOut, uint256 rIn) = buyYes ? (reserveYes, reserveNo) : (reserveNo, reserveYes);
        uint256 newROut = Math.mulDiv(rOut, rIn, rIn + netIn, Math.Rounding.Ceil);
        sharesOut = (rOut + netIn) - newROut;
    }

    /// @notice Preview net USDG received when selling `sharesIn` of `sellYes`. Returns (0, 0) when market is closed/resolved.
    function quoteSell(bool sellYes, uint256 sharesIn) external view returns (uint256 usdgOut, uint256 fee) {
        // forge-lint: disable-next-line(block-timestamp)
        if (totalLpSupply == 0 || sharesIn == 0 || outcome != Outcome.Unresolved || block.timestamp >= _config.bettingCloseTime) {
            return (0, 0);
        }
        (uint256 rIn, uint256 rOut) = sellYes ? (reserveYes, reserveNo) : (reserveNo, reserveYes);
        uint256 grossOut = _computeSellGrossOut(rIn, rOut, sharesIn);
        if (grossOut == 0) return (0, 0);
        fee = Math.mulDiv(grossOut, _config.feeBps, BPS_DENOMINATOR, Math.Rounding.Ceil);
        if (fee >= grossOut) return (0, fee);
        usdgOut = grossOut - fee;
    }

    /// @notice Mint 1:1 complete sets (`amount` YES + `amount` NO) atomically by depositing `amount` USDG.
    function mintCompleteSet(uint256 amount) external nonReentrant onlyOpen {
        if (amount == 0) revert ZeroAmount();
        collateralBalance += amount;

        emit CompleteSetMinted(msg.sender, amount);

        IERC20(_config.collateral).safeTransferFrom(msg.sender, address(this), amount);

        uint256[] memory ids = new uint256[](2);
        uint256[] memory amounts = new uint256[](2);
        ids[0] = YES_ID;
        ids[1] = NO_ID;
        amounts[0] = amount;
        amounts[1] = amount;
        _mintBatch(msg.sender, ids, amounts, "");
    }

    /// @notice Merge `amount` YES + `amount` NO back into `amount` USDG while market is unresolved.
    /// @dev Allowed even after bettingCloseTime prior to resolution so arb/hedge holders are never locked.
    function mergeCompleteSet(uint256 amount) external nonReentrant {
        if (!_initialized || outcome != Outcome.Unresolved) revert MarketAlreadyResolved();
        if (amount == 0) revert ZeroAmount();
        collateralBalance -= amount;

        emit CompleteSetMerged(msg.sender, amount);

        uint256[] memory ids = new uint256[](2);
        uint256[] memory amounts = new uint256[](2);
        ids[0] = YES_ID;
        ids[1] = NO_ID;
        amounts[0] = amount;
        amounts[1] = amount;
        _burnBatch(msg.sender, ids, amounts);

        IERC20(_config.collateral).safeTransfer(msg.sender, amount);
    }

    /// @notice Seed initial liquidity exclusively from `MarketFactory` on market creation.
    function seedInitialLiquidity(address recipient, uint256 usdgAmount)
        external
        nonReentrant
        onlyOpen
        returns (uint256 lpMinted)
    {
        if (msg.sender != factory) revert OnlyFactory();
        if (totalLpSupply != 0) revert PoolAlreadyInitialized();
        return _addLiquidity(recipient, usdgAmount, 1);
    }

    /// @notice Deposit `usdgAmount` to provide FPMM liquidity with slippage protection (`minLpMinted`).
    /// @dev On imbalanced pools, the non-limiting outcome surplus is returned to the LP as ERC-1155 shares.
    function addLiquidity(uint256 usdgAmount, uint256 minLpMinted)
        external
        nonReentrant
        onlyOpen
        returns (uint256 lpMinted)
    {
        return _addLiquidity(msg.sender, usdgAmount, minLpMinted);
    }

    function _addLiquidity(address recipient, uint256 usdgAmount, uint256 minLpMinted)
        internal
        returns (uint256 lpMinted)
    {
        if (recipient == address(0) || recipient == DEAD_ADDRESS) revert InvalidRecipient();
        if (usdgAmount == 0) revert ZeroAmount();

        _settleLpFees(recipient);

        uint256 excessYes = 0;
        uint256 excessNo = 0;

        if (totalLpSupply == 0) {
            if (usdgAmount <= MINIMUM_LIQUIDITY) revert InsufficientInitialLiquidity();
            reserveYes = usdgAmount;
            reserveNo = usdgAmount;
            collateralBalance += usdgAmount;

            totalLpSupply = usdgAmount;
            lpBalanceOf[DEAD_ADDRESS] = MINIMUM_LIQUIDITY;
            lpMinted = usdgAmount - MINIMUM_LIQUIDITY;
            if (lpMinted < minLpMinted) revert SlippageExceeded(lpMinted, minLpMinted);
            lpBalanceOf[recipient] = lpMinted;
        } else {
            uint256 rYes = reserveYes;
            uint256 rNo = reserveNo;
            uint256 addYes = 0;
            uint256 addNo = 0;

            if (rNo >= rYes) {
                addNo = usdgAmount;
                addYes = Math.mulDiv(usdgAmount, rYes, rNo, Math.Rounding.Ceil);
                if (addYes > usdgAmount) addYes = usdgAmount;
                excessYes = usdgAmount - addYes;
                lpMinted = Math.mulDiv(usdgAmount, totalLpSupply, rNo, Math.Rounding.Floor);
            } else {
                addYes = usdgAmount;
                addNo = Math.mulDiv(usdgAmount, rNo, rYes, Math.Rounding.Ceil);
                if (addNo > usdgAmount) addNo = usdgAmount;
                excessNo = usdgAmount - addNo;
                lpMinted = Math.mulDiv(usdgAmount, totalLpSupply, rYes, Math.Rounding.Floor);
            }

            if (lpMinted == 0) revert ZeroLpMinted();
            if (lpMinted < minLpMinted) revert SlippageExceeded(lpMinted, minLpMinted);

            reserveYes = rYes + addYes;
            reserveNo = rNo + addNo;
            collateralBalance += usdgAmount;
            totalLpSupply += lpMinted;
            lpBalanceOf[recipient] += lpMinted;
        }

        lpFeeDebt[recipient] = Math.mulDiv(lpBalanceOf[recipient], accFeePerShare, FEE_SCALE, Math.Rounding.Ceil);

        emit LiquidityAdded(recipient, usdgAmount, lpMinted, excessYes, excessNo);

        IERC20(_config.collateral).safeTransferFrom(msg.sender, address(this), usdgAmount);
        if (excessYes > 0) _mint(recipient, YES_ID, excessYes, "");
        if (excessNo > 0) _mint(recipient, NO_ID, excessNo, "");
    }

    /// @notice Remove `lpShares` of liquidity (allowed before and after resolution) with slippage guards and claim LP fees.
    function removeLiquidity(uint256 lpShares, uint256 minUsdgOut, uint256 minYesOut, uint256 minNoOut)
        external
        nonReentrant
        returns (uint256 usdgOut, uint256 yesReturned, uint256 noReturned, uint256 feesPaid)
    {
        if (lpShares == 0) revert ZeroAmount();
        if (lpShares > lpBalanceOf[msg.sender]) revert InsufficientLpBalance();

        _settleLpFees(msg.sender);

        uint256 supply = totalLpSupply;
        uint256 yesOut = Math.mulDiv(lpShares, reserveYes, supply, Math.Rounding.Floor);
        uint256 noOut = Math.mulDiv(lpShares, reserveNo, supply, Math.Rounding.Floor);

        reserveYes -= yesOut;
        reserveNo -= noOut;
        totalLpSupply = supply - lpShares;
        lpBalanceOf[msg.sender] -= lpShares;
        lpFeeDebt[msg.sender] = Math.mulDiv(lpBalanceOf[msg.sender], accFeePerShare, FEE_SCALE, Math.Rounding.Ceil);

        feesPaid = claimableFees[msg.sender];
        if (feesPaid > 0) {
            claimableFees[msg.sender] = 0;
            lpFeesBalance -= feesPaid;
        }

        Outcome curOutcome = outcome;
        if (curOutcome == Outcome.Unresolved) {
            uint256 merged = Math.min(yesOut, noOut);
            usdgOut = merged;
            yesReturned = yesOut - merged;
            noReturned = noOut - merged;
            collateralBalance -= merged;
        } else if (curOutcome == Outcome.Yes) {
            usdgOut = yesOut;
            collateralBalance -= usdgOut;
        } else if (curOutcome == Outcome.No) {
            usdgOut = noOut;
            collateralBalance -= usdgOut;
        } else {
            // Outcome.Invalid: 0.5 USDG per YES or NO share; floor keeps any 0.5 wei dust safely inside collateralBalance
            usdgOut = (yesOut + noOut) / 2;
            collateralBalance -= usdgOut;
        }

        if (usdgOut < minUsdgOut) revert SlippageExceeded(usdgOut, minUsdgOut);
        if (yesReturned < minYesOut) revert SlippageExceeded(yesReturned, minYesOut);
        if (noReturned < minNoOut) revert SlippageExceeded(noReturned, minNoOut);

        emit LiquidityRemoved(msg.sender, lpShares, usdgOut, yesReturned, noReturned, feesPaid);

        uint256 totalUsdgTransfer = usdgOut + feesPaid;
        if (totalUsdgTransfer > 0) {
            IERC20(_config.collateral).safeTransfer(msg.sender, totalUsdgTransfer);
        }
        if (yesReturned > 0) _mint(msg.sender, YES_ID, yesReturned, "");
        if (noReturned > 0) _mint(msg.sender, NO_ID, noReturned, "");
    }

    /// @notice Harvest accrued LP swap fees without removing liquidity.
    function claimLpFees() external nonReentrant returns (uint256 amount) {
        _settleLpFees(msg.sender);
        lpFeeDebt[msg.sender] = Math.mulDiv(lpBalanceOf[msg.sender], accFeePerShare, FEE_SCALE, Math.Rounding.Ceil);

        amount = claimableFees[msg.sender];
        if (amount == 0) revert NoClaimableFees();
        claimableFees[msg.sender] = 0;
        lpFeesBalance -= amount;

        emit LpFeesClaimed(msg.sender, amount);

        IERC20(_config.collateral).safeTransfer(msg.sender, amount);
    }

    /// @notice Buy `YES` (`buyYes == true`) or `NO` (`buyYes == false`) shares using USDG.
    function buy(bool buyYes, uint256 usdgIn, uint256 minSharesOut)
        external
        nonReentrant
        onlyOpen
        returns (uint256 sharesOut)
    {
        if (totalLpSupply == 0) revert PoolNotInitialized();
        if (usdgIn == 0) revert ZeroAmount();

        uint256 fee = Math.mulDiv(usdgIn, _config.feeBps, BPS_DENOMINATOR, Math.Rounding.Ceil);
        if (fee >= usdgIn) revert ZeroOutput();
        uint256 netIn = usdgIn - fee;

        (uint256 rOut, uint256 rIn) = buyYes ? (reserveYes, reserveNo) : (reserveNo, reserveYes);
        uint256 newRIn = rIn + netIn;
        uint256 newROut = Math.mulDiv(rOut, rIn, newRIn, Math.Rounding.Ceil);
        sharesOut = (rOut + netIn) - newROut;

        if (sharesOut == 0) revert ZeroOutput();
        if (sharesOut < minSharesOut) revert SlippageExceeded(sharesOut, minSharesOut);

        if (buyYes) {
            reserveYes = newROut;
            reserveNo = newRIn;
        } else {
            reserveNo = newROut;
            reserveYes = newRIn;
        }

        collateralBalance += netIn;
        _accrueFee(fee);

        emit SharesBought(msg.sender, buyYes, usdgIn, fee, sharesOut);

        IERC20(_config.collateral).safeTransferFrom(msg.sender, address(this), usdgIn);
        _mint(msg.sender, buyYes ? YES_ID : NO_ID, sharesOut, "");
    }

    /// @notice Sell `sharesIn` of `YES` (`sellYes == true`) or `NO` (`sellYes == false`) back to the pool for USDG.
    function sell(bool sellYes, uint256 sharesIn, uint256 minUsdgOut)
        external
        nonReentrant
        onlyOpen
        returns (uint256 usdgOut)
    {
        if (totalLpSupply == 0) revert PoolNotInitialized();
        if (sharesIn == 0) revert ZeroAmount();

        (uint256 rIn, uint256 rOut) = sellYes ? (reserveYes, reserveNo) : (reserveNo, reserveYes);
        uint256 grossOut = _computeSellGrossOut(rIn, rOut, sharesIn);
        if (grossOut == 0) revert ZeroOutput();

        uint256 fee = Math.mulDiv(grossOut, _config.feeBps, BPS_DENOMINATOR, Math.Rounding.Ceil);
        if (fee >= grossOut) revert ZeroOutput();
        usdgOut = grossOut - fee;
        if (usdgOut < minUsdgOut) revert SlippageExceeded(usdgOut, minUsdgOut);

        uint256 newRIn = rIn + sharesIn - grossOut;
        uint256 newROut = rOut - grossOut;

        if (sellYes) {
            reserveYes = newRIn;
            reserveNo = newROut;
        } else {
            reserveNo = newRIn;
            reserveYes = newROut;
        }

        collateralBalance -= grossOut;
        _accrueFee(fee);

        emit SharesSold(msg.sender, sellYes, sharesIn, fee, usdgOut);

        _burn(msg.sender, sellYes ? YES_ID : NO_ID, sharesIn);
        IERC20(_config.collateral).safeTransfer(msg.sender, usdgOut);
    }

    /// @notice Finalize market outcome. Exclusively callable once by the configured `resolver`.
    function resolve(Outcome finalOutcome, uint256 price, uint80 roundId) external override nonReentrant {
        if (msg.sender != _config.resolver) revert OnlyResolver();
        if (outcome != Outcome.Unresolved) revert MarketAlreadyResolved();
        if (finalOutcome == Outcome.Unresolved) revert InvalidOutcome();

        outcome = finalOutcome;
        settlementPrice = price;
        settlementRoundId = roundId;

        emit MarketResolved(finalOutcome, price, roundId);
    }

    /// @notice Redeem held outcome shares for USDG after market resolution.
    /// @dev Under `Outcome.Invalid`, only `payout * 2` shares are burned so an odd 1-wei remainder is never silently destroyed.
    function redeem() external nonReentrant returns (uint256 payout) {
        Outcome curOutcome = outcome;
        if (curOutcome == Outcome.Unresolved) revert MarketNotResolved();

        uint256 yesBal = balanceOf(msg.sender, YES_ID);
        uint256 noBal = balanceOf(msg.sender, NO_ID);

        uint256 yesBurn = 0;
        uint256 noBurn = 0;

        if (curOutcome == Outcome.Yes) {
            payout = yesBal;
            yesBurn = yesBal;
            noBurn = noBal;
        } else if (curOutcome == Outcome.No) {
            payout = noBal;
            yesBurn = yesBal;
            noBurn = noBal;
        } else {
            payout = (yesBal + noBal) / 2;
            uint256 sharesToBurn = payout * 2;
            yesBurn = Math.min(yesBal, sharesToBurn);
            noBurn = sharesToBurn - yesBurn;
        }

        if (payout == 0) revert NothingToRedeem();

        collateralBalance -= payout;

        emit Redeemed(msg.sender, yesBurn, noBurn, payout);

        if (yesBurn > 0 && noBurn > 0) {
            uint256[] memory ids = new uint256[](2);
            uint256[] memory amounts = new uint256[](2);
            ids[0] = YES_ID;
            ids[1] = NO_ID;
            amounts[0] = yesBurn;
            amounts[1] = noBurn;
            _burnBatch(msg.sender, ids, amounts);
        } else if (yesBurn > 0) {
            _burn(msg.sender, YES_ID, yesBurn);
        } else if (noBurn > 0) {
            _burn(msg.sender, NO_ID, noBurn);
        }

        IERC20(_config.collateral).safeTransfer(msg.sender, payout);
    }

    /// @dev Solves (rIn + sharesIn - x)(rOut - x) >= rIn * rOut for x < min(rOut, rIn + sharesIn),
    ///      rounding x DOWN so the AMM invariant k never decreases.
    function _computeSellGrossOut(uint256 rIn, uint256 rOut, uint256 sharesIn) internal pure returns (uint256) {
        if (rIn == 0 || rOut == 0 || sharesIn == 0) return 0;

        uint256 sumIn = rIn + sharesIn;
        uint256 b = sumIn + rOut;
        if (b > type(uint128).max) revert AmountOverflow();

        uint256 diff = sumIn >= rOut ? (sumIn - rOut) : (rOut - sumIn);
        // disc = diff^2 + 4 * rIn * rOut = b^2 - 4 * sharesIn * rOut <= b^2 < 2^256
        uint256 disc = diff * diff + 4 * rIn * rOut;
        uint256 root = Math.sqrt(disc, Math.Rounding.Ceil);
        if (root >= b) return 0;
        return (b - root) / 2;
    }

    function _accrueFee(uint256 fee) internal {
        if (fee == 0) return;
        lpFeesBalance += fee;
        accFeePerShare += Math.mulDiv(fee, FEE_SCALE, totalLpSupply, Math.Rounding.Floor);
    }

    function _settleLpFees(address account) internal {
        uint256 bal = lpBalanceOf[account];
        if (bal == 0) return;
        uint256 entitled = Math.mulDiv(bal, accFeePerShare, FEE_SCALE, Math.Rounding.Floor);
        if (entitled > lpFeeDebt[account]) {
            claimableFees[account] += entitled - lpFeeDebt[account];
        }
    }
}
