//! The Sidepass GATT service on Windows (WinRT `GattServiceProvider`): NAME and INFO,
//! advertised with the service UUID. INFO is built per read: its `lan` block carries a
//! token for that peer (`SPEC.md` §3, §4.1).

use std::sync::Arc;
use std::time::Duration;

use bledrop_core::protocol;
use bledrop_host::v3recv::{Shared, INFO_UUID};
use windows::core::{GUID, HSTRING};
use windows::Devices::Bluetooth::GenericAttributeProfile::{
    GattCharacteristicProperties, GattLocalCharacteristic, GattLocalCharacteristicParameters,
    GattLocalService, GattProtectionLevel, GattReadRequestedEventArgs, GattServiceProvider,
    GattServiceProviderAdvertisementStatus, GattServiceProviderAdvertisementStatusChangedEventArgs,
    GattServiceProviderAdvertisingParameters,
};
use windows::Devices::Bluetooth::{BluetoothAdapter, BluetoothError};
use windows::Foundation::TypedEventHandler;
use windows::Storage::Streams::{DataWriter, IBuffer};

/// What the static characteristics hold.
pub struct Values {
    pub name: Vec<u8>,
}

/// "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" (or in braces) to a GUID.
pub fn guid(uuid: &str) -> GUID {
    parse_guid(uuid).expect("a GUID")
}

pub fn parse_guid(uuid: &str) -> Option<GUID> {
    let hex: String = uuid
        .trim()
        .trim_start_matches('{')
        .trim_end_matches('}')
        .chars()
        .filter(|c| *c != '-')
        .collect();
    (hex.len() == 32)
        .then(|| u128::from_str_radix(&hex, 16).ok())
        .flatten()
        .map(GUID::from_u128)
}

fn buffer(bytes: &[u8]) -> windows::core::Result<IBuffer> {
    let w = DataWriter::new()?;
    w.WriteBytes(bytes)?;
    w.DetachBuffer()
}

/// Serves the service and advertises it until the process ends, starting again after any
/// failure (the radio off, the adapter gone). Blocks: run it on its own thread.
pub fn serve(values: Values, shared: Arc<Shared>) {
    // WinRT on this thread: the multithreaded apartment, so `.get()` may block on it.
    unsafe {
        let _ = windows::Win32::System::Com::CoInitializeEx(
            None,
            windows::Win32::System::Com::COINIT_MULTITHREADED,
        );
    }
    let mut said = String::new();
    loop {
        match serve_once(&values, &shared) {
            Ok(provider) => {
                // Held while it advertises; dropped (and stopped) only on a failure below.
                loop {
                    std::thread::sleep(Duration::from_secs(5));
                    match provider.AdvertisementStatus() {
                        Ok(GattServiceProviderAdvertisementStatus::Started)
                        | Ok(GattServiceProviderAdvertisementStatus::StartedWithoutAllAdvertisementData) => {}
                        Ok(status) => {
                            eprintln!("sidepass: advertising stopped ({}); starting again", status.0);
                            let _ = provider.StopAdvertising();
                            break;
                        }
                        Err(e) => {
                            eprintln!("sidepass: advertising status: {e}");
                            break;
                        }
                    }
                }
            }
            Err(e) => {
                // Said once while it stays the same: a missing radio would log every 5 s.
                let now = e.to_string();
                if now != said {
                    eprintln!("sidepass: GATT service: {now}");
                    said = now;
                }
            }
        }
        std::thread::sleep(Duration::from_secs(5));
    }
}

fn serve_once(values: &Values, shared: &Arc<Shared>) -> windows::core::Result<GattServiceProvider> {
    let adapter = BluetoothAdapter::GetDefaultAsync()?.get()?;
    if !adapter.IsPeripheralRoleSupported()? {
        return Err(failed(
            "this Bluetooth adapter cannot advertise (no peripheral role)",
        ));
    }
    let created = GattServiceProvider::CreateAsync(guid(protocol::SERVICE_UUID))?.get()?;
    bluetooth(created.Error()?, "the service")?;
    let provider = created.ServiceProvider()?;
    let service = provider.Service()?;
    read_only(&service, protocol::NAME_UUID, &values.name)?;
    let info = characteristic(&service, INFO_UUID, None)?;
    let shared = shared.clone();
    info.ReadRequested(&TypedEventHandler::<
        GattLocalCharacteristic,
        GattReadRequestedEventArgs,
    >::new(move |_, args| {
        if let Some(args) = args.as_ref() {
            answer_info(args, &shared);
        }
        Ok(())
    }))?;
    provider.AdvertisementStatusChanged(&TypedEventHandler::<
        GattServiceProvider,
        GattServiceProviderAdvertisementStatusChangedEventArgs,
    >::new(|_, args| {
        if let Some(args) = args.as_ref() {
            eprintln!(
                "sidepass: advertising: {}",
                args.Status().map(|s| s.0).unwrap_or(-1)
            );
        }
        Ok(())
    }))?;
    let params = GattServiceProviderAdvertisingParameters::new()?;
    params.SetIsConnectable(true)?;
    params.SetIsDiscoverable(true)?;
    provider.StartAdvertisingWithParameters(&params)?;
    eprintln!("sidepass: GATT service up, advertising");
    Ok(provider)
}

fn read_only(
    service: &GattLocalService,
    uuid: &str,
    value: &[u8],
) -> windows::core::Result<GattLocalCharacteristic> {
    characteristic(service, uuid, Some(value))
}

fn characteristic(
    service: &GattLocalService,
    uuid: &str,
    value: Option<&[u8]>,
) -> windows::core::Result<GattLocalCharacteristic> {
    let params = GattLocalCharacteristicParameters::new()?;
    params.SetCharacteristicProperties(GattCharacteristicProperties::Read)?;
    params.SetReadProtectionLevel(GattProtectionLevel::Plain)?;
    if let Some(value) = value {
        params.SetStaticValue(&buffer(value)?)?;
    }
    let made = service
        .CreateCharacteristicAsync(guid(uuid), &params)?
        .get()?;
    bluetooth(made.Error()?, uuid)?;
    made.Characteristic()
}

/// A result's own error, which a null object would otherwise hide (radio off, access denied).
fn bluetooth(error: BluetoothError, what: &str) -> windows::core::Result<()> {
    if error == BluetoothError::Success {
        Ok(())
    } else {
        Err(failed(&format!("{what}: Bluetooth error {}", error.0)))
    }
}

fn failed(message: &str) -> windows::core::Error {
    windows::core::Error::new(windows::Win32::Foundation::E_FAIL, message)
}

/// INFO for this peer, from the read's offset (a long read comes in parts; the token stays the
/// same across them, `bledrop_host::lan`). Off the event thread: the request is awaited.
fn answer_info(args: &GattReadRequestedEventArgs, shared: &Arc<Shared>) {
    let (Ok(deferral), Ok(request), Ok(session)) =
        (args.GetDeferral(), args.GetRequestAsync(), args.Session())
    else {
        return;
    };
    let shared = shared.clone();
    std::thread::spawn(move || {
        let peer = session
            .DeviceId()
            .and_then(|d| d.Id())
            .map(|id: HSTRING| id.to_string())
            .unwrap_or_default();
        let result = (|| -> windows::core::Result<()> {
            let request = request.get()?;
            let value = shared.info_value(&peer);
            let offset = (request.Offset()? as usize).min(value.len());
            // No more than the read asked for: a central that kept the default MTU reads it in parts.
            let end = offset
                .saturating_add(request.Length()? as usize)
                .min(value.len());
            request.RespondWithValue(&buffer(&value[offset..end])?)
        })();
        if let Err(e) = result {
            eprintln!("sidepass: INFO read from {peer}: {e}");
        } else {
            eprintln!("sidepass: gatt read info from {peer}");
        }
        let _ = deferral.Complete();
    });
}
