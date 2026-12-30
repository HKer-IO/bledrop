//! What every bledrop desktop host shares: the name and config folder, v3 pairs and
//! receiving, the prompt model, and fetching and storing files. No Bluetooth here.

#[cfg(target_os = "linux")]
pub mod att;
pub mod declines;
pub mod fetch;
pub mod identity;
#[cfg(target_os = "linux")]
pub mod l2cap;
pub mod lan;
pub mod pairs;
pub mod prompt;
pub mod strings;
pub mod v3recv;

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;

pub(crate) use bledrop_core::protocol;

/// Options for a file only this user may read. Windows relies on the profile folder's ACL.
pub fn private_file() -> OpenOptions {
    let mut options = OpenOptions::new();
    options.write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options
}

/// Create `path` with `body`, refusing to replace a file that is already there.
pub fn create_private(path: &Path, body: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(parent, fs::Permissions::from_mode(0o700))
                .map_err(|e| e.to_string())?;
        }
    }
    private_file()
        .create_new(true)
        .open(path)
        .and_then(|mut file| file.write_all(body))
        .map_err(|e| format!("cannot write {}: {e}", path.display()))
}

/// Replace a `.json` file through a private temp beside it, so a reader never
/// sees half of it.
pub fn write_private(path: &Path, body: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let tmp = path.with_extension("json.tmp");
    private_file()
        .create(true)
        .truncate(true)
        .open(&tmp)
        .and_then(|mut file| file.write_all(body))
        .map_err(|e| e.to_string())?;
    fs::rename(&tmp, path).map_err(|e| e.to_string())
}
