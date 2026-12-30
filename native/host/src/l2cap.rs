//! Linux L2CAP sockets: the address layout both the ATT client and the data
//! channel use, the client for a receiver's LE data channel, and the listener
//! a receiver offers one on (SPEC §3). Blocking calls. Run them off the async runtime.

use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::time::Duration;

const BTPROTO_L2CAP: libc::c_int = 0;
pub(crate) const SOL_BLUETOOTH: libc::c_int = 274;
pub(crate) const BT_SECURITY: libc::c_int = 4;
pub(crate) const BT_SECURITY_LOW: u8 = 1;
const BT_RCVMTU: libc::c_int = 13;
const BT_SNDMTU: libc::c_int = 14;
const BT_MODE: libc::c_int = 15;
const BT_MODE_LE_FLOWCTL: u8 = 0x03;
pub(crate) const BDADDR_LE_PUBLIC: u8 = 1;
pub(crate) const BDADDR_LE_RANDOM: u8 = 2;
/// bledropd and iOS accept 2048. They refuse 16 KiB.
const RCV_MTU: u16 = 2048;
/// CoreBluetooth and Android write at most 512 at a time, and one larger write fails with EMSGSIZE.
const WRITE_CHUNK: usize = 512;
const CONNECT_WAIT: Duration = Duration::from_secs(8);
const READ_SLICE: Duration = Duration::from_millis(500);
/// A sender that never reads must not hold a write forever.
const ACCEPTED_WRITE_WAIT: Duration = Duration::from_secs(2);

/// `struct sockaddr_l2`, 14 bytes.
#[repr(C)]
pub(crate) struct SockAddrL2 {
    family: libc::sa_family_t,
    psm: u16,
    bdaddr: [u8; 6],
    pub(crate) cid: u16,
    bdaddr_type: u8,
}

/// The kernel wants the address least significant byte first.
pub(crate) fn sockaddr(psm: u16, address: [u8; 6], bdaddr_type: u8) -> SockAddrL2 {
    let mut bdaddr = address;
    bdaddr.reverse();
    SockAddrL2 {
        family: libc::AF_BLUETOOTH as libc::sa_family_t,
        psm: psm.to_le(),
        bdaddr,
        cid: 0,
        bdaddr_type,
    }
}

fn check(rc: libc::c_int, what: &str) -> Result<libc::c_int, String> {
    if rc < 0 {
        Err(format!("L2CAP {what}: {}", io::Error::last_os_error()))
    } else {
        Ok(rc)
    }
}

fn setsockopt<T>(
    fd: &OwnedFd,
    level: libc::c_int,
    name: libc::c_int,
    value: &T,
    what: &str,
) -> Result<(), String> {
    let size = std::mem::size_of::<T>() as libc::socklen_t;
    check(
        unsafe {
            libc::setsockopt(
                fd.as_raw_fd(),
                level,
                name,
                (value as *const T).cast(),
                size,
            )
        },
        what,
    )
    .map(|_| ())
}

fn timeval(wait: Duration) -> libc::timeval {
    libc::timeval {
        tv_sec: wait.as_secs() as libc::time_t,
        tv_usec: wait.subsec_micros() as libc::suseconds_t,
    }
}

/// One open channel. Dropping it closes the socket.
pub struct Coc {
    fd: OwnedFd,
    chunk: usize,
}

impl Coc {
    /// Open an insecure LE credit-based channel to `psm`. `address` reads left to right as printed.
    /// It needs the LE connection that GATT or the ATT socket already holds.
    pub fn open(address: [u8; 6], random: bool, psm: u16) -> Result<Coc, String> {
        let raw = check(
            unsafe {
                libc::socket(
                    libc::AF_BLUETOOTH,
                    libc::SOCK_STREAM | libc::SOCK_CLOEXEC,
                    BTPROTO_L2CAP,
                )
            },
            "socket",
        )?;
        let fd = unsafe { OwnedFd::from_raw_fd(raw) };
        setsockopt(
            &fd,
            SOL_BLUETOOTH,
            BT_SECURITY,
            &[BT_SECURITY_LOW, 0u8],
            "security",
        )?;
        // Bind to any local LE address. Naming the adapter's own address can take the ATT link from the phone.
        let local = sockaddr(0, [0; 6], BDADDR_LE_PUBLIC);
        let len = std::mem::size_of::<SockAddrL2>() as libc::socklen_t;
        check(
            unsafe { libc::bind(fd.as_raw_fd(), (&local as *const SockAddrL2).cast(), len) },
            "bind",
        )?;
        // The mode is refused before the bind.
        setsockopt(&fd, SOL_BLUETOOTH, BT_MODE, &BT_MODE_LE_FLOWCTL, "mode")?;
        setsockopt(&fd, SOL_BLUETOOTH, BT_RCVMTU, &RCV_MTU, "receive MTU")?;
        setsockopt(
            &fd,
            libc::SOL_SOCKET,
            libc::SO_SNDTIMEO,
            &timeval(CONNECT_WAIT),
            "send timeout",
        )?;
        let remote = sockaddr(
            psm,
            address,
            if random {
                BDADDR_LE_RANDOM
            } else {
                BDADDR_LE_PUBLIC
            },
        );
        check(
            unsafe { libc::connect(fd.as_raw_fd(), (&remote as *const SockAddrL2).cast(), len) },
            &format!("connect PSM {psm}"),
        )?;
        setsockopt(
            &fd,
            libc::SOL_SOCKET,
            libc::SO_RCVTIMEO,
            &timeval(READ_SLICE),
            "receive timeout",
        )?;

        Ok(Coc::connected(fd))
    }

    fn connected(fd: OwnedFd) -> Coc {
        let mut mtu = 0u16;
        let mut size = std::mem::size_of::<u16>() as libc::socklen_t;
        let got = unsafe {
            libc::getsockopt(
                fd.as_raw_fd(),
                SOL_BLUETOOTH,
                BT_SNDMTU,
                (&mut mtu as *mut u16).cast(),
                &mut size,
            )
        };
        let chunk = if got < 0 || mtu < 20 {
            WRITE_CHUNK
        } else {
            (mtu as usize).min(WRITE_CHUNK)
        };
        Coc { fd, chunk }
    }

    /// What arrived, or an empty buffer when nothing did within half a second.
    pub fn read_some(&self) -> Result<Vec<u8>, String> {
        let mut buf = vec![0u8; RCV_MTU as usize];
        let n = unsafe { libc::read(self.fd.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len()) };
        match n {
            0 => Err("L2CAP read closed".to_string()),
            n if n > 0 => {
                buf.truncate(n as usize);
                Ok(buf)
            }
            _ => {
                let e = io::Error::last_os_error();
                let timed_out = matches!(
                    e.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                );
                if timed_out {
                    Ok(Vec::new())
                } else {
                    Err(format!("L2CAP read failed: {e}"))
                }
            }
        }
    }

    pub fn write_all(&self, data: &[u8]) -> Result<(), String> {
        let mut sent = 0;
        while sent < data.len() {
            let piece = &data[sent..data.len().min(sent + self.chunk)];
            let n = unsafe { libc::write(self.fd.as_raw_fd(), piece.as_ptr().cast(), piece.len()) };
            if n <= 0 {
                return Err(format!(
                    "L2CAP write failed at {sent}/{}: {}",
                    data.len(),
                    io::Error::last_os_error()
                ));
            }
            sent += n as usize;
        }
        Ok(())
    }
}

/// A listening LE credit-based channel. Dropping it closes the socket.
pub struct Listener {
    fd: OwnedFd,
    /// The PSM senders connect to. It goes into INFO.
    pub psm: u16,
}

impl Listener {
    /// Listen on a PSM the kernel picks, so two receivers on one machine do not collide.
    pub fn open() -> Result<Listener, String> {
        let raw = check(
            unsafe {
                libc::socket(
                    libc::AF_BLUETOOTH,
                    libc::SOCK_STREAM | libc::SOCK_CLOEXEC,
                    BTPROTO_L2CAP,
                )
            },
            "socket",
        )?;
        let fd = unsafe { OwnedFd::from_raw_fd(raw) };
        setsockopt(
            &fd,
            SOL_BLUETOOTH,
            BT_SECURITY,
            &[BT_SECURITY_LOW, 0u8],
            "security",
        )?;
        // Any local address. Naming the adapter's own takes the LE link from ATT, and the phone hangs up.
        let local = sockaddr(0, [0; 6], BDADDR_LE_PUBLIC);
        let len = std::mem::size_of::<SockAddrL2>() as libc::socklen_t;
        check(
            unsafe { libc::bind(fd.as_raw_fd(), (&local as *const SockAddrL2).cast(), len) },
            "bind",
        )?;
        // The mode is refused before the bind.
        setsockopt(&fd, SOL_BLUETOOTH, BT_MODE, &BT_MODE_LE_FLOWCTL, "mode")?;
        setsockopt(&fd, SOL_BLUETOOTH, BT_RCVMTU, &RCV_MTU, "receive MTU")?;
        // An accept that wakes up, so the thread around it can stop.
        setsockopt(
            &fd,
            libc::SOL_SOCKET,
            libc::SO_RCVTIMEO,
            &timeval(READ_SLICE),
            "accept timeout",
        )?;
        check(unsafe { libc::listen(fd.as_raw_fd(), 4) }, "listen")?;
        let mut bound = sockaddr(0, [0; 6], 0);
        let mut size = len;
        check(
            unsafe {
                libc::getsockname(
                    fd.as_raw_fd(),
                    (&mut bound as *mut SockAddrL2).cast(),
                    &mut size,
                )
            },
            "getsockname",
        )?;
        let psm = u16::from_le(bound.psm);
        if psm == 0 {
            return Err("L2CAP listen: the kernel assigned no PSM".into());
        }
        Ok(Listener { fd, psm })
    }

    /// The next sender's channel and its address, or `None` when none came within half a second.
    pub fn accept(&self) -> Result<Option<(Coc, String)>, String> {
        let mut peer = sockaddr(0, [0; 6], 0);
        let mut size = std::mem::size_of::<SockAddrL2>() as libc::socklen_t;
        let raw = unsafe {
            libc::accept4(
                self.fd.as_raw_fd(),
                (&mut peer as *mut SockAddrL2).cast(),
                &mut size,
                libc::SOCK_CLOEXEC,
            )
        };
        if raw < 0 {
            let e = io::Error::last_os_error();
            let again = matches!(
                e.kind(),
                io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut | io::ErrorKind::Interrupted
            );
            return if again {
                Ok(None)
            } else {
                Err(format!("L2CAP accept: {e}"))
            };
        }
        let fd = unsafe { OwnedFd::from_raw_fd(raw) };
        setsockopt(
            &fd,
            libc::SOL_SOCKET,
            libc::SO_RCVTIMEO,
            &timeval(READ_SLICE),
            "receive timeout",
        )?;
        setsockopt(
            &fd,
            libc::SOL_SOCKET,
            libc::SO_SNDTIMEO,
            &timeval(ACCEPTED_WRITE_WAIT),
            "send timeout",
        )?;
        let mut address = peer.bdaddr;
        address.reverse();
        let text = address
            .iter()
            .map(|b| format!("{b:02X}"))
            .collect::<Vec<_>>()
            .join(":");
        Ok(Some((Coc::connected(fd), text)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_socket_address_is_the_14_bytes_the_kernel_reads() {
        assert_eq!(std::mem::size_of::<SockAddrL2>(), 14);
        let addr = sockaddr(0x81, [0x4C, 0xE9, 0x37, 0x04, 0x64, 0xBC], BDADDR_LE_RANDOM);
        let bytes: [u8; 14] = unsafe { std::mem::transmute(addr) };
        assert_eq!(
            bytes[..13],
            [31, 0, 0x81, 0, 0xBC, 0x64, 0x04, 0x37, 0xE9, 0x4C, 0, 0, 2]
        );
    }
}
