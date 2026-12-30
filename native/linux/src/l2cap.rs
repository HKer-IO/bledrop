//! LE L2CAP CoC: the v3 receiver's listener (`v3link`) and the desk's client.
//!
//! Accept runs on a blocking thread. A non-blocking listen socket on this
//! kernel never becomes readable, so `poll`/`accept` misses the phone's
//! channel and the phone drops the link before any bytes arrive.

use std::thread::JoinHandle;
use std::time::Duration;

use bluer::l2cap::{
    FlowControl, Security, SecurityLevel, Socket, SocketAddr as L2SocketAddr, Stream,
};
use bluer::{Address, AddressType};

const SOL_BLUETOOTH: i32 = libc::SOL_BLUETOOTH;
const BT_SECURITY: i32 = 4;
const BT_SECURITY_LOW: u8 = 1;
const BT_RCVMTU: i32 = 13;
const BT_MODE: i32 = 15;
const BT_MODE_LE_FLOWCTL: u8 = 0x03;
const BDADDR_LE_PUBLIC: u8 = 0x01;
/// iOS rejects a peripheral receive MTU of 16 KiB. 2048 is accepted.
const RCV_MTU: u16 = 2048;
/// How long one blocking `accept` waits before it looks at the listener again.
const ACCEPT_WAKE: Duration = Duration::from_millis(500);

#[repr(C)]
pub(crate) struct SockAddrL2 {
    family: libc::sa_family_t,
    psm: u16,
    bdaddr: [u8; 6],
    cid: u16,
    bdaddr_type: u8,
}

#[repr(C)]
struct BtSecurity {
    level: u8,
    key_size: u8,
}

/// Shuts the listen socket down and waits for the accept thread to leave.
pub struct ListenGuard {
    fd: libc::c_int,
    thread: Option<JoinHandle<()>>,
}

impl Drop for ListenGuard {
    fn drop(&mut self) {
        // Shutdown closes the listener but does not wake a blocked `accept` on
        // this kernel. The thread sees it within ACCEPT_WAKE. Close only after
        // it leaves, so it never accepts on a reused descriptor.
        unsafe { libc::shutdown(self.fd, libc::SHUT_RDWR) };
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
        unsafe { libc::close(self.fd) };
    }
}

pub(crate) fn open_listener(psm: u16) -> Result<libc::c_int, String> {
    let fd = cvt(
        unsafe {
            libc::socket(
                libc::AF_BLUETOOTH,
                libc::SOCK_STREAM | libc::SOCK_CLOEXEC,
                0,
            )
        },
        "L2CAP socket",
    )?;
    if let Err(e) = listen_on(fd, psm) {
        unsafe { libc::close(fd) };
        return Err(e);
    }
    eprintln!("bledropd: L2CAP listening on PSM {psm} (blocking accept)");
    Ok(fd)
}

fn listen_on(fd: libc::c_int, psm: u16) -> Result<(), String> {
    let security = BtSecurity {
        level: BT_SECURITY_LOW,
        key_size: 0,
    };
    setsockopt(fd, SOL_BLUETOOTH, BT_SECURITY, &security)
        .map_err(|e| format!("L2CAP security: {e}"))?;
    // Any local address. Binding the adapter's own address steals the LE link
    // from ATT, and the phone then disconnects with no GATT.
    let addr = SockAddrL2 {
        family: libc::AF_BLUETOOTH as libc::sa_family_t,
        psm: psm.to_le(),
        bdaddr: [0; 6],
        cid: 0,
        bdaddr_type: BDADDR_LE_PUBLIC,
    };
    // Named before the call: nothing may run between bind and the errno read.
    let what = format!("L2CAP bind PSM {psm}");
    cvt(
        unsafe {
            libc::bind(
                fd,
                &addr as *const _ as *const libc::sockaddr,
                std::mem::size_of::<SockAddrL2>() as libc::socklen_t,
            )
        },
        &what,
    )?;
    // BT_MODE before bind returns EINVAL on this kernel.
    setsockopt(fd, SOL_BLUETOOTH, BT_MODE, &BT_MODE_LE_FLOWCTL)
        .map_err(|e| format!("L2CAP credit-based mode: {e}"))?;
    setsockopt(fd, SOL_BLUETOOTH, BT_RCVMTU, &RCV_MTU)
        .map_err(|e| format!("L2CAP receive MTU: {e}"))?;
    let wake = libc::timeval {
        tv_sec: 0,
        tv_usec: ACCEPT_WAKE.as_micros() as libc::suseconds_t,
    };
    setsockopt(fd, libc::SOL_SOCKET, libc::SO_RCVTIMEO, &wake)
        .map_err(|e| format!("L2CAP accept timeout: {e}"))?;
    cvt(unsafe { libc::listen(fd, 4) }, "L2CAP listen")?;
    Ok(())
}

fn setsockopt<T>(fd: libc::c_int, level: i32, name: i32, value: &T) -> std::io::Result<()> {
    let rc = unsafe {
        libc::setsockopt(
            fd,
            level,
            name,
            value as *const T as *const libc::c_void,
            std::mem::size_of::<T>() as libc::socklen_t,
        )
    };
    if rc != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

/// Listens on `psm` and hands each accepted channel to `on_client` with its peer address,
/// on a runtime task, from a blocking accept.
pub(crate) fn spawn_accept(
    psm: u16,
    on_client: impl Fn(Stream, String) + Send + 'static,
) -> Result<ListenGuard, String> {
    let fd = open_listener(psm)?;
    let runtime = tokio::runtime::Handle::current();
    let thread = std::thread::Builder::new()
        .name(format!("bledrop-l2cap-{psm}"))
        .spawn(move || loop {
            let mut addr = SockAddrL2 {
                family: 0,
                psm: 0,
                bdaddr: [0; 6],
                cid: 0,
                bdaddr_type: 0,
            };
            let mut len = std::mem::size_of::<SockAddrL2>() as libc::socklen_t;
            let client =
                unsafe { libc::accept(fd, &mut addr as *mut _ as *mut libc::sockaddr, &mut len) };
            if client < 0 {
                let err = std::io::Error::last_os_error();
                match err.raw_os_error() {
                    Some(libc::EINTR | libc::EAGAIN) => continue,
                    Some(libc::EBADFD) => break,
                    _ => {
                        eprintln!("bledropd: L2CAP accept on PSM {psm}: {err}");
                        break;
                    }
                }
            }
            if let Err(e) = prepare_client(client) {
                eprintln!("bledropd: L2CAP client: {e}");
                unsafe { libc::close(client) };
                continue;
            }
            let peer = format_addr(&addr);
            let stream = {
                let _guard = runtime.enter();
                unsafe { Stream::from_raw_fd(client) }
            };
            match stream {
                Ok(stream) => {
                    let _guard = runtime.enter();
                    on_client(stream, peer);
                }
                Err(_) => eprintln!("bledropd: L2CAP client socket: could not take ownership"),
            }
        })
        .map_err(|e| {
            unsafe { libc::close(fd) };
            e.to_string()
        })?;
    Ok(ListenGuard {
        fd,
        thread: Some(thread),
    })
}

pub(crate) fn prepare_client(fd: libc::c_int) -> Result<(), String> {
    // The listener sets BT_RCVMTU before accept. On this kernel the accepted
    // socket refuses the same setsockopt with EISCONN. That is the MTU already
    // being fixed, not a failed channel — closing the fd here drops the phone
    // after a single GATT frame.
    if let Err(e) = setsockopt(fd, SOL_BLUETOOTH, BT_RCVMTU, &RCV_MTU) {
        if e.raw_os_error() != Some(libc::EISCONN) {
            return Err(format!("L2CAP receive MTU: {e}"));
        }
    }
    log_rcv_mtu(fd);
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 {
        return Err(std::io::Error::last_os_error().to_string());
    }
    if unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        return Err(std::io::Error::last_os_error().to_string());
    }
    Ok(())
}

fn log_rcv_mtu(fd: libc::c_int) {
    let mut mtu: u16 = 0;
    let mut len = std::mem::size_of::<u16>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            fd,
            SOL_BLUETOOTH,
            BT_RCVMTU,
            &mut mtu as *mut _ as *mut libc::c_void,
            &mut len,
        )
    };
    if rc == 0 {
        eprintln!("bledropd: L2CAP client receive MTU {mtu}");
    }
}

pub(crate) fn format_addr(addr: &SockAddrL2) -> String {
    let b = addr.bdaddr;
    format!(
        "{:02X}:{:02X}:{:02X}:{:02X}:{:02X}:{:02X}",
        b[5], b[4], b[3], b[2], b[1], b[0]
    )
}

fn cvt(rc: libc::c_int, what: &str) -> Result<libc::c_int, String> {
    if rc < 0 {
        Err(format!("{what}: {}", std::io::Error::last_os_error()))
    } else {
        Ok(rc)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn setsockopt_passes_the_value_and_its_size() {
        let fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_DGRAM | libc::SOCK_CLOEXEC, 0) };
        assert!(fd >= 0);
        let wake = libc::timeval {
            tv_sec: 0,
            tv_usec: 500_000,
        };
        setsockopt(fd, libc::SOL_SOCKET, libc::SO_RCVTIMEO, &wake).unwrap();
        let mut got = libc::timeval {
            tv_sec: 9,
            tv_usec: 9,
        };
        let mut len = std::mem::size_of::<libc::timeval>() as libc::socklen_t;
        let rc = unsafe {
            libc::getsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_RCVTIMEO,
                &mut got as *mut _ as *mut libc::c_void,
                &mut len,
            )
        };
        assert_eq!((rc, got.tv_sec, got.tv_usec), (0, 0, 500_000));
        let err = setsockopt(fd, SOL_BLUETOOTH, BT_MODE, &BT_MODE_LE_FLOWCTL).unwrap_err();
        assert_eq!(err.raw_os_error(), Some(libc::ENOPROTOOPT));
        unsafe { libc::close(fd) };
        assert_eq!(
            cvt(-1, "L2CAP listen").unwrap_err().split(':').next(),
            Some("L2CAP listen")
        );
        assert_eq!(std::mem::size_of::<BtSecurity>(), 2);
        assert_eq!(std::mem::size_of::<SockAddrL2>(), 14);
    }
}

// ==================== L2CAP CoC client (desk → receiver) ====================
//
// Used by send.rs to reach a receiver's v3 CoC.

const COC_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

/// Connect an insecure LE credit-based CoC to `psm` on `addr`.
///
/// Mirrors `linux_l2cap.py:_open_coc`: bind any LE address first, then set
/// `BT_MODE = LE_FLOWCTL` (kernel rejects it before bind), then connect.
pub async fn connect_coc(
    addr: Address,
    addr_type: AddressType,
    psm: u16,
) -> Result<Stream, String> {
    let socket = Socket::<Stream>::new_stream().map_err(|e| format!("L2CAP socket: {e}"))?;
    socket
        .set_security(Security {
            level: SecurityLevel::Low,
            key_size: 0,
        })
        .map_err(|e| format!("L2CAP security: {e}"))?;
    // Bind to any LE local address (PSM 0 → kernel assigns ephemeral).
    socket
        .bind(L2SocketAddr::any_le())
        .map_err(|e| format!("L2CAP bind: {e}"))?;
    // BT_MODE after bind or the kernel returns EINVAL (same as the listener).
    socket
        .set_flow_control(FlowControl::Le)
        .map_err(|e| format!("L2CAP flow control: {e}"))?;
    socket
        .set_recv_mtu(RCV_MTU)
        .map_err(|e| format!("L2CAP recv MTU: {e}"))?;
    let target = L2SocketAddr::new(addr, addr_type, psm);
    eprintln!("bledropd: L2CAP CoC connecting to {addr} psm={psm}");
    tokio::time::timeout(COC_CONNECT_TIMEOUT, socket.connect(target))
        .await
        .map_err(|_| "L2CAP CoC connect timed out".to_string())?
        .map_err(|e| format!("L2CAP CoC connect psm={psm}: {e}"))
}
