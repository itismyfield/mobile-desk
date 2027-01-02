#![deny(unsafe_op_in_unsafe_fn)]
mod control;
pub mod ddi;
mod device;
mod ffi;
pub mod input;
mod pairing;
pub mod proxy;
pub mod registration;
pub mod route;
pub mod screen_text;
pub mod typing;
pub use control::{Cancel, Deadline, now as continuous_time_ns};

#[repr(i32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    Success = 0,
    Invalid = 1,
    Unsupported = 2,
    Blocked = 3,
    Cancelled = 4,
    Expired = 5,
    Transport = 6,
    Rejected = 7,
    Unverified = 8,
    Mismatch = 9,
    Protocol = 10,
    Internal = 11,
    TextUnconfirmed = 12,
    NameNotUnique = 13,
}

#[repr(u32)]
#[derive(Clone, Copy)]
enum Stage {
    None,
    Identify,
    Trust,
    Peer,
    Follow,
    Tunnel,
    ServiceDiscovery,
    Service,
    Input,
}

#[repr(i32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Delivery {
    NotSent,
    Accepted,
    Failed,
    Uncertain,
    Submitted = 4,
}

type Result<T> = std::result::Result<T, Status>;
pub type Secret = zeroize::Zeroizing<Vec<u8>>;

impl From<idevice::IdeviceError> for Status {
    fn from(err: idevice::IdeviceError) -> Self {
        match err {
            idevice::IdeviceError::Socket(_) => Self::Transport,
            idevice::IdeviceError::ServiceNotFound => Self::Unsupported,
            _ => Self::Protocol,
        }
    }
}
