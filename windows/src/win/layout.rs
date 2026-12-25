//! Remembers where the virtual screens sit on the Windows desktop (the arrangement in
//! Settings > System > Display) and puts it back when they reappear. Windows forgets the
//! arrangement when the Virtual Display Driver reloads, and it can place several virtual screens
//! in another order when they come back.
//!
//! A small background thread watches the arrangement. It restores the saved positions once
//! after the set of virtual screens changes, and saves the arrangement a few seconds after the
//! user changes it. Positions are stored per monitor path in `layout.json` next to the settings.

use super::wide;
use crate::input::Rect;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Once;
use std::time::Duration;
use windows::core::PCWSTR;
use windows::Win32::Foundation::POINTL;
use windows::Win32::Graphics::Gdi::*;

/// A display that is attached to the desktop.
#[derive(Clone, Debug)]
pub struct Placed {
    /// GDI name, `\\.\DISPLAYn`.
    pub gdi_name: String,
    /// Monitor interface path (the same string the app saves per tablet). Empty when unknown.
    pub path: String,
    /// Desktop coordinates in physical pixels.
    pub rect: Rect,
    pub primary: bool,
}

static ENABLED: AtomicBool = AtomicBool::new(true);
static RESTORE_NOW: AtomicBool = AtomicBool::new(false);
static FORGET: AtomicBool = AtomicBool::new(false);
static START: Once = Once::new();

const TICK: Duration = Duration::from_millis(1500);
/// Ticks the arrangement must stay unchanged before it is restored or remembered.
const STABLE_TICKS: u32 = 2;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Pos {
    x: i32,
    y: i32,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
struct Saved {
    /// Monitor path of the main display. Positions are relative to it, so they are only
    /// restored while the same display is the main one.
    primary: String,
    screens: BTreeMap<String, Pos>,
}

fn file() -> PathBuf {
    crate::pairing::PairingStore::default_path().with_file_name("layout.json")
}

fn load() -> Saved {
    std::fs::read(file())
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

fn store(saved: &Saved) {
    let path = file();
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let tmp = path.with_extension("json.tmp");
    match serde_json::to_vec_pretty(saved) {
        Ok(bytes) => {
            if std::fs::write(&tmp, bytes)
                .and_then(|_| std::fs::rename(&tmp, &path))
                .is_err()
            {
                crate::warn!("could not save the screen arrangement to {}", path.display());
            }
        }
        Err(error) => crate::warn!("could not encode the screen arrangement: {error}"),
    }
}

fn key(path: &str) -> String {
    path.to_ascii_lowercase()
}

fn is_virtual(path: &str) -> bool {
    crate::vdd::is_vdd_monitor("", path, None)
}

fn to_wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(Some(0)).collect()
}

/// Every display attached to the desktop, with its position. Uses only light GDI calls, so it is
/// cheap enough to run every second or two.
pub fn snapshot() -> Vec<Placed> {
    let mut out = Vec::new();
    unsafe {
        let mut index = 0u32;
        loop {
            let mut adapter = DISPLAY_DEVICEW {
                cb: size_of::<DISPLAY_DEVICEW>() as u32,
                ..Default::default()
            };
            if !EnumDisplayDevicesW(PCWSTR::null(), index, &mut adapter, 0).as_bool() {
                break;
            }
            index += 1;
            if !adapter
                .StateFlags
                .contains(DISPLAY_DEVICE_ATTACHED_TO_DESKTOP)
            {
                continue;
            }
            let gdi_name = wide(&adapter.DeviceName);
            let name = to_wide(&gdi_name);
            let mut mode = DEVMODEW {
                dmSize: size_of::<DEVMODEW>() as u16,
                ..Default::default()
            };
            if !EnumDisplaySettingsExW(
                PCWSTR(name.as_ptr()),
                ENUM_CURRENT_SETTINGS,
                &mut mode,
                ENUM_DISPLAY_SETTINGS_FLAGS(0),
            )
            .as_bool()
            {
                continue;
            }
            let position = mode.Anonymous1.Anonymous2.dmPosition;
            let mut monitor = DISPLAY_DEVICEW {
                cb: size_of::<DISPLAY_DEVICEW>() as u32,
                ..Default::default()
            };
            // Flag 1 = EDD_GET_DEVICE_INTERFACE_NAME: the stable monitor path.
            let path = if EnumDisplayDevicesW(PCWSTR(name.as_ptr()), 0, &mut monitor, 1).as_bool() {
                wide(&monitor.DeviceID)
            } else {
                String::new()
            };
            out.push(Placed {
                gdi_name,
                path,
                rect: Rect {
                    x: position.x,
                    y: position.y,
                    w: mode.dmPelsWidth as i32,
                    h: mode.dmPelsHeight as i32,
                },
                primary: adapter.StateFlags.contains(DISPLAY_DEVICE_PRIMARY_DEVICE),
            });
        }
    }
    out
}

/// Where one display is right now. Matches by monitor path, or by GDI name when the path is unknown.
pub fn rect_of(path: &str, gdi_name: &str) -> Option<Rect> {
    let list = snapshot();
    // GDI names get reused when displays come and go, so the path decides whenever Windows gives paths.
    let paths_known = list.iter().any(|p| !p.path.is_empty());
    let found = if !path.is_empty() && paths_known {
        list.iter().find(|p| p.path.eq_ignore_ascii_case(path))
    } else {
        list.iter().find(|p| p.gdi_name == gdi_name)
    };
    found.map(|p| p.rect)
}

/// Moves displays to the given positions (`GDI name, x, y`). Returns true when Windows applied them.
fn apply(targets: &[(String, i32, i32)]) -> bool {
    let mut staged = 0;
    unsafe {
        for (gdi_name, x, y) in targets {
            let name = to_wide(gdi_name);
            let mut mode = DEVMODEW {
                dmSize: size_of::<DEVMODEW>() as u16,
                dmFields: DM_POSITION,
                ..Default::default()
            };
            mode.Anonymous1.Anonymous2.dmPosition = POINTL { x: *x, y: *y };
            let result = ChangeDisplaySettingsExW(
                PCWSTR(name.as_ptr()),
                Some(&mode),
                None,
                CDS_UPDATEREGISTRY | CDS_NORESET,
                None,
            );
            if result == DISP_CHANGE_SUCCESSFUL {
                staged += 1;
            } else {
                crate::debug!("could not stage the position of {gdi_name} (code {})", result.0);
            }
        }
        staged > 0
            && ChangeDisplaySettingsExW(PCWSTR::null(), None, None, CDS_TYPE(0), None)
                == DISP_CHANGE_SUCCESSFUL
    }
}

/// Starts the background watcher (once). `enabled` is the user's "remember arrangement" setting.
pub fn start(enabled: bool) {
    ENABLED.store(enabled, Ordering::Relaxed);
    START.call_once(|| {
        let _ = std::thread::Builder::new()
            .name("usethatscreen-layout".into())
            .spawn(run);
    });
}

pub fn set_enabled(enabled: bool) {
    ENABLED.store(enabled, Ordering::Relaxed);
}

/// Puts the saved arrangement back as soon as possible.
pub fn restore_now() {
    RESTORE_NOW.store(true, Ordering::Relaxed);
}

/// Deletes the saved arrangement; the current one is saved again after it settles.
pub fn forget() {
    FORGET.store(true, Ordering::Relaxed);
}

type Signature = Vec<(String, i32, i32, i32, i32)>;

fn signature(list: &[Placed]) -> Signature {
    let mut sig: Signature = list
        .iter()
        .map(|p| (key(&p.path), p.rect.x, p.rect.y, p.rect.w, p.rect.h))
        .collect();
    sig.sort();
    sig
}

fn run() {
    let mut saved = load();
    let mut last_set: BTreeSet<String> = BTreeSet::new();
    let mut last_sig: Signature = Vec::new();
    let mut stable = 0u32;
    let mut pending_restore = true;
    let mut restore_failed = false;
    let mut was_enabled = true;
    loop {
        std::thread::sleep(TICK);
        if FORGET.swap(false, Ordering::Relaxed) {
            saved = Saved::default();
            let _ = std::fs::remove_file(file());
            restore_failed = false;
            stable = 0;
            crate::info!("saved screen arrangement cleared");
        }
        if !ENABLED.load(Ordering::Relaxed) {
            was_enabled = false;
            continue;
        }
        if !was_enabled {
            was_enabled = true;
            pending_restore = true;
            stable = 0;
        }
        let forced = RESTORE_NOW.swap(false, Ordering::Relaxed);

        let snap = snapshot();
        let virt: Vec<&Placed> = snap.iter().filter(|p| is_virtual(&p.path)).collect();
        let set: BTreeSet<String> = virt.iter().map(|p| key(&p.path)).collect();
        let sig = signature(&snap);

        if set != last_set {
            // A virtual screen appeared or went away: settle first, then restore once.
            last_set = set.clone();
            last_sig = sig;
            stable = 0;
            pending_restore = true;
            restore_failed = false;
            if !forced {
                continue;
            }
        } else if sig != last_sig {
            // Someone moved or resized a screen: remember it once it stops changing.
            last_sig = sig;
            stable = 0;
            restore_failed = false;
            if !forced {
                continue;
            }
        } else {
            stable = stable.saturating_add(1);
        }
        if virt.is_empty() || (!forced && stable < STABLE_TICKS) {
            continue;
        }
        let primary = snap
            .iter()
            .find(|p| p.primary)
            .map(|p| key(&p.path))
            .unwrap_or_default();

        if pending_restore || forced {
            pending_restore = false;
            if forced || saved.primary == primary {
                let targets: Vec<(String, i32, i32)> = virt
                    .iter()
                    .filter_map(|p| {
                        let want = saved.screens.get(&key(&p.path))?;
                        ((want.x, want.y) != (p.rect.x, p.rect.y))
                            .then(|| (p.gdi_name.clone(), want.x, want.y))
                    })
                    .collect();
                if !targets.is_empty() {
                    crate::info!(
                        "restoring the saved screen arrangement ({} screen(s) moved)",
                        targets.len()
                    );
                    if !apply(&targets) {
                        restore_failed = true;
                        crate::warn!(
                            "Windows did not accept the saved screen arrangement; keeping the current one"
                        );
                    }
                    std::thread::sleep(Duration::from_millis(500));
                    last_sig = signature(&snapshot());
                    stable = 0;
                    continue;
                }
            }
        }
        if forced || stable != STABLE_TICKS || restore_failed {
            continue;
        }

        // Remember the arrangement. A screen that is switched off for a while must not erase
        // its place, so nothing is saved until every screen saved earlier is back.
        let covers = saved.screens.keys().all(|k| set.contains(k));
        if saved.primary == primary && !covers {
            continue;
        }
        let mut next = Saved {
            primary: primary.clone(),
            screens: BTreeMap::new(),
        };
        if saved.primary == primary {
            next.screens = saved.screens.clone();
        }
        for p in &virt {
            next.screens.insert(
                key(&p.path),
                Pos {
                    x: p.rect.x,
                    y: p.rect.y,
                },
            );
        }
        if next != saved {
            saved = next;
            store(&saved);
            crate::info!(
                "saved the screen arrangement ({} virtual screen(s))",
                saved.screens.len()
            );
        }
    }
}
