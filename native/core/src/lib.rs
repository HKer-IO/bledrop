//! The bledrop protocol with no transport and no storage: v3 records and pairing,
//! the files body, and the text, URL and address rules. Shared by every platform.

mod cbor;
pub mod ffi;
mod ffi_v3;
pub mod lan_gate;
pub mod noise;
pub mod pair;
pub mod protocol;
pub mod transfer;
pub mod v3;
pub mod v3bulk;
