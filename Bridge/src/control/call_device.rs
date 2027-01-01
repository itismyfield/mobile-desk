use serde::{Deserialize, Serialize};
use std::net::{IpAddr, SocketAddr};

pub const CALL_DEVICE_ENV: &str = "CONTROL_CTL_CALL_DEVICE";
pub const CALL_DEVICE_UNKNOWN: &str = "The device on this call cannot be controlled. More than one device is paired with this Mac and this call did not say which one it is from. Nothing was sent to any device. To control it, update Mobile Desk on that device, turn on Mobile Desk VPN there and call again.";

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct CallDevice {
    pub addresses: Vec<SocketAddr>,
    pub only: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CallTarget {
    Setup,
    SetupProxy,
    OwnProxy,
    Unknown,
}

fn is_tailnet(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => ip.octets()[0] == 100 && ip.octets()[1] & 0xc0 == 64,
        IpAddr::V6(ip) => ip.segments()[..3] == [0xfd7a, 0x115c, 0xa1e0],
    }
}

impl CallDevice {
    pub fn is_unknown(&self) -> bool {
        !self.only && self.addresses.is_empty()
    }

    pub async fn target(&self, setup_proxy: Option<&str>) -> CallTarget {
        let setup: Vec<SocketAddr> = match setup_proxy {
            Some(addr) => tokio::net::lookup_host(addr.trim())
                .await
                .map(Iterator::collect)
                .unwrap_or_default(),
            None => Vec::new(),
        };
        let same = setup.iter().any(|addr| self.addresses.contains(addr));
        let other = setup.iter().any(|addr| is_tailnet(addr.ip()));
        match (self.only, self.addresses.is_empty()) {
            (true, true) => CallTarget::Setup,
            (false, true) => CallTarget::Unknown,
            (true, false) if same || !other => CallTarget::Setup,
            (false, false) if same => CallTarget::SetupProxy,
            _ => CallTarget::OwnProxy,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn device(addresses: &[&str], only: bool) -> CallDevice {
        CallDevice {
            addresses: addresses.iter().map(|addr| addr.parse().unwrap()).collect(),
            only,
        }
    }

    #[tokio::test]
    async fn a_call_keeps_the_setup_only_for_the_device_it_belongs_to() {
        let tablet = ["100.64.0.2:49202", "[fd7a:115c:a1e0::2]:49202"];
        for (addresses, only, setup, target) in [
            (&tablet[..], false, Some(tablet[0]), CallTarget::SetupProxy),
            (&tablet, false, Some(tablet[1]), CallTarget::SetupProxy),
            (&tablet, true, Some(tablet[1]), CallTarget::Setup),
            (
                &tablet,
                false,
                Some("100.64.0.1:49202"),
                CallTarget::OwnProxy,
            ),
            (
                &tablet,
                true,
                Some("100.64.0.1:49202"),
                CallTarget::OwnProxy,
            ),
            (
                &tablet,
                true,
                Some("[fd7a:115c:a1e0::1]:49202"),
                CallTarget::OwnProxy,
            ),
            (&tablet, false, None, CallTarget::OwnProxy),
            (&tablet, true, None, CallTarget::Setup),
            (&tablet, true, Some("127.0.0.1:49202"), CallTarget::Setup),
            (&[], true, Some("100.64.0.1:49202"), CallTarget::Setup),
            (&[], false, Some("100.64.0.1:49202"), CallTarget::Unknown),
            (&[], false, None, CallTarget::Unknown),
        ] {
            let call = device(addresses, only);
            assert_eq!(call.target(setup).await, target, "{call:?} {setup:?}");
        }
    }
}
