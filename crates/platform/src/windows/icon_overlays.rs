//! Shell icon overlays: the status badges registered by icon overlay handlers (version control
//! clients, sync clients, ...), as File Explorer draws them on an item's icon.
//!
//! The handlers are COM objects (`IShellIconOverlayIdentifier`) whose class ids are listed under
//! `ShellIconOverlayIdentifiers` in the registry, for the machine and the user. They are loaded
//! and asked in a process of this crate's own background thread, which only the shell host
//! (`arke.exe --shell-host`) calls: Arke itself never loads third-party shell extensions. One
//! long-lived STA thread keeps the handlers for the life of the host process, and works through
//! requests one at a time, in the order Windows gives them.
//!
//! Windows picks the first handler (in the registry's key order) whose `IsMemberOf` accepts the
//! item; its icon is read from the file and index `GetOverlayInfo` names. The icon is drawn by the
//! shell as a full-size picture with the badge in its bottom-left corner; here only the badge's
//! own pixels are kept. Alongside the picture, the handler's item is labelled with the context
//! it reports on: the cloud sync provider whose root it is in, the version control checked out
//! around it, or the handler's own name when neither is found.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use arke_core::thumbs::{IconOverlay, Thumbnail};
use arke_core::wide;
use windows::Win32::Foundation::{ERROR_SUCCESS, S_OK};
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, CLSIDFromString, CoCreateInstance};
use windows::Win32::System::Registry::{
    HKEY, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, KEY_READ, REG_VALUE_TYPE, RegEnumKeyExW,
    RegOpenKeyExW, RegQueryValueExW,
};
use windows::Win32::UI::Shell::{ISIOI_ICONINDEX, IShellIconOverlayIdentifier};
use windows::core::{Interface, Owned, PCWSTR, PWSTR};

use crate::windows::fileops::Com;

/// Where Explorer keeps both hives' overlay handlers.
const OVERLAY_KEYS: &str =
    r"Software\Microsoft\Windows\CurrentVersion\Explorer\ShellIconOverlayIdentifiers";

/// A file attribute bit: the item is a folder (whose own folder starts the context search).
const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;

/// Folder contexts kept between requests: enough for the folders around the viewport, cleared
/// when full.
const CONTEXTS_MAX: usize = 256;

/// One request to the overlay worker thread.
struct OverlayJob {
    path: PathBuf,
    attributes: u32,
    px: u32,
    done: flume::Sender<Option<IconOverlay>>,
}

/// The icon overlay handler of `path` (whose file attributes are `attributes`), `px` pixels
/// wide: the first handler in Explorer's order that applies to it gives its icon, and the
/// source says which version control or sync provider marked it. `None` when no handler marks
/// the item. Called from the shell host only: the handlers are third-party code. Background
/// thread; the first call starts the worker thread that keeps the handlers loaded.
pub fn icon_overlay(path: &Path, attributes: u32, px: u32) -> Option<IconOverlay> {
    let (done, wait) = flume::bounded(1);
    let job = OverlayJob {
        path: path.to_path_buf(),
        attributes,
        px,
        done,
    };
    if worker().send(job).is_err() {
        return None;
    }
    wait.recv().ok().flatten()
}

/// The worker thread's queue, started on first use.
fn worker() -> &'static flume::Sender<OverlayJob> {
    static WORKER: OnceLock<flume::Sender<OverlayJob>> = OnceLock::new();
    WORKER.get_or_init(|| {
        let (tx, rx) = flume::unbounded::<OverlayJob>();
        let spawned = std::thread::Builder::new()
            .name("icon-overlays".into())
            .spawn(move || serve(rx));
        if let Err(err) = spawned {
            log::warn!("icon overlay thread: {err}");
        }
        tx
    })
}

/// Answers the overlay requests in order, keeping one apartment and all its handlers alive.
fn serve(rx: flume::Receiver<OverlayJob>) {
    let mut session = OverlaySession::new();
    while let Ok(job) = rx.recv() {
        let icon = session
            .as_mut()
            .and_then(|session| session.icon(&job.path, job.attributes, job.px));
        let _ = job.done.send(icon);
    }
}

/// The registered overlay handlers, created on one STA thread and kept alive while it serves.
struct OverlaySession {
    handlers: Vec<OverlayHandler>,
    /// Each handler's extracted badge, by (handler index, requested side).
    icons: HashMap<(usize, u32), Option<Thumbnail>>,
    /// The version control and cloud sync context found for each folder asked about.
    contexts: HashMap<PathBuf, FolderContext>,
    /// Keeps COM initialized (STA) on this thread. Last field, so the handlers above are
    /// released before COM is uninitialized.
    _com: Com,
}

struct OverlayHandler {
    identifier: IShellIconOverlayIdentifier,
    icon: OverlayIcon,
    /// Its registry key name, kept trimmed (`OneDrive1`, `Tortoise2Modified`, ...).
    name: String,
}

/// The version control and cloud sync a folder sits in, for the source shown with its badge.
#[derive(Clone, Default)]
struct FolderContext {
    vcs: Option<&'static str>,
    cloud: Option<String>,
}

struct OverlayIcon {
    path: PathBuf,
    index: i32,
}

impl OverlaySession {
    /// Creates the registered handlers of this machine and user. `None` when COM can't be
    /// initialized on this thread; a handler that can't be created or names no icon is skipped.
    fn new() -> Option<Self> {
        let com = Com::init().ok()?;
        let mut handlers = Vec::new();
        let mut seen = HashSet::new();
        for (name, clsid_text) in registered() {
            if !seen.insert(clsid_text.to_uppercase()) {
                continue;
            }
            let clsid_w = wide(&clsid_text);
            // SAFETY: clsid_w is a NUL-terminated string that outlives the call.
            let Ok(clsid) = (unsafe { CLSIDFromString(PCWSTR(clsid_w.as_ptr())) }) else {
                continue;
            };
            // SAFETY: COM is initialized (STA) on this thread; in-process activation of a
            // registered shell overlay handler (in the shell host process only).
            let identifier: windows::core::Result<IShellIconOverlayIdentifier> =
                unsafe { CoCreateInstance(&raw const clsid, None, CLSCTX_INPROC_SERVER) };
            let Ok(identifier) = identifier else {
                continue;
            };
            // Asked at creation, not only when it matches: some handlers initialize themselves
            // here and answer `IsMemberOf` with "no" until they have been asked.
            let Some(icon) = overlay_info(&identifier) else {
                continue;
            };
            handlers.push(OverlayHandler {
                identifier,
                icon,
                name: name.trim().to_owned(),
            });
        }
        Some(Self {
            handlers,
            icons: HashMap::new(),
            contexts: HashMap::new(),
            _com: com,
        })
    }

    /// The badge of `path`, `px` pixels wide: the first handler that accepts the item whose
    /// icon can be read gives it, along with the context it reports on. Asking the handlers
    /// again each time keeps status changes visible; only the extracted pictures are kept, by
    /// handler and side.
    fn icon(&mut self, path: &Path, attributes: u32, px: u32) -> Option<IconOverlay> {
        if self.handlers.is_empty() {
            return None;
        }
        let plain = arke_core::path::unverbatim(path);
        let shown = crate::windows::long_path::shell_form(&plain);
        let path_w = wide(shown.as_os_str());
        let mut matched = None;
        for ix in 0..self.handlers.len() {
            let member = {
                let identifier = &self.handlers[ix].identifier;
                // SAFETY: path_w is NUL-terminated and outlives the call; a raw COM call on a
                // handler created on this thread.
                unsafe {
                    let vtable = Interface::vtable(identifier);
                    (vtable.IsMemberOf)(
                        Interface::as_raw(identifier),
                        PCWSTR(path_w.as_ptr()),
                        attributes,
                    )
                }
            };
            // Only `S_OK` marks the item: `S_FALSE` is Windows' "not a member" too, and the
            // interface's `Result<()>` binding would take both for success.
            if member != S_OK {
                continue;
            }
            let key = (ix, px);
            if !self.icons.contains_key(&key) {
                let extracted = {
                    let icon = &self.handlers[ix].icon;
                    crate::windows::icons::resource_icon(&icon.path, icon.index, px).map(cropped)
                };
                self.icons.insert(key, extracted);
            }
            if let Some(picture) = self.icons.get(&key).and_then(Clone::clone) {
                matched = Some((ix, picture));
                break;
            }
        }
        let (ix, picture) = matched?;
        let context = self.context_of(path, attributes);
        let source = source_for(&self.handlers[ix].name, &context);
        Some(IconOverlay { picture, source })
    }

    /// The version control and cloud sync context of the folder `path` is in (the folder itself
    /// for a folder, its parent for a file), looked up once per folder.
    fn context_of(&mut self, path: &Path, attributes: u32) -> FolderContext {
        let folder = if attributes & FILE_ATTRIBUTE_DIRECTORY != 0 {
            path
        } else {
            path.parent().unwrap_or(path)
        };
        if let Some(context) = self.contexts.get(folder) {
            return context.clone();
        }
        let context = FolderContext {
            vcs: version_control(folder),
            cloud: crate::windows::cloud::sync_root_provider(folder)
                .map(|(provider, _)| provider.trim().to_owned())
                .filter(|provider| !provider.is_empty()),
        };
        if self.contexts.len() >= CONTEXTS_MAX {
            self.contexts.clear();
        }
        self.contexts.insert(folder.to_path_buf(), context.clone());
        context
    }
}

/// The version control a folder sits in, by the folder at its top: `.git`, `.svn` or `.hg`.
fn version_control(folder: &Path) -> Option<&'static str> {
    for dir in folder.ancestors() {
        for (marker, name) in [(".git", "Git"), (".svn", "SVN"), (".hg", "Mercurial")] {
            if dir.join(marker).exists() {
                return Some(name);
            }
        }
    }
    None
}

/// The source a handler reports on for an item in `context`: the cloud provider when its name
/// and the handler's agree (a sync client's overlay), otherwise the version control around the
/// folder (a version control client's overlay), the cloud provider the item is in, or the
/// handler's own name.
fn source_for(handler: &str, context: &FolderContext) -> String {
    let provider = handler_provider(handler);
    let provider_word = word(provider);
    if let Some(cloud) = &context.cloud {
        let cloud_word = word(cloud);
        if !cloud_word.is_empty()
            && !provider_word.is_empty()
            && (provider_word.starts_with(&cloud_word) || cloud_word.starts_with(&provider_word))
        {
            return cloud.clone();
        }
    }
    if let Some(vcs) = context.vcs {
        return vcs.to_owned();
    }
    if let Some(cloud) = &context.cloud {
        return cloud.clone();
    }
    if !provider.is_empty() {
        return provider.to_owned();
    }
    handler.trim().to_owned()
}

/// The leading word of an overlay handler's registry name: what it reports on, without the
/// counter and state suffix handlers append (`OneDrive1` -> `OneDrive`, `Tortoise2Modified` ->
/// `Tortoise`).
fn handler_provider(name: &str) -> &str {
    let trimmed = name.trim();
    let end = trimmed
        .find(|c: char| c.is_ascii_digit())
        .unwrap_or(trimmed.len());
    let prefix = trimmed[..end].trim_end_matches(['.', '_', '-', ' ']);
    if prefix.is_empty() { trimmed } else { prefix }
}

/// `text` lowercased with everything but its letters and digits left out, to compare a handler's
/// name with a provider's (`GoogleDriveFS` with `Google Drive`).
fn word(text: &str) -> String {
    text.chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .map(|c| c.to_ascii_lowercase())
        .collect()
}

/// Only the pixels with any ink of an overlay handler's picture: handlers give a square as big
/// as an icon with the badge in its bottom-left corner and the rest transparent. Keeping the
/// badge alone fills the Status column or a tile's corner without an empty margin.
fn cropped(picture: Thumbnail) -> Thumbnail {
    let width = picture.width as usize;
    let height = picture.height as usize;
    if width == 0 || height == 0 || picture.rgba.len() != width * height * 4 {
        return picture;
    }
    let mut bounds: Option<(usize, usize, usize, usize)> = None;
    for y in 0..height {
        for x in 0..width {
            if picture.rgba[(y * width + x) * 4 + 3] == 0 {
                continue;
            }
            bounds = Some(match bounds {
                None => (x, y, x, y),
                Some((x0, y0, x1, y1)) => (x0.min(x), y0.min(y), x1.max(x), y1.max(y)),
            });
        }
    }
    let Some((x0, y0, x1, y1)) = bounds else {
        return picture;
    };
    let (crop_w, crop_h) = (x1 - x0 + 1, y1 - y0 + 1);
    let mut rgba = Vec::with_capacity(crop_w * crop_h * 4);
    for y in y0..=y1 {
        let start = (y * width + x0) * 4;
        rgba.extend_from_slice(&picture.rgba[start..start + crop_w * 4]);
    }
    Thumbnail {
        width: u32::try_from(crop_w).unwrap_or(picture.width),
        height: u32::try_from(crop_h).unwrap_or(picture.height),
        rgba,
    }
}

/// The icon file and index `GetOverlayInfo` gives for `handler`. `None` when it names no file
/// or the call fails.
fn overlay_info(handler: &IShellIconOverlayIdentifier) -> Option<OverlayIcon> {
    let mut buffer = [0u16; 1024];
    let mut index = 0i32;
    let mut flags = 0u32;
    // SAFETY: buffer is a writable slice of 1024 UTF-16 units; index and flags are valid out
    // pointers for the call.
    unsafe { handler.GetOverlayInfo(&mut buffer, &raw mut index, &raw mut flags) }.ok()?;
    let len = buffer.iter().position(|&c| c == 0).unwrap_or(buffer.len());
    let path = String::from_utf16_lossy(&buffer[..len]);
    if path.is_empty() {
        return None;
    }
    let index = if flags & ISIOI_ICONINDEX == 0 {
        0
    } else {
        index
    };
    Some(OverlayIcon {
        path: PathBuf::from(path),
        index,
    })
}

/// The overlay handlers registered for the machine and the user, as (key name, class id), in
/// the order Windows gives them: their key names compare without case, and leading spaces count,
/// which is why installers pad them to move a handler ahead.
fn registered() -> Vec<(String, String)> {
    let mut found = Vec::new();
    for hive in [HKEY_LOCAL_MACHINE, HKEY_CURRENT_USER] {
        found.extend(subkeys_default(hive, OVERLAY_KEYS));
    }
    found.sort_by(|a, b| {
        order_key(&a.0)
            .cmp(&order_key(&b.0))
            .then_with(|| a.0.cmp(&b.0))
    });
    found
}

/// A key name as Windows compares it for the overlay order.
fn order_key(name: &str) -> String {
    name.to_uppercase()
}

/// The default (unnamed) value of each subkey under `path` in `hive`, as (subkey name, value).
fn subkeys_default(hive: HKEY, path: &str) -> Vec<(String, String)> {
    let mut found = Vec::new();
    let path_w = wide(path);
    let mut parent = HKEY::default();
    // SAFETY: path_w is NUL-terminated and outlives the call; parent is a valid out pointer.
    let code = unsafe {
        RegOpenKeyExW(
            hive,
            PCWSTR(path_w.as_ptr()),
            None,
            KEY_READ,
            &raw mut parent,
        )
    };
    if code != ERROR_SUCCESS {
        return found;
    }
    // SAFETY: RegOpenKeyExW opened a key that only this function holds; closed on drop.
    let parent = unsafe { Owned::new(parent) };
    let mut at = 0u32;
    loop {
        let mut name = [0u16; 256];
        let mut len = u32::try_from(name.len()).unwrap_or(u32::MAX);
        // SAFETY: *parent is an open key; name has `len` writable units; other out arguments are
        // none.
        let code = unsafe {
            RegEnumKeyExW(
                *parent,
                at,
                Some(PWSTR(name.as_mut_ptr())),
                &raw mut len,
                None,
                None,
                None,
                None,
            )
        };
        if code != ERROR_SUCCESS {
            break;
        }
        at = at.saturating_add(1);
        let len = (len as usize).min(name.len().saturating_sub(1));
        name[len] = 0;
        let key_name = String::from_utf16_lossy(&name[..len]);
        let mut child = HKEY::default();
        // SAFETY: name is NUL-terminated; child is a valid out pointer.
        let code = unsafe {
            RegOpenKeyExW(
                *parent,
                PCWSTR(name.as_ptr()),
                None,
                KEY_READ,
                &raw mut child,
            )
        };
        if code != ERROR_SUCCESS {
            continue;
        }
        // SAFETY: RegOpenKeyExW opened a key that only this loop turn holds; closed on drop.
        let child = unsafe { Owned::new(child) };
        if let Some(clsid) = default_value(*child)
            && !clsid.is_empty()
        {
            found.push((key_name, clsid));
        }
    }
    found
}

/// The default (unnamed) string value of `key`.
fn default_value(key: HKEY) -> Option<String> {
    let mut kind = REG_VALUE_TYPE(0);
    let mut size = 0u32;
    // SAFETY: an open key; only the value's kind and size are asked for.
    let code = unsafe {
        RegQueryValueExW(
            key,
            PCWSTR::null(),
            None,
            Some(&raw mut kind),
            None,
            Some(&raw mut size),
        )
    };
    if code != ERROR_SUCCESS || size == 0 {
        return None;
    }
    let mut data = vec![0u16; (size as usize).div_ceil(2)];
    let mut read = size;
    // SAFETY: data has room for `size` bytes and `read` gives its length; key is open.
    let code = unsafe {
        RegQueryValueExW(
            key,
            PCWSTR::null(),
            None,
            Some(&raw mut kind),
            Some(data.as_mut_ptr().cast::<u8>()),
            Some(&raw mut read),
        )
    };
    if code != ERROR_SUCCESS {
        return None;
    }
    let len = (read as usize / 2).min(data.len());
    let text = String::from_utf16_lossy(&data[..len]);
    Some(text.trim_end_matches('\0').to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn context(vcs: Option<&'static str>, cloud: Option<&str>) -> FolderContext {
        FolderContext {
            vcs,
            cloud: cloud.map(str::to_owned),
        }
    }

    #[test]
    fn a_handler_is_named_by_its_leading_word() {
        assert_eq!(handler_provider("OneDrive1"), "OneDrive");
        assert_eq!(handler_provider("  Tortoise3Conflict"), "Tortoise");
        assert_eq!(handler_provider("Offline Files"), "Offline Files");
        assert_eq!(
            handler_provider("EnhancedStorageShell"),
            "EnhancedStorageShell"
        );
    }

    #[test]
    fn the_source_names_the_context_the_handler_belongs_to() {
        // A sync client's handler in its provider's root names the provider.
        assert_eq!(
            source_for("OneDrive3", &context(None, Some("OneDrive"))),
            "OneDrive"
        );
        assert_eq!(
            source_for("GoogleDriveFS2", &context(None, Some("Google Drive"))),
            "Google Drive"
        );
        // A version control client's handler in a working copy names the version control.
        assert_eq!(
            source_for("Tortoise2Modified", &context(Some("Git"), None)),
            "Git"
        );
        // A cloud handler in a working copy inside its root stays the cloud provider.
        assert_eq!(
            source_for("OneDrive1", &context(Some("Git"), Some("OneDrive"))),
            "OneDrive"
        );
        // A handler that doesn't match the cloud provider: the working copy's version control
        // wins over the cloud, which wins over the handler's own name.
        assert_eq!(
            source_for("Tortoise1Normal", &context(Some("SVN"), Some("OneDrive"))),
            "SVN"
        );
        assert_eq!(
            source_for("Tortoise1Normal", &context(None, Some("Google Drive"))),
            "Google Drive"
        );
        assert_eq!(
            source_for("Offline Files", &context(None, None)),
            "Offline Files"
        );
    }

    #[test]
    fn a_badge_keeps_only_its_inked_pixels() {
        let mut rgba = vec![0u8; 4 * 4 * 4];
        for x in 1..3 {
            for y in 2..4 {
                let at = (y * 4 + x) * 4;
                rgba[at + 3] = 255;
            }
        }
        let picture = Thumbnail {
            width: 4,
            height: 4,
            rgba,
        };
        let badge = cropped(picture);
        assert_eq!((badge.width, badge.height), (2, 2));
        assert!(
            badge
                .rgba
                .as_chunks::<4>()
                .0
                .iter()
                .all(|pixel| pixel[3] == 255)
        );
    }

    #[test]
    fn a_folder_in_a_working_copy_names_its_version_control() {
        let tmp_dir = tempfile::tempdir().unwrap();
        let root = tmp_dir.path().join("repo");
        let sub = root.join("src").join("deep");
        std::fs::create_dir_all(&sub).unwrap();
        assert_eq!(version_control(&sub), None);
        std::fs::create_dir(root.join(".git")).unwrap();
        assert_eq!(version_control(&sub), Some("Git"));
    }
}
