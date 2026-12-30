//! When the ring was worn, off the finger, or charging, in 5-minute blocks.
//!
//! The ring has no single "worn" flag that we can read reliably (its own
//! `wear_event` texts are not decoded yet), so each block is judged from what the
//! ring recorded in it:
//!
//! - **charging**: between a "chg…" `state_change` and the next "…stopped", or
//!   between two close battery readings where the level rose;
//! - **worn**: a heart-rate reading the firmware accepted, or a warm skin
//!   temperature;
//! - **off**: a cold temperature, or only non-wear MET levels (≤ 0.2, the same
//!   threshold Oura's activity model uses);
//! - otherwise **unknown**. Short unknown gaps between two blocks of the same state
//!   take that state; anything else stays unknown and is never counted as off.
//!
//! Everything downstream treats only *confirmed* off time as missing data, so a
//! sparse signal can't make a worn day look unworn.

use serde_json::{json, Value};
use std::collections::BTreeMap;

pub const BIN_S: i64 = 300;
/// Skin temperature at or above this means the ring is on a finger.
const WORN_TEMP_C: f64 = 30.5;
/// Temperature below this means the ring is off (room temperature).
const OFF_TEMP_C: f64 = 28.5;
/// MET at or below this is the ring's own non-wear level.
const NON_WEAR_MET: f64 = 0.2;
/// Unknown gaps up to this many blocks between two blocks of the same state take it.
const FILL_BINS: i64 = 6;
/// Off, charging and unknown stretches shorter than this are not listed.
const MIN_LISTED_OFF_S: i64 = 15 * 60;
/// Longest charge a "started" mark can open without a "stopped" mark.
const MAX_CHARGE_S: f64 = 6.0 * 3600.0;
/// Battery readings at most this far apart, with a rise, count as charging between.
const BATTERY_PAIR_S: f64 = 90.0 * 60.0;
/// A day with at least this much confirmed off time is left out of activity averages.
pub const LOW_WEAR_OFF_MIN: f64 = 12.0 * 60.0;
/// Days that keep their list of off stretches.
const INTERVAL_DAYS: usize = 14;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum State {
    Worn,
    Off,
    Charging,
}

impl State {
    fn name(self) -> &'static str {
        match self {
            State::Worn => "worn",
            State::Off => "off",
            State::Charging => "charging",
        }
    }
}

/// What the ring recorded, already placed in wall-clock time.
#[derive(Default)]
pub struct Observations {
    /// (unix, warmest probe °C)
    pub temps: Vec<(f64, f64)>,
    /// unix of each accepted heart-rate reading
    pub pulses: Vec<f64>,
    /// (minute start unix, MET)
    pub met: Vec<(f64, f64)>,
    /// (unix, true = charging started, false = stopped)
    pub charge_marks: Vec<(f64, bool)>,
    /// (unix, battery %)
    pub battery: Vec<(f64, i64)>,
}

/// Read a `state_change` text: Some(true) for a charge starting, Some(false) for one
/// ending, None for anything else.
pub fn charge_mark(text: &str) -> Option<bool> {
    let t = text.to_ascii_lowercase();
    if !(t.contains("chg") || t.contains("charg")) {
        return None;
    }
    let stopped = ["stop", "end", "remov", " off"].iter().any(|w| t.contains(w));
    Some(!stopped)
}

#[derive(Default, Clone, Copy)]
struct Evidence {
    pulse: bool,
    warm: bool,
    cold: bool,
    met_n: u32,
    met_low: u32,
}

pub struct Wear {
    bins: BTreeMap<i64, State>,
    first: i64,
    last: i64,
}

fn bin_of(unix: f64) -> i64 {
    (unix as i64).div_euclid(BIN_S)
}

impl Wear {
    pub fn build(obs: &Observations) -> Wear {
        let mut ev: BTreeMap<i64, Evidence> = BTreeMap::new();
        for &(u, c) in &obs.temps {
            let e = ev.entry(bin_of(u)).or_default();
            if c >= WORN_TEMP_C {
                e.warm = true;
            } else if c < OFF_TEMP_C {
                e.cold = true;
            }
        }
        for &u in &obs.pulses {
            ev.entry(bin_of(u)).or_default().pulse = true;
        }
        for &(u, m) in &obs.met {
            let e = ev.entry(bin_of(u)).or_default();
            e.met_n += 1;
            if m <= NON_WEAR_MET {
                e.met_low += 1;
            }
        }

        // charging stretches
        let mut charging: Vec<(f64, f64)> = Vec::new();
        let mut marks = obs.charge_marks.clone();
        marks.sort_by(|a, b| a.0.total_cmp(&b.0));
        let mut open: Option<f64> = None;
        for (u, started) in marks {
            match (started, open) {
                (true, None) => open = Some(u),
                (true, Some(_)) => {}
                (false, Some(s)) => {
                    if u - s <= MAX_CHARGE_S {
                        charging.push((s, u));
                    }
                    open = None;
                }
                (false, None) => {}
            }
        }
        let mut battery = obs.battery.clone();
        battery.sort_by(|a, b| a.0.total_cmp(&b.0));
        for pair in battery.windows(2) {
            let ((t0, p0), (t1, p1)) = (pair[0], pair[1]);
            if p1 >= p0 + 2 && t1 - t0 <= BATTERY_PAIR_S && t1 > t0 {
                charging.push((t0, t1));
            }
        }
        let latest_seen = ev.keys().next_back().copied();
        if let (Some(s), Some(last)) = (open, latest_seen) {
            // still charging at the newest data
            let end = ((last + 1) * BIN_S) as f64;
            if end - s <= MAX_CHARGE_S {
                charging.push((s, end));
            }
        }

        let (Some(&first_ev), Some(&last_ev)) = (ev.keys().next(), ev.keys().next_back()) else {
            return Wear { bins: BTreeMap::new(), first: 0, last: -1 };
        };
        let first = charging.iter().map(|c| bin_of(c.0)).min().map_or(first_ev, |c| c.min(first_ev));
        let last = charging.iter().map(|c| bin_of(c.1 - 1.0)).max().map_or(last_ev, |c| c.max(last_ev));

        let mut bins: BTreeMap<i64, State> = BTreeMap::new();
        for &(s, e) in &charging {
            for b in bin_of(s)..=bin_of(e - 1.0) {
                bins.insert(b, State::Charging);
            }
        }
        for (&b, e) in &ev {
            if bins.contains_key(&b) {
                continue;
            }
            let state = if e.pulse || e.warm {
                Some(State::Worn)
            } else if e.cold || (e.met_n > 0 && e.met_low == e.met_n) {
                Some(State::Off)
            } else {
                None
            };
            if let Some(s) = state {
                bins.insert(b, s);
            }
        }

        // close short unknown gaps between two blocks of the same state
        let known: Vec<(i64, State)> = bins.iter().map(|(b, s)| (*b, *s)).collect();
        for pair in known.windows(2) {
            let ((b0, s0), (b1, s1)) = (pair[0], pair[1]);
            let gap = b1 - b0 - 1;
            if gap > 0 && gap <= FILL_BINS && s0 == s1 {
                for b in b0 + 1..b1 {
                    bins.insert(b, s0);
                }
            }
        }
        Wear { bins, first, last }
    }

    pub fn state_at(&self, unix: f64) -> Option<State> {
        self.bins.get(&bin_of(unix)).copied()
    }

    /// Confirmed off the finger (off or charging) at this moment.
    pub fn is_off(&self, unix: f64) -> bool {
        matches!(self.state_at(unix), Some(State::Off | State::Charging))
    }

    /// Minutes per state for each local day: (worn, off, charging, unknown).
    pub fn day_minutes(&self, tz_s: i64) -> BTreeMap<String, [f64; 4]> {
        let mut out: BTreeMap<String, [f64; 4]> = BTreeMap::new();
        if self.last < self.first {
            return out;
        }
        for b in self.first..=self.last {
            let key = local_day(b * BIN_S, tz_s);
            let slot = match self.bins.get(&b) {
                Some(State::Worn) => 0,
                Some(State::Off) => 1,
                Some(State::Charging) => 2,
                None => 3,
            };
            out.entry(key).or_insert([0.0; 4])[slot] += BIN_S as f64 / 60.0;
        }
        out
    }

    /// The days with too much confirmed off time to stand for that day's activity.
    pub fn low_wear_days(&self, tz_s: i64) -> std::collections::HashSet<String> {
        self.day_minutes(tz_s)
            .into_iter()
            .filter(|(_, m)| m[1] + m[2] >= LOW_WEAR_OFF_MIN)
            .map(|(k, _)| k)
            .collect()
    }

    pub fn to_json(&self, tz_s: i64) -> Value {
        let minutes = self.day_minutes(tz_s);
        // off, charging and unknown stretches, merged per kind
        let mut stretches: Vec<(i64, i64, &'static str)> = Vec::new();
        for b in self.first..=self.last.max(self.first - 1) {
            let kind = match self.bins.get(&b) {
                Some(State::Worn) => continue,
                Some(s) => s.name(),
                None => "unknown",
            };
            match stretches.last_mut() {
                Some(last) if last.2 == kind && last.1 == b => last.1 = b + 1,
                _ => stretches.push((b, b + 1, kind)),
            }
        }
        let recent: Vec<&String> = minutes.keys().rev().take(INTERVAL_DAYS).collect();
        let mut days = serde_json::Map::new();
        for (key, m) in &minutes {
            let mut d = json!({
                "worn_min": m[0],
                "off_min": m[1] + m[2],
                "charging_min": m[2],
                "unknown_min": m[3],
                "low_wear": m[1] + m[2] >= LOW_WEAR_OFF_MIN,
            });
            if recent.contains(&key) {
                let list: Vec<Value> = stretches
                    .iter()
                    .filter(|(s, e, _)| (e - s) * BIN_S >= MIN_LISTED_OFF_S)
                    .filter_map(|&(s, e, kind)| {
                        // clip to this day
                        let day_start = day_start_unix(key, tz_s)?;
                        let (s, e) = ((s * BIN_S).max(day_start), (e * BIN_S).min(day_start + 86_400));
                        (e - s >= MIN_LISTED_OFF_S).then(|| json!({ "start": s, "end": e, "kind": kind }))
                    })
                    .collect();
                d["stretches"] = json!(list);
            }
            days.insert(key.clone(), d);
        }
        // the state at the newest known block, and since when
        let now = self.bins.iter().next_back().map(|(&b, &s)| {
            let mut since = b;
            while since > self.first && self.bins.get(&(since - 1)) == Some(&s) {
                since -= 1;
            }
            (s, since * BIN_S, (b + 1) * BIN_S)
        });
        let last_worn = self
            .bins
            .iter()
            .rev()
            .find(|(_, s)| **s == State::Worn)
            .map(|(b, _)| (b + 1) * BIN_S);
        json!({
            "days": days,
            "state": now.map(|n| n.0.name()),
            "since_unix": now.map(|n| n.1),
            "as_of_unix": now.map(|n| n.2),
            "last_worn_unix": last_worn,
        })
    }
}

fn local_day(unix: i64, tz_s: i64) -> String {
    let (y, m, d) = crate::civil((unix + tz_s).div_euclid(86_400));
    format!("{y:04}-{m:02}-{d:02}")
}

fn day_start_unix(key: &str, tz_s: i64) -> Option<i64> {
    let y: i64 = key.get(0..4)?.parse().ok()?;
    let m: u32 = key.get(5..7)?.parse().ok()?;
    let d: u32 = key.get(8..10)?.parse().ok()?;
    Some(crate::days_from_civil(y, m, d) * 86_400 - tz_s)
}

#[cfg(test)]
mod tests {
    use super::*;

    const T0: f64 = 1_766_000_000.0 - (1_766_000_000 % 86_400) as f64; // a UTC midnight

    #[test]
    fn reads_charge_marks() {
        assert_eq!(charge_mark("chg. stopped"), Some(false));
        assert_eq!(charge_mark("chg. started"), Some(true));
        assert_eq!(charge_mark("Charging"), Some(true));
        assert_eq!(charge_mark("finger detected"), None);
    }

    #[test]
    fn warm_or_pulse_is_worn_cold_is_off_and_short_gaps_fill() {
        let mut obs = Observations::default();
        // worn 00:00–01:00 (warm every 5 min except a 20-minute gap)
        for i in 0..12 {
            if !(4..8).contains(&i) {
                obs.temps.push((T0 + i as f64 * 300.0, 34.0));
            }
        }
        // off 01:00–03:00: cold
        for i in 12..36 {
            obs.temps.push((T0 + i as f64 * 300.0, 22.0));
        }
        // a pulse at 03:00
        obs.pulses.push(T0 + 36.0 * 300.0);
        let w = Wear::build(&obs);
        assert_eq!(w.state_at(T0 + 5.0 * 300.0), Some(State::Worn), "short gap filled");
        assert_eq!(w.state_at(T0 + 20.0 * 300.0), Some(State::Off));
        assert_eq!(w.state_at(T0 + 36.0 * 300.0), Some(State::Worn));
        let m = w.day_minutes(0);
        let day = m.values().next().unwrap();
        assert_eq!(day[0], 65.0); // 12 worn blocks + the pulse block
        assert_eq!(day[1], 120.0);
    }

    #[test]
    fn charging_comes_from_marks_and_battery_rises() {
        let mut obs = Observations::default();
        obs.charge_marks.push((T0 + 3600.0, true));
        obs.charge_marks.push((T0 + 7200.0, false));
        obs.battery.push((T0 + 10_000.0, 40));
        obs.battery.push((T0 + 13_000.0, 70));
        obs.temps.push((T0, 34.0));
        obs.temps.push((T0 + 20_000.0, 34.0));
        let w = Wear::build(&obs);
        assert_eq!(w.state_at(T0 + 5000.0), Some(State::Charging));
        assert_eq!(w.state_at(T0 + 11_000.0), Some(State::Charging));
        assert_eq!(w.state_at(T0 + 8000.0), None, "no evidence stays unknown");
        let j = w.to_json(0);
        assert_eq!(j["state"], "worn");
        let day = j["days"].as_object().unwrap().values().next().unwrap();
        assert_eq!(day["charging_min"], 60.0 + 50.0 + 5.0);
        let kinds: Vec<&str> = day["stretches"].as_array().unwrap().iter().filter_map(|o| o["kind"].as_str()).collect();
        assert!(kinds.contains(&"charging") && kinds.contains(&"unknown") && !kinds.contains(&"off"));
    }

    #[test]
    fn non_wear_met_alone_is_off_and_unknown_is_never_off() {
        let mut obs = Observations::default();
        for i in 0..60 {
            obs.met.push((T0 + i as f64 * 60.0, 0.1));
        }
        for i in 60..120 {
            obs.met.push((T0 + i as f64 * 60.0, 1.2));
        }
        let w = Wear::build(&obs);
        assert!(w.is_off(T0 + 600.0));
        assert!(!w.is_off(T0 + 5000.0), "plain resting MET proves nothing");
        assert_eq!(w.state_at(T0 + 5000.0), None);
    }
}
