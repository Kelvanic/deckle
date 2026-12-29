//! Saved settings: a few `key=value` lines in `%APPDATA%\Deckle\settings.ini`.
//! Loading is tolerant. Unknown keys are ignored, and a missing or invalid
//! value falls back to its default, so a damaged file never stops Deckle.

use crate::papers;
use std::path::{Path, PathBuf};

pub const MIN_INTENSITY: f64 = 0.05;
pub const MAX_INTENSITY: f64 = 0.45;
pub const DEFAULT_INTENSITY: f64 = 0.22;

/// Power-of-two grain scales matching macOS (Fine, Normal, Coarse, Grainy).
pub const GRAIN_SCALES: [f64; 4] = [0.5, 1.0, 2.0, 4.0];
pub const DEFAULT_GRAIN_SCALE: f64 = 1.0;

pub const MIN_GRAIN_STRENGTH: f64 = 0.25;
pub const MAX_GRAIN_STRENGTH: f64 = 2.0;
pub const DEFAULT_GRAIN_STRENGTH: f64 = 1.0;

pub const MIN_MATTE_FINISH: f64 = 0.0;
pub const MAX_MATTE_FINISH: f64 = 1.0;
pub const DEFAULT_MATTE_FINISH: f64 = 0.0;

#[derive(Clone, Debug, PartialEq)]
pub struct Settings {
    pub enabled: bool,
    pub intensity: f64,
    pub paper_id: &'static str,
    pub grain_scale: f64,
    pub grain_strength: f64,
    pub matte_finish: f64,
    pub hide_from_capture: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            enabled: true,
            intensity: DEFAULT_INTENSITY,
            paper_id: papers::default_paper().id,
            grain_scale: DEFAULT_GRAIN_SCALE,
            grain_strength: DEFAULT_GRAIN_STRENGTH,
            matte_finish: DEFAULT_MATTE_FINISH,
            hide_from_capture: false,
        }
    }
}

/// Intensity clamped to the overlay's range; non-finite input is refused.
pub fn clamp_intensity(value: f64) -> Option<f64> {
    value.is_finite().then(|| value.clamp(MIN_INTENSITY, MAX_INTENSITY))
}

/// Grain scale snapped to the nearest supported power of two; non-finite input is refused.
pub fn snap_grain_scale(value: f64) -> Option<f64> {
    if !value.is_finite() {
        return None;
    }
    GRAIN_SCALES.iter().copied().min_by(|a, b| (a - value).abs().total_cmp(&(b - value).abs()))
}

/// Grain visibility clamped to 25%–200%; non-finite input is refused.
pub fn clamp_grain_strength(value: f64) -> Option<f64> {
    value.is_finite().then(|| value.clamp(MIN_GRAIN_STRENGTH, MAX_GRAIN_STRENGTH))
}

/// Matte finish clamped to 0%–100%; non-finite input is refused.
pub fn clamp_matte_finish(value: f64) -> Option<f64> {
    value.is_finite().then(|| value.clamp(MIN_MATTE_FINISH, MAX_MATTE_FINISH))
}

impl Settings {
    pub fn parse(text: &str) -> Self {
        let mut settings = Self::default();
        // Notepad's "UTF-8 with BOM" would otherwise glue the mark to the first key.
        let text = text.strip_prefix('\u{feff}').unwrap_or(text);
        for line in text.lines() {
            let line = line.trim();
            if line.starts_with('#') {
                continue;
            }
            let Some((key, value)) = line.split_once('=') else { continue };
            let value = value.trim();
            match key.trim() {
                "enabled" => {
                    if let Ok(enabled) = value.parse() {
                        settings.enabled = enabled;
                    }
                }
                "intensity" => {
                    if let Some(intensity) = value.parse().ok().and_then(clamp_intensity) {
                        settings.intensity = intensity;
                    }
                }
                "paper" => {
                    if let Some(paper) = papers::find(value) {
                        settings.paper_id = paper.id;
                    }
                }
                "grain_scale" => {
                    if let Some(scale) = value.parse().ok().and_then(snap_grain_scale) {
                        settings.grain_scale = scale;
                    }
                }
                "grain_strength" => {
                    if let Some(strength) = value.parse().ok().and_then(clamp_grain_strength) {
                        settings.grain_strength = strength;
                    }
                }
                "matte_finish" => {
                    if let Some(matte) = value.parse().ok().and_then(clamp_matte_finish) {
                        settings.matte_finish = matte;
                    }
                }
                "hide_from_capture" => {
                    if let Ok(hide) = value.parse() {
                        settings.hide_from_capture = hide;
                    }
                }
                _ => {}
            }
        }
        settings
    }

    pub fn serialize(&self) -> String {
        format!(
            "# Deckle for Windows settings\nenabled={}\nintensity={}\npaper={}\ngrain_scale={}\ngrain_strength={}\nmatte_finish={}\nhide_from_capture={}\n",
            self.enabled,
            self.intensity,
            self.paper_id,
            self.grain_scale,
            self.grain_strength,
            self.matte_finish,
            self.hide_from_capture,
        )
    }

    /// Missing or unreadable files load as defaults.
    pub fn load(path: &Path) -> Self {
        std::fs::read_to_string(path).map(|text| Self::parse(&text)).unwrap_or_default()
    }

    /// Writes a sibling file and renames it over the old one, so a crash
    /// mid-write never leaves a truncated file behind.
    pub fn save(&self, path: &Path) -> std::io::Result<()> {
        if let Some(directory) = path.parent() {
            std::fs::create_dir_all(directory)?;
        }
        let staging = path.with_extension("ini.tmp");
        std::fs::write(&staging, self.serialize())?;
        std::fs::rename(&staging, path)
    }
}

/// `%APPDATA%\Deckle\settings.ini`, given the value of `APPDATA`.
pub fn path_in(app_data: Option<&Path>) -> Option<PathBuf> {
    app_data.filter(|path| !path.as_os_str().is_empty()).map(|path| path.join("Deckle").join("settings.ini"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips() {
        let settings = Settings {
            enabled: false,
            intensity: 0.3,
            paper_id: "carbon-ledger",
            grain_scale: 2.0,
            grain_strength: 1.5,
            matte_finish: 0.5,
            hide_from_capture: true,
        };
        assert_eq!(Settings::parse(&settings.serialize()), settings);
    }

    #[test]
    fn invalid_values_fall_back_without_losing_the_rest() {
        let settings = Settings::parse(
            "enabled=maybe\nintensity=NaN\npaper=nope\ngrain_scale=inf\ngrain_strength=NaN\nmatte_finish=bad\nhide_from_capture=yes\nextra=1\n",
        );
        assert_eq!(settings, Settings::default());
        let settings = Settings::parse(
            "  intensity = 9 \n paper = espresso\nenabled=false\ngrain_scale=1.9\ngrain_strength=5\nmatte_finish=-1\nhide_from_capture=true",
        );
        assert_eq!(settings.intensity, MAX_INTENSITY);
        assert_eq!(settings.paper_id, "espresso");
        assert!(!settings.enabled);
        assert_eq!(settings.grain_scale, 2.0);
        assert_eq!(settings.grain_strength, MAX_GRAIN_STRENGTH);
        assert_eq!(settings.matte_finish, MIN_MATTE_FINISH);
        assert!(settings.hide_from_capture);
        assert_eq!(Settings::parse("intensity=0.01").intensity, MIN_INTENSITY);
    }

    #[test]
    fn reads_the_first_key_after_a_byte_order_mark() {
        let settings = Settings::parse("\u{feff}enabled=false\npaper=espresso\n");
        assert!(!settings.enabled);
        assert_eq!(settings.paper_id, "espresso");
    }

    #[test]
    fn defaults_match_a_new_macos_installation() {
        let settings = Settings::default();
        assert!(settings.enabled);
        assert_eq!(settings.intensity, 0.22);
        assert_eq!(settings.paper_id, "clear-veil");
        assert_eq!(settings.grain_scale, 1.0);
        assert_eq!(settings.grain_strength, 1.0);
        assert_eq!(settings.matte_finish, 0.0);
        assert!(!settings.hide_from_capture);
    }

    #[test]
    fn saves_atomically_and_loads_back() {
        let directory = std::env::temp_dir().join(format!("deckle-settings-{}", std::process::id()));
        let path = path_in(Some(&directory)).expect("path");
        let settings = Settings {
            enabled: true,
            intensity: 0.4,
            paper_id: "sage-press",
            grain_scale: 0.5,
            grain_strength: 0.75,
            matte_finish: 0.25,
            hide_from_capture: true,
        };
        settings.save(&path).expect("save");
        assert_eq!(Settings::load(&path), settings);
        assert!(!path.with_extension("ini.tmp").exists());
        std::fs::remove_dir_all(&directory).ok();
        assert_eq!(Settings::load(&path), Settings::default());
    }

    #[test]
    fn needs_an_app_data_folder() {
        assert_eq!(path_in(None), None);
        assert_eq!(path_in(Some(Path::new(""))), None);
    }
}
