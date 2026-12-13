//! Deterministic fixed-point (SCALE = 1e12) Black-Scholes digital option math engine.
//!
//! Strictly avoids IEEE-754 floating-point instructions (`f32`/`f64`), ensuring 100%
//! compliance with Arbitrum Stylus / Nitro WASM determinism rules across all validators.

pub const SCALE: i128 = 1_000_000_000_000; // 1e12 fixed-point scale
pub const SCALE_U128: u128 = 1_000_000_000_000;
pub const PROB_SCALE: i128 = 1_000_000; // 1e6 probability / Greeks output scale
pub const BPS_SCALE: i128 = 10_000;
pub const SECONDS_PER_YEAR: i128 = 31_536_000; // 365 days

const LN2: i128 = 693_147_180_560; // ln(2) * 1e12
const SQRT2: i128 = 1_414_213_562_373; // sqrt(2) * 1e12
const INV_SQRT2: i128 = 707_106_781_187; // 1/sqrt(2) * 1e12
const INV_SQRT_2PI: i128 = 398_942_280_401; // 1/sqrt(2*pi) * 1e12

// Abramowitz & Stegun 26.2.17 constants for normal CDF (max error < 7.5e-8)
const AS_P: i128 = 231_641_900_000; // 0.2316419 * 1e12
const AS_B1: i128 = 319_381_530_000; // 0.319381530 * 1e12
const AS_B2: i128 = -356_563_782_000; // -0.356563782 * 1e12
const AS_B3: i128 = 1_781_477_937_000; // 1.781477937 * 1e12
const AS_B4: i128 = -1_821_255_978_000; // -1.821255978 * 1e12
const AS_B5: i128 = 1_330_274_429_000; // 1.330274429 * 1e12

pub const MIN_VOL_BPS: i128 = 100; // 1.00% annualized vol
pub const MAX_VOL_BPS: i128 = 50_000; // 500.00% annualized vol
pub const MIN_RATE_BPS: i128 = -2_000; // -20.00%
pub const MAX_RATE_BPS: i128 = 5_000; // +50.00%
pub const BASE_FEE_BPS: u16 = 30; // 0.30% baseline LP fee
pub const MAX_SUGGESTED_FEE_BPS: u16 = 250; // 2.50% pin-risk cap

/// Exact integer square root via Newton-Raphson.
#[inline]
pub fn isqrt_u128(n: u128) -> u128 {
    if n < 2 {
        return n;
    }
    let shift = (128 - n.leading_zeros()).div_ceil(2);
    let mut x = 1u128 << shift;
    loop {
        let y = (x + n / x) >> 1;
        if y >= x {
            return x;
        }
        x = y;
    }
}

/// Safe signed fixed-point multiply `(a * b) / SCALE` with rounding toward zero.
/// Uses full 256-bit widening via split high/low multiplication to avoid i128 overflow.
#[inline]
pub fn mul_fp(a: i128, b: i128) -> i128 {
    if a == 0 || b == 0 {
        return 0;
    }
    let neg = (a < 0) ^ (b < 0);
    let ua = a.unsigned_abs();
    let ub = b.unsigned_abs();
    let res = mul_div_u128(ua, ub, SCALE_U128);
    let clamped = if res > i128::MAX as u128 {
        i128::MAX
    } else {
        res as i128
    };
    if neg {
        -clamped
    } else {
        clamped
    }
}

/// Safe signed fixed-point divide `(a * SCALE) / b`.
#[inline]
pub fn div_fp(a: i128, b: i128) -> i128 {
    if a == 0 || b == 0 {
        return 0;
    }
    let neg = (a < 0) ^ (b < 0);
    let ua = a.unsigned_abs();
    let ub = b.unsigned_abs();
    let res = mul_div_u128(ua, SCALE_U128, ub);
    let clamped = if res > i128::MAX as u128 {
        i128::MAX
    } else {
        res as i128
    };
    if neg {
        -clamped
    } else {
        clamped
    }
}

/// Exact `floor(a * b / d)` without overflowing `u128` using 256-bit intermediate product.
pub fn mul_div_u128(a: u128, b: u128, d: u128) -> u128 {
    debug_assert!(d > 0);
    if let Some(prod) = a.checked_mul(b) {
        return prod / d;
    }
    // 128x128 -> 256-bit product (hi, lo)
    let a_lo = a as u64 as u128;
    let a_hi = a >> 64;
    let b_lo = b as u64 as u128;
    let b_hi = b >> 64;

    let p0 = a_lo * b_lo;
    let p1 = a_lo * b_hi;
    let p2 = a_hi * b_lo;
    let p3 = a_hi * b_hi;

    let mid = (p0 >> 64) + (p1 as u64 as u128) + (p2 as u64 as u128);
    let lo = (p0 as u64 as u128) | ((mid as u64 as u128) << 64);
    let hi = p3 + (p1 >> 64) + (p2 >> 64) + (mid >> 64);

    if hi >= d {
        return u128::MAX;
    }
    // Binary long division of 256-bit (hi, lo) by 128-bit d.
    let mut rem = hi;
    let mut quot = 0u128;
    for i in (0..128).rev() {
        let bit = (lo >> i) & 1;
        let carry = rem >> 127;
        rem = (rem << 1) | bit;
        if carry != 0 || rem >= d {
            rem = rem.wrapping_sub(d);
            quot |= 1u128 << i;
        }
    }
    quot
}

/// Fixed-point square root for `x >= 0` (scaled by `1e12`).
#[inline]
pub fn sqrt_fp(x: i128) -> i128 {
    if x <= 0 {
        return 0;
    }
    let ux = x as u128;
    if let Some(prod) = ux.checked_mul(SCALE_U128) {
        isqrt_u128(prod) as i128
    } else {
        // Fallback for very large x: sqrt(x * 1e12) = sqrt(x) * 1e6
        (isqrt_u128(ux) * 1_000_000) as i128
    }
}

/// Natural logarithm `ln(x / SCALE) * SCALE` for `x > 0`.
/// Range-reduces `x` into `[1/sqrt(2), sqrt(2)]` and evaluates the atanh series to 13th order.
/// Returns `-30 * SCALE` for `x <= 0` (exact parity with Solidity `BlackScholesQuantPricer._lnFp`).
pub fn ln_fp(mut x: i128) -> i128 {
    if x <= 0 {
        return -30 * SCALE;
    }
    let mut k: i128 = 0;
    while x > SQRT2 {
        x >>= 1;
        k += 1;
    }
    while x < INV_SQRT2 {
        x <<= 1;
        k -= 1;
    }
    // u = (x - 1) / (x + 1), |u| <= 0.17157
    let u = div_fp(x - SCALE, x + SCALE);
    let u2 = mul_fp(u, u);
    let mut term = u;
    let mut sum = u;
    // Odd powers 3, 5, 7, 9, 11, 13 -> accuracy < 1e-12
    for denom in [3i128, 5, 7, 9, 11, 13] {
        term = mul_fp(term, u2);
        sum += term / denom;
    }
    (sum << 1) + k * LN2
}

/// Exponential `exp(x / SCALE) * SCALE`.
/// Safely saturates to 0 for `x <= -28 * SCALE` (since `e^-28 < 1e-12`).
pub fn exp_fp(x: i128) -> i128 {
    if x <= -28 * SCALE {
        return 0;
    }
    if x >= 28 * SCALE {
        return i128::MAX / 4;
    }
    // Range reduction: x = k * ln(2) + r, |r| <= ln(2)/2
    let k = if x >= 0 {
        (x + LN2 / 2) / LN2
    } else {
        (x - LN2 / 2) / LN2
    };
    let r = x - k * LN2;

    // 11-term Taylor series for exp(r)
    let mut sum = SCALE;
    let mut term = SCALE;
    for n in 1..=11i128 {
        term = mul_fp(term, r) / n;
        sum += term;
    }

    if k >= 0 {
        let shift = k as u32;
        if shift >= 60 {
            return i128::MAX / 4;
        }
        sum.saturating_mul(1i128 << shift)
    } else {
        let shift = (-k) as u32;
        if shift >= 120 {
            0
        } else {
            sum >> shift
        }
    }
}

/// Standard normal probability density function `phi(z) * SCALE`.
pub fn norm_pdf_fp(z: i128) -> i128 {
    let az = z.abs();
    if az >= 8 * SCALE {
        return 0;
    }
    let half_z2 = mul_fp(az, az) >> 1;
    let e = exp_fp(-half_z2);
    mul_fp(INV_SQRT_2PI, e)
}

/// Standard normal cumulative distribution function `Phi(z) * SCALE`.
/// Abramowitz & Stegun 26.2.17 rational polynomial approximation (max error < 7.5e-8).
pub fn norm_cdf_fp(z: i128) -> i128 {
    let az = z.abs();
    if az >= 8 * SCALE {
        return if z >= 0 { SCALE } else { 0 };
    }
    let denom = SCALE + mul_fp(AS_P, az);
    let t = div_fp(SCALE, denom);

    // Horner evaluation: ((((b5*t + b4)*t + b3)*t + b2)*t + b1)*t
    let mut poly = mul_fp(AS_B5, t) + AS_B4;
    poly = mul_fp(poly, t) + AS_B3;
    poly = mul_fp(poly, t) + AS_B2;
    poly = mul_fp(poly, t) + AS_B1;
    poly = mul_fp(poly, t);

    let pdf = norm_pdf_fp(az);
    let tail = mul_fp(pdf, poly).clamp(0, SCALE);
    if z >= 0 {
        (SCALE - tail).clamp(0, SCALE)
    } else {
        tail
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BinaryGreeksOutput {
    pub prob_e6: u64,
    pub delta_e6: i64,
    pub gamma_e6: i64,
    pub vega_e6: i64,
    pub suggested_fee_bps: u16,
}

/// Core Black-Scholes digital option fair probability (scaled 1e6).
pub fn bs_fair_probability(
    spot_e8: u128,
    strike_e8: u128,
    time_to_expiry_sec: u128,
    vol_bps: u128,
    rate_bps: i128,
    is_greater_or_equal: bool,
) -> u64 {
    if spot_e8 == 0 || strike_e8 == 0 {
        return 0;
    }
    if time_to_expiry_sec == 0 {
        let yes = if is_greater_or_equal {
            spot_e8 >= strike_e8
        } else {
            spot_e8 < strike_e8
        };
        return if yes { PROB_SCALE as u64 } else { 0 };
    }

    let vol_clamped = (vol_bps.min(MAX_VOL_BPS as u128) as i128).clamp(MIN_VOL_BPS, MAX_VOL_BPS);
    let rate_clamped = rate_bps.clamp(MIN_RATE_BPS, MAX_RATE_BPS);

    let t_fp = mul_div_u128(time_to_expiry_sec, SCALE_U128, SECONDS_PER_YEAR as u128)
        .min((i128::MAX / 1_000_000) as u128) as i128;
    if t_fp == 0 {
        let yes = if is_greater_or_equal {
            spot_e8 >= strike_e8
        } else {
            spot_e8 < strike_e8
        };
        return if yes { PROB_SCALE as u64 } else { 0 };
    }

    let vol_fp = (vol_clamped * SCALE) / BPS_SCALE;
    let rate_fp = (rate_clamped * SCALE) / BPS_SCALE;
    let sqrt_t = sqrt_fp(t_fp);
    let vol_sqrt_t = mul_fp(vol_fp, sqrt_t);
    if vol_sqrt_t <= 0 {
        let yes = if is_greater_or_equal {
            spot_e8 >= strike_e8
        } else {
            spot_e8 < strike_e8
        };
        return if yes { PROB_SCALE as u64 } else { 0 };
    }

    let ratio_fp = mul_div_u128(spot_e8, SCALE_U128, strike_e8)
        .min((i128::MAX / 4) as u128) as i128;
    let ln_sk = ln_fp(ratio_fp);
    let half_vol2 = mul_fp(vol_fp, vol_fp) >> 1;
    let drift = mul_fp(rate_fp - half_vol2, t_fp);
    let d2 = div_fp(ln_sk + drift, vol_sqrt_t);

    let p_fp = if is_greater_or_equal {
        norm_cdf_fp(d2)
    } else {
        norm_cdf_fp(-d2)
    };

    // Convert 1e12 -> 1e6 with half-up rounding
    let rounded = (p_fp + 500_000) / 1_000_000;
    rounded.clamp(0, PROB_SCALE) as u64
}

/// Core Black-Scholes digital option fair probability, Greeks, and pin-risk dynamic LP fee.
pub fn bs_binary_greeks(
    spot_e8: u128,
    strike_e8: u128,
    time_to_expiry_sec: u128,
    vol_bps: u128,
    rate_bps: i128,
    is_greater_or_equal: bool,
) -> BinaryGreeksOutput {
    if spot_e8 == 0 || strike_e8 == 0 {
        return BinaryGreeksOutput {
            prob_e6: 0,
            delta_e6: 0,
            gamma_e6: 0,
            vega_e6: 0,
            suggested_fee_bps: BASE_FEE_BPS,
        };
    }

    if time_to_expiry_sec == 0 {
        let yes = if is_greater_or_equal {
            spot_e8 >= strike_e8
        } else {
            spot_e8 < strike_e8
        };
        return BinaryGreeksOutput {
            prob_e6: if yes { PROB_SCALE as u64 } else { 0 },
            delta_e6: 0,
            gamma_e6: 0,
            vega_e6: 0,
            suggested_fee_bps: MAX_SUGGESTED_FEE_BPS,
        };
    }

    let vol_clamped = (vol_bps.min(MAX_VOL_BPS as u128) as i128).clamp(MIN_VOL_BPS, MAX_VOL_BPS);
    let rate_clamped = rate_bps.clamp(MIN_RATE_BPS, MAX_RATE_BPS);
    let t_fp = mul_div_u128(time_to_expiry_sec, SCALE_U128, SECONDS_PER_YEAR as u128)
        .min((i128::MAX / 1_000_000) as u128) as i128;
    let vol_fp = (vol_clamped * SCALE) / BPS_SCALE;
    let rate_fp = (rate_clamped * SCALE) / BPS_SCALE;
    let sqrt_t = sqrt_fp(t_fp);
    let vol_sqrt_t = mul_fp(vol_fp, sqrt_t);

    if t_fp == 0 || vol_sqrt_t <= 0 {
        return BinaryGreeksOutput {
            prob_e6: bs_fair_probability(
                spot_e8,
                strike_e8,
                time_to_expiry_sec,
                vol_bps,
                rate_bps,
                is_greater_or_equal,
            ),
            delta_e6: 0,
            gamma_e6: 0,
            vega_e6: 0,
            suggested_fee_bps: MAX_SUGGESTED_FEE_BPS,
        };
    }

    let spot_fp = (spot_e8.min((i128::MAX / 10_000) as u128) as i128).saturating_mul(10_000); // 1e8 -> 1e12 USD
    let ratio_fp = mul_div_u128(spot_e8, SCALE_U128, strike_e8)
        .min((i128::MAX / 4) as u128) as i128;
    let ln_sk = ln_fp(ratio_fp);
    let half_vol2 = mul_fp(vol_fp, vol_fp) >> 1;
    let d2 = div_fp(ln_sk + mul_fp(rate_fp - half_vol2, t_fp), vol_sqrt_t);
    let d1 = d2 + vol_sqrt_t;

    let pdf = norm_pdf_fp(d2);
    let p_fp = if is_greater_or_equal {
        norm_cdf_fp(d2)
    } else {
        norm_cdf_fp(-d2)
    };
    let prob_e6 = ((p_fp + 500_000) / 1_000_000).clamp(0, PROB_SCALE) as u64;

    let sign: i128 = if is_greater_or_equal { 1 } else { -1 };

    // Dollar-normalized sensitivity: S * |Delta| = phi(d2) / (sigma * sqrt(T))
    // Measures probability change per 100% spot move (so /100 = prob change per 1% spot move).
    let spot_sensitivity_fp = div_fp(pdf, vol_sqrt_t);

    // Delta per $1 move (in 1e12): sign * phi(d2) / (S * sigma * sqrt(T))
    let delta_fp = sign * div_fp(spot_sensitivity_fp, spot_fp);
    // Gamma per $1^2 move (in 1e12): -sign * (phi(d2) / (S * sigma * sqrt(T))) * d1 / (S * sigma * sqrt(T))
    let gamma_fp = -sign * div_fp(mul_fp(div_fp(spot_sensitivity_fp, spot_fp), d1), mul_fp(spot_fp, vol_sqrt_t));
    // Vega per +1% (+0.01) vol move (in 1e12): -sign * 0.01 * phi(d2) * d1 / sigma
    let vega_fp = -sign * div_fp(mul_fp(pdf, d1), vol_fp) / 100;

    // Pin-risk dynamic LP fee recommendation:
    // Baseline 30 bps + surcharge when 1% spot move shifts binary probability by >1.5%.
    // When spot_sensitivity_fp == 1.5*SCALE, surcharge = 0. Each +1.0*SCALE above adds +18 bps, capped at 250 bps.
    let excess_sens = (spot_sensitivity_fp - (SCALE * 3) / 2).max(0);
    let surcharge_bps = ((excess_sens * 18) / SCALE).min((MAX_SUGGESTED_FEE_BPS - BASE_FEE_BPS) as i128) as u16;
    let suggested_fee_bps = BASE_FEE_BPS.saturating_add(surcharge_bps).min(MAX_SUGGESTED_FEE_BPS);

    BinaryGreeksOutput {
        prob_e6,
        delta_e6: (delta_fp / 1_000_000).clamp(i64::MIN as i128, i64::MAX as i128) as i64,
        gamma_e6: (gamma_fp / 1_000_000).clamp(i64::MIN as i128, i64::MAX as i128) as i64,
        vega_e6: (vega_fp / 1_000_000).clamp(i64::MIN as i128, i64::MAX as i128) as i64,
        suggested_fee_bps,
    }
}

/// Invert a live FPMM YES probability into Black-Scholes implied annualized volatility (bps).
///
/// Properly accounts for the analytic non-monotonicity of digital option `d2(sigma)`:
/// - Let `a = ln(S/K) + r*T`.
/// - If `a >= 0`: `d2(sigma)` is strictly decreasing for all `sigma > 0` (unique monotone root).
/// - If `a < 0`: `d2(sigma)` peaks at `sigma* = sqrt(-2*a / T)`. On `(0, sigma*]`, `d2(sigma)` is
///   strictly increasing up to `d2(sigma*) = -sqrt(-2*a)`. If the market probability exceeds this
///   risk-neutral Black-Scholes ceiling (e.g., positive jump/earnings drift), returns `(0, false)`.
pub fn bs_implied_volatility_bps(
    market_prob_e6: u128,
    spot_e8: u128,
    strike_e8: u128,
    time_to_expiry_sec: u128,
    rate_bps: i128,
    is_greater_or_equal: bool,
) -> (u64, bool) {
    if spot_e8 == 0
        || strike_e8 == 0
        || time_to_expiry_sec == 0
        || market_prob_e6 == 0
        || market_prob_e6 >= PROB_SCALE as u128
    {
        return (0, false);
    }

    let target_call_e6: u64 = if is_greater_or_equal {
        market_prob_e6 as u64
    } else {
        (PROB_SCALE as u128 - market_prob_e6) as u64
    };

    let rate_clamped = rate_bps.clamp(MIN_RATE_BPS, MAX_RATE_BPS);
    let t_fp = mul_div_u128(time_to_expiry_sec, SCALE_U128, SECONDS_PER_YEAR as u128)
        .min((i128::MAX / 1_000_000) as u128) as i128;
    if t_fp == 0 {
        return (0, false);
    }
    let rate_fp = (rate_clamped * SCALE) / BPS_SCALE;
    let ratio_fp = mul_div_u128(spot_e8, SCALE_U128, strike_e8)
        .min((i128::MAX / 4) as u128) as i128;
    let a = ln_fp(ratio_fp) + mul_fp(rate_fp, t_fp);

    let min_vol = MIN_VOL_BPS as u128;
    let max_vol = MAX_VOL_BPS as u128;

    let mut lo = min_vol;
    let mut hi = max_vol;
    let mut increasing = false;
    let mut found_bracket = false;

    if a >= 0 {
        // Call probability strictly decreases across [min_vol, max_vol]
        let p_lo = bs_fair_probability(spot_e8, strike_e8, time_to_expiry_sec, lo, rate_bps, true);
        let p_hi = bs_fair_probability(spot_e8, strike_e8, time_to_expiry_sec, hi, rate_bps, true);
        if target_call_e6 <= p_lo && target_call_e6 >= p_hi {
            increasing = false;
            found_bracket = true;
        }
    } else {
        // Call probability rises on [min_vol, sigma_star] and falls on [max(min_vol, sigma_star), max_vol]
        let sigma_star_fp = sqrt_fp(div_fp((-2i128).saturating_mul(a), t_fp));
        let sigma_star_bps = ((sigma_star_fp.saturating_mul(BPS_SCALE)) / SCALE).max(0) as u128;

        // 1) Try increasing left branch [min_vol, min(max_vol, sigma_star_bps)]
        if sigma_star_bps > min_vol {
            let left_hi = max_vol.min(sigma_star_bps);
            let p_l = bs_fair_probability(spot_e8, strike_e8, time_to_expiry_sec, min_vol, rate_bps, true);
            let p_r = bs_fair_probability(spot_e8, strike_e8, time_to_expiry_sec, left_hi, rate_bps, true);
            if target_call_e6 >= p_l && target_call_e6 <= p_r {
                lo = min_vol;
                hi = left_hi;
                increasing = true;
                found_bracket = true;
            }
        }

        // 2) Fallback to decreasing right branch [max(min_vol, sigma_star_bps), max_vol]
        // Captures valid near-forward-ATM equity volatilities when sigma_star is tiny (e.g. 2.25% IV).
        if !found_bracket && sigma_star_bps < max_vol {
            let right_lo = min_vol.max(sigma_star_bps);
            let p_l = bs_fair_probability(spot_e8, strike_e8, time_to_expiry_sec, right_lo, rate_bps, true);
            let p_r = bs_fair_probability(spot_e8, strike_e8, time_to_expiry_sec, max_vol, rate_bps, true);
            if target_call_e6 <= p_l && target_call_e6 >= p_r {
                lo = right_lo;
                hi = max_vol;
                increasing = false;
                found_bracket = true;
            }
        }
    }

    if !found_bracket {
        return (0, false);
    }

    // 40 iterations of bisection converge to 1 bps precision across [100, 50000]
    for _ in 0..40 {
        if hi <= lo + 1 {
            break;
        }
        let mid = lo + (hi - lo) / 2;
        let p_mid = bs_fair_probability(spot_e8, strike_e8, time_to_expiry_sec, mid, rate_bps, true);
        if increasing {
            if p_mid < target_call_e6 {
                lo = mid;
            } else {
                hi = mid;
            }
        } else if p_mid > target_call_e6 {
            lo = mid;
        } else {
            hi = mid;
        }
    }

    let p_lo_f = bs_fair_probability(spot_e8, strike_e8, time_to_expiry_sec, lo, rate_bps, true);
    let p_hi_f = bs_fair_probability(spot_e8, strike_e8, time_to_expiry_sec, hi, rate_bps, true);
    let best = if target_call_e6.abs_diff(p_lo_f) <= target_call_e6.abs_diff(p_hi_f) {
        lo
    } else {
        hi
    };
    (best as u64, true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_ln_and_exp_precision() {
        // ln(1) == 0, ln(2) ~= 0.693147180560
        assert_eq!(ln_fp(SCALE), 0);
        assert!((ln_fp(2 * SCALE) - LN2).abs() <= 2);
        // exp(0) == 1, exp(ln(2)) == 2
        assert_eq!(exp_fp(0), SCALE);
        assert!((exp_fp(LN2) - 2 * SCALE).abs() <= 5);
        // Round-trip exp(ln(x)) == x
        for mult in [500_000_000_000i128, 1_234_567_890_000, 3_750_000_000_000] {
            let rt = exp_fp(ln_fp(mult));
            assert!((rt - mult).abs() <= 50, "rt={rt} mult={mult}");
        }
    }

    #[test]
    fn test_norm_cdf_reference_values() {
        // Phi(0) == 0.5000000
        assert!((norm_cdf_fp(0) - SCALE / 2).abs() <= 100_000);
        // Phi(1) ~= 0.841344746
        assert!((norm_cdf_fp(SCALE) - 841_344_746_068).abs() <= 100_000);
        // Phi(-1) ~= 0.158655254
        assert!((norm_cdf_fp(-SCALE) - 158_655_253_932).abs() <= 100_000);
        // Phi(1.96) ~= 0.9750021
        assert!((norm_cdf_fp(1_960_000_000_000) - 975_002_104_852).abs() <= 100_000);
        // Symmetry Phi(z) + Phi(-z) == 1
        assert_eq!(norm_cdf_fp(1_234_000_000_000) + norm_cdf_fp(-1_234_000_000_000), SCALE);
    }

    #[test]
    fn test_bs_digital_call_and_put_complement() {
        // S=100, K=100, T=1y, vol=20%, r=5%
        // d2 = (0 + (0.05 - 0.02)*1) / 0.2 = 0.15 -> Phi(0.15) ~= 0.559618
        let p_call = bs_fair_probability(100_00000000, 100_00000000, 31_536_000, 2000, 500, true);
        let p_put = bs_fair_probability(100_00000000, 100_00000000, 31_536_000, 2000, 500, false);
        assert!((p_call as i64 - 559_618).abs() <= 5, "p_call={p_call}");
        assert_eq!(p_call + p_put, 1_000_000);
    }

    #[test]
    fn test_pin_risk_fee_escalates_near_expiry_atm() {
        // 85 days out ATM NVDA: baseline low fee
        let far = bs_binary_greeks(145_00000000, 145_00000000, 85 * 86_400, 5000, 450, true);
        // 2 hours before closing bell ATM NVDA: sharp pin risk -> elevated fee
        let near = bs_binary_greeks(145_00000000, 145_00000000, 2 * 3_600, 5000, 450, true);
        assert!(near.delta_e6 > far.delta_e6 * 10);
        assert!(near.suggested_fee_bps > far.suggested_fee_bps);
        assert!(near.suggested_fee_bps <= MAX_SUGGESTED_FEE_BPS);
    }

    #[test]
    fn test_implied_volatility_roundtrip_itm_and_otm() {
        // ITM call (a > 0): S=155, K=145, T=85d, r=4.5%, true vol=55% (5500 bps)
        let p_itm = bs_fair_probability(155_00000000, 145_00000000, 85 * 86_400, 5500, 450, true);
        let (iv_itm, ok_itm) = bs_implied_volatility_bps(
            p_itm as u128,
            155_00000000,
            145_00000000,
            85 * 86_400,
            450,
            true,
        );
        assert!(ok_itm);
        assert!((iv_itm as i64 - 5500).abs() <= 2, "iv_itm={iv_itm}");

        // OTM call below risk-neutral cap (a < 0): S=130, K=145, T=85d, r=4.5%, true vol=40%
        let p_otm = bs_fair_probability(130_00000000, 145_00000000, 85 * 86_400, 4000, 450, true);
        let (iv_otm, ok_otm) = bs_implied_volatility_bps(
            p_otm as u128,
            130_00000000,
            145_00000000,
            85 * 86_400,
            450,
            true,
        );
        assert!(ok_otm);
        assert!((iv_otm as i64 - 4000).abs() <= 2, "iv_otm={iv_otm}");

        // OTM call trading above risk-neutral Black-Scholes ceiling (jump/drift premium) -> solvable=false
        let (iv_cap, ok_cap) = bs_implied_volatility_bps(
            580_000,
            142_50000000,
            145_00000000,
            85 * 86_400,
            450,
            true,
        );
        assert!(!ok_cap);
        assert_eq!(iv_cap, 0);
    }

    #[test]
    fn test_binary_put_iv_roundtrip() {
        // TSLA < $380 with S=$388.10 (OTM put, so call is ITM with a > 0), true vol=62%
        let p_put = bs_fair_probability(388_10000000, 380_00000000, 85 * 86_400, 6200, 450, false);
        let (iv, ok) = bs_implied_volatility_bps(
            p_put as u128,
            388_10000000,
            380_00000000,
            85 * 86_400,
            450,
            false,
        );
        assert!(ok);
        assert!((iv as i64 - 6200).abs() <= 2, "iv={iv}");
    }

    #[test]
    fn test_near_forward_atm_right_branch_and_extreme_inputs() {
        // S=$143.48, K=$145, T=85d, r=4.5% -> a < 0 with tiny sigma* (~2.25%); true vol=55% sits on decreasing right branch
        let p_near = bs_fair_probability(143_48000000, 145_00000000, 85 * 86_400, 5500, 450, true);
        let (iv_near, ok_near) = bs_implied_volatility_bps(
            p_near as u128,
            143_48000000,
            145_00000000,
            85 * 86_400,
            450,
            true,
        );
        assert!(ok_near);
        assert!((iv_near as i64 - 5500).abs() <= 2, "iv_near={iv_near}");

        // Extreme ratios & huge vol must not panic or wrap sign
        assert_eq!(bs_fair_probability(1, 100_000_000_000_000, 85 * 86_400, u128::MAX, -500, true), 0);
        let (iv_ext, ok_ext) = bs_implied_volatility_bps(500_000, 1, 100_000_000_000_000, 85 * 86_400, -500, true);
        assert!(!ok_ext);
        assert_eq!(iv_ext, 0);
        assert_eq!(bs_fair_probability(u128::MAX / 2, 1, 85 * 86_400, 5000, 450, true), 1_000_000);
    }
}
