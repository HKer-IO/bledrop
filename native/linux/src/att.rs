//! LE ATT client over L2CAP CID 4, in bluer's address types.
//!
//! BlueZ `Device.Connect` prefers BR/EDR for dual-mode peers (Mac), so the
//! Continuity GATT cache appears without bledrop. A raw ATT socket on CID 4
//! forces the LE bearer. The client is `bledrop_host::att`.

use std::time::Duration;

use bluer::{Address, AddressType};

pub struct Link {
    inner: bledrop_host::att::Link,
}

/// Open LE ATT link to `peer` and discover bledrop characteristic handles.
pub fn open(
    local: Address,
    peer: Address,
    addr_type: AddressType,
    timeout: Duration,
) -> Result<Link, String> {
    let random = addr_type == AddressType::LeRandom;
    let inner = bledrop_host::att::open(local.0, peer.0, random, timeout)?;
    Ok(Link { inner })
}

impl Link {
    pub fn read(&mut self, uuid: &str) -> Result<Vec<u8>, String> {
        self.inner.read(uuid)
    }

    pub fn has(&self, uuid: &str) -> bool {
        self.inner.has(uuid)
    }
}
