// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IClosingBellStylusPricer} from "./interfaces/IClosingBellStylusPricer.sol";

/// @title BlackScholesQuantPricer
/// @notice Deterministic fixed-point (SCALE = 1e12) Black-Scholes digital option pricer,
///         binary Greeks calculator, pin-risk dynamic LP fee advisor, and 40-step bisection
///         implied-volatility solver.
/// @dev Implements the exact `IClosingBellStylusPricer` ABI and bit-parity math of
///      `stylus-pricer/src/math.rs`. Deployed live on Robinhood Chain Testnet (46630) while
///      Arbitrum Security Council's `ArbWasm.activationGas() == type(uint64).max` pause is
///      active, enabling zero-downtime hot-swap to the compiled 12.9 KB Stylus Rust/WASM
///      engine the moment new Stylus activations resume.
contract BlackScholesQuantPricer is IClosingBellStylusPricer {
    int256 public constant SCALE = 1_000_000_000_000; // 1e12 fixed-point
    uint256 public constant SCALE_U = 1_000_000_000_000;
    uint256 public constant PROB_SCALE = 1_000_000; // 1e6 probability / Greeks output
    int256 public constant BPS_SCALE = 10_000;
    uint256 public constant SECONDS_PER_YEAR = 31_536_000; // 365 days

    int256 internal constant LN2 = 693_147_180_560;
    int256 internal constant SQRT2 = 1_414_213_562_373;
    int256 internal constant INV_SQRT2 = 707_106_781_187;
    int256 internal constant INV_SQRT_2PI = 398_942_280_401;

    // Abramowitz & Stegun 26.2.17 constants (max error < 7.5e-8)
    int256 internal constant AS_P = 231_641_900_000;
    int256 internal constant AS_B1 = 319_381_530_000;
    int256 internal constant AS_B2 = -356_563_782_000;
    int256 internal constant AS_B3 = 1_781_477_937_000;
    int256 internal constant AS_B4 = -1_821_255_978_000;
    int256 internal constant AS_B5 = 1_330_274_429_000;

    int256 public constant MIN_VOL_BPS = 100; // 1.00%
    int256 public constant MAX_VOL_BPS = 50_000; // 500.00%
    int256 public constant MIN_RATE_BPS = -2_000; // -20.00%
    int256 public constant MAX_RATE_BPS = 5_000; // +50.00%
    uint16 public constant BASE_FEE_BPS = 30;
    uint16 public constant MAX_SUGGESTED_FEE_BPS = 250;

    /// @notice `2` = EVM Solidity parity engine (matching `1` = Stylus Rust/WASM engine ABI & math).
    function engineVersion() external pure override returns (uint256) {
        return 2;
    }

    function _computeD2(
        uint256 spotE8,
        uint256 strikeE8,
        int256 tFp,
        int256 volFp,
        int256 rateFp
    ) internal pure returns (int256 d2, int256 volSqrtT) {
        volSqrtT = _mulFp(volFp, _sqrtFp(tFp));
        if (volSqrtT <= 0) return (0, 0);
        int256 ratioFp = _toInt(Math.mulDiv(spotE8, SCALE_U, strikeE8));
        int256 lnSk = _lnFp(ratioFp);
        int256 halfVol2 = _mulFp(volFp, volFp) / 2;
        d2 = _divFp(lnSk + _mulFp(rateFp - halfVol2, tFp), volSqrtT);
    }

    function fairProbability(
        uint256 spotE8,
        uint256 strikeE8,
        uint256 timeToExpirySec,
        uint256 volBps,
        int256 rateBps,
        bool isGreaterOrEqual
    ) public pure override returns (uint256 probE6) {
        if (spotE8 == 0 || strikeE8 == 0) return 0;
        if (timeToExpirySec == 0) {
            return (isGreaterOrEqual ? (spotE8 >= strikeE8) : (spotE8 < strikeE8)) ? PROB_SCALE : 0;
        }

        int256 tFp = _toInt(Math.mulDiv(timeToExpirySec, SCALE_U, SECONDS_PER_YEAR));
        if (tFp == 0) {
            return (isGreaterOrEqual ? (spotE8 >= strikeE8) : (spotE8 < strikeE8)) ? PROB_SCALE : 0;
        }

        int256 volFp = (_clamp(_toInt(volBps), MIN_VOL_BPS, MAX_VOL_BPS) * SCALE) / BPS_SCALE;
        int256 rateFp = (_clamp(rateBps, MIN_RATE_BPS, MAX_RATE_BPS) * SCALE) / BPS_SCALE;
        (int256 d2, int256 volSqrtT) = _computeD2(spotE8, strikeE8, tFp, volFp, rateFp);
        if (volSqrtT <= 0) {
            return (isGreaterOrEqual ? (spotE8 >= strikeE8) : (spotE8 < strikeE8)) ? PROB_SCALE : 0;
        }

        int256 pFp = isGreaterOrEqual ? _normCdfFp(d2) : _normCdfFp(-d2);
        int256 rounded = (pFp + 500_000) / 1_000_000;
        if (rounded <= 0) return 0;
        if (uint256(rounded) >= PROB_SCALE) return PROB_SCALE;
        return uint256(rounded);
    }

    struct BsInput {
        uint256 spotE8;
        uint256 strikeE8;
        uint256 timeToExpirySec;
        uint256 volBps;
        int256 rateBps;
        bool isGreaterOrEqual;
    }

    function binaryGreeks(
        uint256 spotE8,
        uint256 strikeE8,
        uint256 timeToExpirySec,
        uint256 volBps,
        int256 rateBps,
        bool isGreaterOrEqual
    )
        external
        pure
        override
        returns (uint256 probE6, int256 deltaE6, int256 gammaE6, int256 vegaE6, uint16 suggestedFeeBps)
    {
        return _binaryGreeks(
            BsInput({
                spotE8: spotE8,
                strikeE8: strikeE8,
                timeToExpirySec: timeToExpirySec,
                volBps: volBps,
                rateBps: rateBps,
                isGreaterOrEqual: isGreaterOrEqual
            })
        );
    }

    function _binaryGreeks(BsInput memory p)
        internal
        pure
        returns (uint256 probE6, int256 deltaE6, int256 gammaE6, int256 vegaE6, uint16 suggestedFeeBps)
    {
        if (p.spotE8 == 0 || p.strikeE8 == 0) {
            return (0, 0, 0, 0, BASE_FEE_BPS);
        }
        if (p.timeToExpirySec == 0) {
            bool yes = p.isGreaterOrEqual ? (p.spotE8 >= p.strikeE8) : (p.spotE8 < p.strikeE8);
            return (yes ? PROB_SCALE : 0, 0, 0, 0, MAX_SUGGESTED_FEE_BPS);
        }

        int256 tFp = _toInt(Math.mulDiv(p.timeToExpirySec, SCALE_U, SECONDS_PER_YEAR));
        int256 volFp = (_clamp(_toInt(p.volBps), MIN_VOL_BPS, MAX_VOL_BPS) * SCALE) / BPS_SCALE;
        int256 rateFp = (_clamp(p.rateBps, MIN_RATE_BPS, MAX_RATE_BPS) * SCALE) / BPS_SCALE;
        (int256 d2, int256 volSqrtT) = _computeD2(p.spotE8, p.strikeE8, tFp, volFp, rateFp);

        if (tFp == 0 || volSqrtT <= 0) {
            bool yes = p.isGreaterOrEqual ? (p.spotE8 >= p.strikeE8) : (p.spotE8 < p.strikeE8);
            return (yes ? PROB_SCALE : 0, 0, 0, 0, MAX_SUGGESTED_FEE_BPS);
        }

        {
            int256 pFp = p.isGreaterOrEqual ? _normCdfFp(d2) : _normCdfFp(-d2);
            int256 rounded = (pFp + 500_000) / 1_000_000;
            probE6 = rounded <= 0 ? 0 : (uint256(rounded) >= PROB_SCALE ? PROB_SCALE : uint256(rounded));
        }

        GreeksCtx memory ctx = GreeksCtx({
            spotFp: _toInt(p.spotE8) * 10_000,
            d2: d2,
            volFp: volFp,
            volSqrtT: volSqrtT,
            isGreaterOrEqual: p.isGreaterOrEqual
        });
        (deltaE6, gammaE6, vegaE6, suggestedFeeBps) = _computeGreeksAndFee(ctx);
    }

    struct GreeksCtx {
        int256 spotFp;
        int256 d2;
        int256 volFp;
        int256 volSqrtT;
        bool isGreaterOrEqual;
    }

    function _computeGreeksAndFee(GreeksCtx memory c)
        internal
        pure
        returns (int256 deltaE6, int256 gammaE6, int256 vegaE6, uint16 suggestedFeeBps)
    {
        int256 pdf = _normPdfFp(c.d2);
        if (pdf == 0) {
            return (0, 0, 0, BASE_FEE_BPS);
        }
        int256 spotSensFp = _divFp(pdf, c.volSqrtT);
        suggestedFeeBps = _pinRiskFeeBps(spotSensFp);

        int256 d1 = c.d2 + c.volSqrtT;
        int256 sign = c.isGreaterOrEqual ? int256(1) : int256(-1);
        int256 deltaFp = _divFp(spotSensFp, c.spotFp);

        // Delta per $1 move (1e6), Gamma per $1^2 (1e6), Vega per +1% IV (1e6)
        deltaE6 = _clampI64((sign * deltaFp) / 1_000_000);
        gammaE6 = _clampI64((-sign * _divFp(_mulFp(deltaFp, d1), _mulFp(c.spotFp, c.volSqrtT))) / 1_000_000);
        vegaE6 = _clampI64((-sign * _divFp(_mulFp(pdf, d1), c.volFp) / 100) / 1_000_000);
    }

    function _clampI64(int256 v) internal pure returns (int256) {
        if (v < int256(type(int64).min)) return int256(type(int64).min);
        if (v > int256(type(int64).max)) return int256(type(int64).max);
        return v;
    }

    function _pinRiskFeeBps(int256 spotSensFp) internal pure returns (uint16) {
        int256 threshold = (SCALE * 3) / 2;
        if (spotSensFp <= threshold) return BASE_FEE_BPS;
        int256 surcharge = ((spotSensFp - threshold) * 18) / SCALE;
        int256 maxAdd = int256(uint256(MAX_SUGGESTED_FEE_BPS - BASE_FEE_BPS));
        if (surcharge > maxAdd) surcharge = maxAdd;
        // forge-lint: disable-next-line(unsafe-typecast)
        return BASE_FEE_BPS + uint16(uint256(surcharge));
    }

    function impliedVolatility(
        uint256 marketProbE6,
        uint256 spotE8,
        uint256 strikeE8,
        uint256 timeToExpirySec,
        int256 rateBps,
        bool isGreaterOrEqual
    ) external pure override returns (uint256 volBps, bool solvable) {
        return _impliedVolatility(
            marketProbE6,
            BsInput({
                spotE8: spotE8,
                strikeE8: strikeE8,
                timeToExpirySec: timeToExpirySec,
                volBps: 0,
                rateBps: rateBps,
                isGreaterOrEqual: isGreaterOrEqual
            })
        );
    }

    function _impliedVolatility(uint256 marketProbE6, BsInput memory p)
        internal
        pure
        returns (uint256 volBps, bool solvable)
    {
        if (
            p.spotE8 == 0 || p.strikeE8 == 0 || p.timeToExpirySec == 0 || marketProbE6 == 0
                || marketProbE6 >= PROB_SCALE
        ) {
            return (0, false);
        }

        uint256 targetCallE6 = p.isGreaterOrEqual ? marketProbE6 : (PROB_SCALE - marketProbE6);
        (uint256 lo, uint256 hi, bool increasing, bool found) = _findIvBracket(targetCallE6, p);
        if (!found) return (0, false);

        for (uint256 i = 0; i < 40; i++) {
            if (hi <= lo + 1) break;
            uint256 mid = lo + (hi - lo) / 2;
            uint256 pMid = fairProbability(p.spotE8, p.strikeE8, p.timeToExpirySec, mid, p.rateBps, true);
            if (increasing) {
                if (pMid < targetCallE6) {
                    lo = mid;
                } else {
                    hi = mid;
                }
            } else {
                if (pMid > targetCallE6) {
                    lo = mid;
                } else {
                    hi = mid;
                }
            }
        }

        uint256 pLoF = fairProbability(p.spotE8, p.strikeE8, p.timeToExpirySec, lo, p.rateBps, true);
        uint256 pHiF = fairProbability(p.spotE8, p.strikeE8, p.timeToExpirySec, hi, p.rateBps, true);
        uint256 dLo = targetCallE6 >= pLoF ? (targetCallE6 - pLoF) : (pLoF - targetCallE6);
        uint256 dHi = targetCallE6 >= pHiF ? (targetCallE6 - pHiF) : (pHiF - targetCallE6);
        return (dLo <= dHi ? lo : hi, true);
    }

    function _callProb(BsInput memory p, uint256 volBps) internal pure returns (uint256) {
        return fairProbability(p.spotE8, p.strikeE8, p.timeToExpirySec, volBps, p.rateBps, true);
    }

    function _findIvBracket(uint256 targetCallE6, BsInput memory p)
        internal
        pure
        returns (uint256 lo, uint256 hi, bool increasing, bool found)
    {
        int256 tFp = _toInt(Math.mulDiv(p.timeToExpirySec, SCALE_U, SECONDS_PER_YEAR));
        if (tFp == 0) return (0, 0, false, false);

        int256 a;
        {
            int256 rateFp = (_clamp(p.rateBps, MIN_RATE_BPS, MAX_RATE_BPS) * SCALE) / BPS_SCALE;
            a = _lnFp(_toInt(Math.mulDiv(p.spotE8, SCALE_U, p.strikeE8))) + _mulFp(rateFp, tFp);
        }

        uint256 minVol = uint256(MIN_VOL_BPS);
        uint256 maxVol = uint256(MAX_VOL_BPS);

        if (a >= 0) {
            if (targetCallE6 <= _callProb(p, minVol) && targetCallE6 >= _callProb(p, maxVol)) {
                return (minVol, maxVol, false, true);
            }
            return (0, 0, false, false);
        }

        int256 sigmaStarFp = _sqrtFp(_divFp(-2 * a, tFp));
        uint256 sigmaStarBps = sigmaStarFp > 0 ? uint256((sigmaStarFp * BPS_SCALE) / SCALE) : 0;

        // 1) Principal increasing branch [minVol, min(maxVol, sigmaStarBps)]
        if (sigmaStarBps > minVol) {
            uint256 leftHi = sigmaStarBps < maxVol ? sigmaStarBps : maxVol;
            if (targetCallE6 >= _callProb(p, minVol) && targetCallE6 <= _callProb(p, leftHi)) {
                return (minVol, leftHi, true, true);
            }
        }

        // 2) Fallback decreasing right branch [max(minVol, sigmaStarBps), maxVol]
        if (sigmaStarBps < maxVol) {
            uint256 rightLo = sigmaStarBps > minVol ? sigmaStarBps : minVol;
            if (targetCallE6 <= _callProb(p, rightLo) && targetCallE6 >= _callProb(p, maxVol)) {
                return (rightLo, maxVol, false, true);
            }
        }

        return (0, 0, false, false);
    }

    // -------------------------------------------------------------------------
    // Deterministic Fixed-Point Primitives (exact parity with Rust Stylus math)
    // -------------------------------------------------------------------------

    function _toInt(uint256 v) internal pure returns (int256) {
        if (v > uint256(type(int256).max) / 1e18) {
            return type(int256).max / 1e18;
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        return int256(v);
    }

    function _clamp(int256 v, int256 lo, int256 hi) internal pure returns (int256) {
        if (v < lo) return lo;
        if (v > hi) return hi;
        return v;
    }

    function _mulFp(int256 a, int256 b) internal pure returns (int256) {
        return (a * b) / SCALE;
    }

    function _divFp(int256 a, int256 b) internal pure returns (int256) {
        if (a == 0 || b == 0) return 0;
        return (a * SCALE) / b;
    }

    function _sqrtFp(int256 x) internal pure returns (int256) {
        if (x <= 0) return 0;
        // forge-lint: disable-next-line(unsafe-typecast)
        return int256(Math.sqrt(uint256(x) * SCALE_U));
    }

    function _lnFp(int256 x) internal pure returns (int256) {
        if (x <= 0) return -30 * SCALE;
        int256 k = 0;
        while (x > SQRT2) {
            x = x / 2;
            k += 1;
        }
        while (x < INV_SQRT2) {
            x = x * 2;
            k -= 1;
        }
        int256 u = _divFp(x - SCALE, x + SCALE);
        int256 u2 = _mulFp(u, u);
        int256 term = u;
        int256 sum = u;
        term = _mulFp(term, u2);
        sum += term / 3;
        term = _mulFp(term, u2);
        sum += term / 5;
        term = _mulFp(term, u2);
        sum += term / 7;
        term = _mulFp(term, u2);
        sum += term / 9;
        term = _mulFp(term, u2);
        sum += term / 11;
        term = _mulFp(term, u2);
        sum += term / 13;
        return (sum * 2) + (k * LN2);
    }

    function _expFp(int256 x) internal pure returns (int256) {
        if (x <= -28 * SCALE) return 0;
        if (x >= 28 * SCALE) return type(int256).max / 1e18;
        int256 k = x >= 0 ? (x + LN2 / 2) / LN2 : (x - LN2 / 2) / LN2;
        int256 r = x - (k * LN2);

        int256 sum = SCALE;
        int256 term = SCALE;
        for (int256 n = 1; n <= 11; n++) {
            term = _mulFp(term, r) / n;
            sum += term;
        }

        if (k >= 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            return sum * int256(1 << uint256(k));
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 shift = uint256(-k);
        if (shift >= 120) return 0;
        // forge-lint: disable-next-line(unsafe-typecast)
        return sum / int256(1 << shift);
    }

    function _normPdfFp(int256 z) internal pure returns (int256) {
        int256 az = z >= 0 ? z : -z;
        if (az >= 8 * SCALE) return 0;
        int256 halfZ2 = _mulFp(az, az) / 2;
        return _mulFp(INV_SQRT_2PI, _expFp(-halfZ2));
    }

    function _normCdfFp(int256 z) internal pure returns (int256) {
        int256 az = z >= 0 ? z : -z;
        if (az >= 8 * SCALE) return z >= 0 ? SCALE : int256(0);
        int256 t = _divFp(SCALE, SCALE + _mulFp(AS_P, az));

        int256 poly = _mulFp(AS_B5, t) + AS_B4;
        poly = _mulFp(poly, t) + AS_B3;
        poly = _mulFp(poly, t) + AS_B2;
        poly = _mulFp(poly, t) + AS_B1;
        poly = _mulFp(poly, t);

        int256 tail = _mulFp(_normPdfFp(az), poly);
        if (tail < 0) tail = 0;
        if (tail > SCALE) tail = SCALE;
        return z >= 0 ? (SCALE - tail) : tail;
    }
}
