use crate::{Result, Status::*, route::check_pair};
use socket2::{SockRef, Type};
use std::{
    net::{IpAddr, SocketAddr},
    os::fd::BorrowedFd,
    ptr,
};

fn same_device(addr: SocketAddr) -> bool {
    let ip = addr.ip().to_canonical();
    if ip.is_unspecified() || ip.is_multicast() {
        return false;
    }
    let mut head = ptr::null_mut();
    // SAFETY: head points to a writable list pointer, released below on success.
    if unsafe { libc::getifaddrs(&mut head) } != 0 {
        return false;
    }
    let mut p = head;
    let mut found = false;
    while !p.is_null() {
        // SAFETY: p belongs to the live list obtained from getifaddrs.
        let entry = unsafe { &*p };
        p = entry.ifa_next;
        let a = entry.ifa_addr;
        if a.is_null() || entry.ifa_flags as i32 & libc::IFF_UP == 0 {
            continue;
        }
        // SAFETY: a is a non-null interface address valid until freeifaddrs.
        match unsafe { (*a).sa_family as i32 } {
            libc::AF_INET => {
                // SAFETY: AF_INET identifies a sockaddr_in.
                let v = unsafe { &*a.cast::<libc::sockaddr_in>() };
                found = ip == IpAddr::from(v.sin_addr.s_addr.to_ne_bytes());
            }
            libc::AF_INET6 => {
                // SAFETY: AF_INET6 identifies a sockaddr_in6.
                let v = unsafe { &*a.cast::<libc::sockaddr_in6>() };
                let candidate = IpAddr::from(v.sin6_addr.s6_addr).to_canonical();
                let scope_ok = match addr {
                    SocketAddr::V6(s) if s.ip().is_unicast_link_local() => {
                        if entry.ifa_name.is_null() {
                            false
                        } else {
                            // SAFETY: the interface list owns this null-terminated name.
                            let index = unsafe { libc::if_nametoindex(entry.ifa_name) };
                            index != 0 && index == s.scope_id()
                        }
                    }
                    _ => true,
                };
                found = candidate == ip && scope_ok;
            }
            _ => {}
        }
        if found {
            break;
        }
    }
    // SAFETY: head is the unchanged successful getifaddrs result.
    unsafe { libc::freeifaddrs(head) }
    found
}

pub(super) fn inspect(fd: i32, enroll: bool) -> Result<SocketAddr> {
    // SAFETY: F_GETFD only queries the integer descriptor and takes no extra argument.
    if fd < 0 || unsafe { libc::fcntl(fd, libc::F_GETFD) } < 0 {
        return Err(Invalid);
    }
    // SAFETY: the caller retains a live descriptor for this call.
    let borrowed = unsafe { BorrowedFd::borrow_raw(fd) };
    let socket = SockRef::from(&borrowed);
    if socket.r#type().ok() != Some(Type::STREAM)
        || socket.take_error().map_err(|_| Transport)?.is_some()
    {
        return Err(Transport);
    }
    let local = socket
        .local_addr()
        .ok()
        .and_then(|a| a.as_socket())
        .ok_or(Transport)?;
    let peer = socket
        .peer_addr()
        .ok()
        .and_then(|a| a.as_socket())
        .ok_or(Transport)?;
    if enroll {
        if !same_device(local) || !same_device(peer) {
            return Err(Blocked);
        }
    } else {
        check_pair(local, peer).map_err(|_| Transport)?;
    }
    Ok(peer)
}
