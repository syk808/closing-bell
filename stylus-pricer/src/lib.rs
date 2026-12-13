#![cfg_attr(not(any(test, feature = "export-abi")), no_main)]
#![cfg_attr(not(any(test, feature = "export-abi")), no_std)]

extern crate alloc;

pub mod math;

#[cfg(any(target_arch = "wasm32", feature = "export-abi"))]
pub use contract::*;

#[cfg(any(target_arch = "wasm32", feature = "export-abi"))]
mod contract {
    use super::math;
    use alloc::{vec, vec::Vec};
    use stylus_sdk::{
        alloy_primitives::{I256, U256},
        prelude::*,
    };

    /// ClosingBell Arbitrum Stylus (Rust -> WASM) quantitative pricing engine.
    ///
    /// Stateless, deterministic, integer-only Black-Scholes digital option pricer,
    /// binary Greeks calculator, pin-risk dynamic LP fee advisor, and 40-step
    /// bisection implied-volatility solver deployed natively alongside EVM contracts
    /// on Robinhood Chain (Arbitrum Orbit + Stylus v3).
    #[storage]
    #[entrypoint]
    pub struct ClosingBellStylusPricer;

    #[inline]
    fn clamp_rate(rate_bps: I256) -> i128 {
        match i128::try_from(rate_bps) {
            Ok(v) => v.clamp(math::MIN_RATE_BPS, math::MAX_RATE_BPS),
            Err(_) => {
                if rate_bps.is_negative() {
                    math::MIN_RATE_BPS
                } else {
                    math::MAX_RATE_BPS
                }
            }
        }
    }

    #[public]
    impl ClosingBellStylusPricer {
        /// Engine version identifier (`1` = v1.0 deterministic fixed-point BS/IV WASM).
        pub fn engine_version(&self) -> U256 {
            U256::from(1u64)
        }

        /// Black-Scholes risk-neutral digital option probability scaled by 1e6 (`500_000` = 50.00%).
        pub fn fair_probability(
            &self,
            spot_e8: U256,
            strike_e8: U256,
            time_to_expiry_sec: U256,
            vol_bps: U256,
            rate_bps: I256,
            is_greater_or_equal: bool,
        ) -> U256 {
            let spot = spot_e8.try_into().unwrap_or(u128::MAX);
            let strike = strike_e8.try_into().unwrap_or(u128::MAX);
            let t_sec = time_to_expiry_sec.try_into().unwrap_or(u128::MAX);
            let vol = vol_bps.try_into().unwrap_or(math::MAX_VOL_BPS as u128);
            let rate = clamp_rate(rate_bps);

            U256::from(math::bs_fair_probability(
                spot,
                strike,
                t_sec,
                vol,
                rate,
                is_greater_or_equal,
            ))
        }

        /// Full Black-Scholes binary option Greeks and pin-risk dynamic LP fee recommendation.
        ///
        /// Returns `(probE6, deltaE6, gammaE6, vegaE6, suggestedFeeBps)`.
        pub fn binary_greeks(
            &self,
            spot_e8: U256,
            strike_e8: U256,
            time_to_expiry_sec: U256,
            vol_bps: U256,
            rate_bps: I256,
            is_greater_or_equal: bool,
        ) -> (U256, I256, I256, I256, u16) {
            let spot = spot_e8.try_into().unwrap_or(u128::MAX);
            let strike = strike_e8.try_into().unwrap_or(u128::MAX);
            let t_sec = time_to_expiry_sec.try_into().unwrap_or(u128::MAX);
            let vol = vol_bps.try_into().unwrap_or(math::MAX_VOL_BPS as u128);
            let rate = clamp_rate(rate_bps);

            let out = math::bs_binary_greeks(spot, strike, t_sec, vol, rate, is_greater_or_equal);
            (
                U256::from(out.prob_e6),
                I256::try_from(out.delta_e6).unwrap_or(I256::ZERO),
                I256::try_from(out.gamma_e6).unwrap_or(I256::ZERO),
                I256::try_from(out.vega_e6).unwrap_or(I256::ZERO),
                out.suggested_fee_bps,
            )
        }

        /// Invert a live FPMM YES probability into Black-Scholes implied annualized volatility (bps).
        ///
        /// Returns `(volBps, solvable)`. If an OTM binary market trades outside the risk-neutral
        /// Black-Scholes domain (e.g., jump / earnings drift premium), returns `(0, false)`.
        pub fn implied_volatility(
            &self,
            market_prob_e6: U256,
            spot_e8: U256,
            strike_e8: U256,
            time_to_expiry_sec: U256,
            rate_bps: I256,
            is_greater_or_equal: bool,
        ) -> (U256, bool) {
            let prob = market_prob_e6.try_into().unwrap_or(u128::MAX);
            let spot = spot_e8.try_into().unwrap_or(u128::MAX);
            let strike = strike_e8.try_into().unwrap_or(u128::MAX);
            let t_sec = time_to_expiry_sec.try_into().unwrap_or(u128::MAX);
            let rate = clamp_rate(rate_bps);

            let (iv_bps, solvable) = math::bs_implied_volatility_bps(
                prob,
                spot,
                strike,
                t_sec,
                rate,
                is_greater_or_equal,
            );
            (U256::from(iv_bps), solvable)
        }
    }
}
