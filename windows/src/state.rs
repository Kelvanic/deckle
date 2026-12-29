//! The running app's state and its transitions, free of Win32 so they can be
//! tested anywhere. Mirrors the macOS `AppState` rules: a snooze hides the
//! paper until it expires, toggling clears a snooze, and snoozes are never
//! saved, so quitting ends one.

use crate::papers::{self, Paper};
use crate::renderer::GrainAdjustments;
use crate::settings::{clamp_grain_strength, clamp_intensity, clamp_matte_finish, snap_grain_scale, Settings};
use std::time::{Duration, SystemTime};

/// Snooze lengths offered in the menu, in minutes.
pub const SNOOZE_MINUTES: [u64; 4] = [15, 30, 60, 120];

/// `WDA_EXCLUDEFROMCAPTURE` requires Windows 10 version 2004 (build 19041);
/// earlier builds treat it as `WDA_MONITOR`, which blanks the window in captures.
pub const MIN_CAPTURE_EXCLUDE_BUILD: u32 = 19041;

/// Returns whether a Windows major version and build number support `WDA_EXCLUDEFROMCAPTURE`.
pub fn os_supports_capture_exclusion(major: u32, build: u32) -> bool {
    major > 10 || (major == 10 && build >= MIN_CAPTURE_EXCLUDE_BUILD)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CapturePrivacySupport {
    Available,
    /// Windows build is older than 10 version 2004 (build 19041).
    UnsupportedOs,
    /// `SetWindowDisplayAffinity` failed on the layered overlay (for example
    /// error 8 on pre-Windows 11 24H2 builds).
    UnavailableOnBuild,
}

#[derive(Clone, Debug, PartialEq)]
pub struct State {
    settings: Settings,
    snooze_until: Option<SystemTime>,
    capture_support: CapturePrivacySupport,
}

impl State {
    pub fn new(settings: Settings) -> Self {
        Self::with_capture_support(settings, CapturePrivacySupport::Available)
    }

    pub fn with_capture_support(mut settings: Settings, capture_support: CapturePrivacySupport) -> Self {
        if capture_support != CapturePrivacySupport::Available {
            settings.hide_from_capture = false;
        }
        Self { settings, snooze_until: None, capture_support }
    }

    pub fn settings(&self) -> &Settings {
        &self.settings
    }

    pub fn is_enabled(&self) -> bool {
        self.settings.enabled
    }

    pub fn intensity(&self) -> f64 {
        self.settings.intensity
    }

    pub fn grain_scale(&self) -> f64 {
        self.settings.grain_scale
    }

    pub fn grain_strength(&self) -> f64 {
        self.settings.grain_strength
    }

    pub fn matte_finish(&self) -> f64 {
        self.settings.matte_finish
    }

    pub fn adjustments(&self) -> GrainAdjustments {
        GrainAdjustments {
            scale: self.settings.grain_scale,
            strength: self.settings.grain_strength,
            matte: self.settings.matte_finish,
        }
    }

    pub fn capture_support(&self) -> CapturePrivacySupport {
        self.capture_support
    }

    pub fn hide_from_capture(&self) -> bool {
        self.capture_support == CapturePrivacySupport::Available && self.settings.hide_from_capture
    }

    pub fn paper(&self) -> &'static Paper {
        papers::find(self.settings.paper_id).unwrap_or_else(papers::default_paper)
    }

    pub fn snooze_remaining(&self, now: SystemTime) -> Option<Duration> {
        self.snooze_until.and_then(|until| until.duration_since(now).ok()).filter(|remaining| !remaining.is_zero())
    }

    pub fn is_snoozed(&self, now: SystemTime) -> bool {
        self.snooze_remaining(now).is_some()
    }

    pub fn should_show_overlay(&self, now: SystemTime) -> bool {
        self.settings.enabled && !self.is_snoozed(now)
    }

    /// The hotkey and menu toggle: hide a showing paper; otherwise end any
    /// snooze and show it.
    pub fn toggle(&mut self, now: SystemTime) {
        if self.should_show_overlay(now) {
            self.settings.enabled = false;
        } else {
            self.snooze_until = None;
            self.settings.enabled = true;
        }
    }

    pub fn snooze(&mut self, minutes: u64, now: SystemTime) {
        let minutes = minutes.clamp(1, 24 * 60);
        self.snooze_until = Some(now + Duration::from_secs(minutes * 60));
    }

    pub fn resume(&mut self) {
        self.snooze_until = None;
    }

    /// Drops a snooze that has run out. Returns true if one did.
    pub fn expire_snooze(&mut self, now: SystemTime) -> bool {
        if self.snooze_until.is_some() && !self.is_snoozed(now) {
            self.snooze_until = None;
            return true;
        }
        false
    }

    pub fn set_intensity(&mut self, intensity: f64) {
        if let Some(intensity) = clamp_intensity(intensity) {
            self.settings.intensity = intensity;
        }
    }

    pub fn set_grain_scale(&mut self, scale: f64) {
        if let Some(scale) = snap_grain_scale(scale) {
            self.settings.grain_scale = scale;
        }
    }

    pub fn set_grain_strength(&mut self, strength: f64) {
        if let Some(strength) = clamp_grain_strength(strength) {
            self.settings.grain_strength = strength;
        }
    }

    pub fn set_matte_finish(&mut self, matte: f64) {
        if let Some(matte) = clamp_matte_finish(matte) {
            self.settings.matte_finish = matte;
        }
    }

    pub fn toggle_hide_from_capture(&mut self) -> bool {
        if self.capture_support != CapturePrivacySupport::Available {
            return false;
        }
        self.settings.hide_from_capture = !self.settings.hide_from_capture;
        true
    }

    /// Called when Windows rejects `SetWindowDisplayAffinity` on the layered
    /// overlay, so the menu never shows capture hiding as on when it failed.
    pub fn mark_capture_privacy_unavailable(&mut self) {
        self.capture_support = CapturePrivacySupport::UnavailableOnBuild;
        self.settings.hide_from_capture = false;
    }

    pub fn select_paper(&mut self, id: &str) -> bool {
        match papers::find(id) {
            Some(paper) => {
                self.settings.paper_id = paper.id;
                true
            }
            None => false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(seconds: u64) -> SystemTime {
        SystemTime::UNIX_EPOCH + Duration::from_secs(1_700_000_000 + seconds)
    }

    #[test]
    fn snooze_hides_until_it_expires() {
        let mut state = State::new(Settings::default());
        state.snooze(30, at(0));
        assert!(!state.should_show_overlay(at(0)));
        assert_eq!(state.snooze_remaining(at(60)), Some(Duration::from_secs(29 * 60)));
        assert!(state.should_show_overlay(at(30 * 60)));
        assert!(state.expire_snooze(at(30 * 60)));
        assert!(!state.expire_snooze(at(30 * 60)));
    }

    #[test]
    fn toggle_matches_the_macos_hotkey() {
        let mut state = State::new(Settings::default());
        state.toggle(at(0));
        assert!(!state.is_enabled());
        state.toggle(at(0));
        assert!(state.should_show_overlay(at(0)));

        state.snooze(15, at(0));
        state.toggle(at(1));
        assert!(state.should_show_overlay(at(1)), "toggling a snoozed paper shows it again");
        assert!(!state.is_snoozed(at(1)));
    }

    #[test]
    fn snooze_is_clamped_and_resumable() {
        let mut state = State::new(Settings::default());
        state.snooze(0, at(0));
        assert_eq!(state.snooze_remaining(at(0)), Some(Duration::from_secs(60)));
        state.snooze(10_000, at(0));
        assert_eq!(state.snooze_remaining(at(0)), Some(Duration::from_secs(24 * 60 * 60)));
        state.resume();
        assert!(!state.is_snoozed(at(0)));
    }

    #[test]
    fn intensity_and_paper_changes_are_validated() {
        let mut state = State::new(Settings::default());
        state.set_intensity(0.9);
        assert_eq!(state.intensity(), 0.45);
        state.set_intensity(f64::NAN);
        assert_eq!(state.intensity(), 0.45);
        assert!(state.select_paper("espresso"));
        assert!(!state.select_paper("unknown"));
        assert_eq!(state.paper().id, "espresso");
        assert_eq!(state.settings().paper_id, "espresso");
    }

    #[test]
    fn grain_and_matte_changes_are_validated() {
        let mut state = State::new(Settings::default());
        state.set_grain_scale(3.6);
        assert_eq!(state.grain_scale(), 4.0);
        state.set_grain_scale(f64::NAN);
        assert_eq!(state.grain_scale(), 4.0);

        state.set_grain_strength(5.0);
        assert_eq!(state.grain_strength(), 2.0);
        state.set_grain_strength(0.0);
        assert_eq!(state.grain_strength(), 0.25);

        state.set_matte_finish(1.5);
        assert_eq!(state.matte_finish(), 1.0);
        state.set_matte_finish(-0.5);
        assert_eq!(state.matte_finish(), 0.0);

        assert_eq!(state.adjustments(), GrainAdjustments { scale: 4.0, strength: 0.25, matte: 0.0 });
    }

    #[test]
    fn capture_privacy_checks_os_version_and_clears_on_failure() {
        assert!(!os_supports_capture_exclusion(10, 15063)); // Windows 10 1703
        assert!(!os_supports_capture_exclusion(10, 18363)); // Windows 10 1909
        assert!(os_supports_capture_exclusion(10, 19041)); // Windows 10 2004
        assert!(os_supports_capture_exclusion(10, 26100)); // Windows 11 24H2 / Server 2025
        assert!(os_supports_capture_exclusion(11, 0));

        let mut unsupported = State::with_capture_support(
            Settings { hide_from_capture: true, ..Settings::default() },
            CapturePrivacySupport::UnsupportedOs,
        );
        assert!(!unsupported.hide_from_capture());
        assert!(!unsupported.toggle_hide_from_capture());

        let mut state = State::new(Settings::default());
        assert!(!state.hide_from_capture());
        assert!(state.toggle_hide_from_capture());
        assert!(state.hide_from_capture());

        state.mark_capture_privacy_unavailable();
        assert_eq!(state.capture_support(), CapturePrivacySupport::UnavailableOnBuild);
        assert!(!state.hide_from_capture());
        assert!(!state.settings().hide_from_capture);
        assert!(!state.toggle_hide_from_capture());
    }
}
