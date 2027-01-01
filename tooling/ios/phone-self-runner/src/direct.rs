//! Direct Connection (autodisable6): reach this iPhone's own lockdownd
//! without a loopback VPN, then CoreDeviceProxy -> RSD as usual.
//! Technique learned from SideInstaller by FrizzleM / iLoader X
//! (github.com/FrizzleM/SideInstaller, github.com/iamgasgass/iLoaderX);
//! this is an independent implementation of the socket approach:
//! an IPv6 socket with IPV6_V6ONLY off, bound to lo0, dialling the
//! phone's own Wi-Fi/hotspot IPv4 in mapped form (::ffff:a.b.c.d).
use std::future::Future;
use std::io;
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV6};
use std::pin::Pin;
use std::time::Duration;

use idevice::heartbeat::HeartbeatClient;
use idevice::pairing_file::PairingFile;
use idevice::provider::IdeviceProvider;
use idevice::rsd::RsdHandshake;
use idevice::core_device_proxy::CoreDeviceProxy;
use idevice::{Idevice, IdeviceError, IdeviceService};
use tokio::net::{TcpSocket, TcpStream};
use tokio::time::timeout;

use crate::{Failure, TUNNEL};

const CONNECT_LIMIT: Duration = Duration::from_secs(5);

fn socket() -> io::Result<TcpSocket> {
    let socket = TcpSocket::new_v6()?;
    set_int(&socket, libc::IPV6_V6ONLY, 0)?;
    #[cfg(target_vendor = "apple")]
    {
        let lo0 = unsafe { libc::if_nametoindex(c"lo0".as_ptr()) };
        if lo0 == 0 {
            return Err(io::Error::last_os_error());
        }
        set_int(&socket, libc::IPV6_BOUND_IF, lo0 as libc::c_int)?;
    }
    Ok(socket)
}

fn set_int(socket: &TcpSocket, option: libc::c_int, value: libc::c_int) -> io::Result<()> {
    use std::os::fd::AsRawFd;
    let result = unsafe {
        libc::setsockopt(
            socket.as_raw_fd(),
            libc::IPPROTO_IPV6,
            option,
            (&value as *const libc::c_int).cast::<std::ffi::c_void>(),
            size_of::<libc::c_int>() as libc::socklen_t,
        )
    };
    if result == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
}

async fn dial(ip: Ipv4Addr, port: u16) -> io::Result<TcpStream> {
    let socket = socket()?;
    let target = SocketAddr::V6(SocketAddrV6::new(ip.to_ipv6_mapped(), port, 0, 0));
    match timeout(CONNECT_LIMIT, socket.connect(target)).await {
        Ok(connected) => connected,
        Err(_) => Err(io::Error::from(io::ErrorKind::TimedOut)),
    }
}

#[derive(Debug)]
struct DirectProvider {
    ip: Ipv4Addr,
    pairing_file: PairingFile,
}

impl IdeviceProvider for DirectProvider {
    fn connect(
        &self,
        port: u16,
    ) -> Pin<Box<dyn Future<Output = Result<Idevice, IdeviceError>> + Send>> {
        let ip = self.ip;
        Box::pin(async move {
            let stream = dial(ip, port).await?;
            Ok(Idevice::new(Box::new(stream), "dsh-go-direct"))
        })
    }
    fn label(&self) -> &str {
        "dsh-go-direct"
    }
    fn get_pairing_file(
        &self,
    ) -> Pin<Box<dyn Future<Output = Result<PairingFile, IdeviceError>> + Send>> {
        let pairing_file = self.pairing_file.clone();
        Box::pin(async move { Ok(pairing_file) })
    }
}

/// Keepalive guard: dropping it stops the heartbeat task, which closes
/// the tunnel a few seconds later, so Tunnel owns it for its lifetime.
pub(crate) struct DirectKeepalive {
    task: tokio::task::JoinHandle<()>,
}
impl Drop for DirectKeepalive {
    fn drop(&mut self) {
        self.task.abort();
    }
}

/// lockdown session -> heartbeat -> CoreDeviceProxy tunnel -> RSD.
/// `report` receives autodisable6 direct stage names for diagnostics.
pub(crate) async fn connect_direct(
    pairing_bytes: &[u8],
    host: &str,
    report: impl Fn(&'static str),
) -> Result<(idevice::tcp::handle::AdapterHandle, RsdHandshake, u16, DirectKeepalive), Failure> {
    let ip: Ipv4Addr = host.parse().map_err(|_| TUNNEL)?;
    let pairing_file = PairingFile::from_bytes(pairing_bytes).map_err(|_| crate::PAIRING)?;
    report("directDial");
    let provider = DirectProvider { ip, pairing_file };
    // Heartbeat first: without it CoreDeviceProxy hangs up after TLS.
    let mut heartbeat = HeartbeatClient::connect(&provider).await.map_err(|_| TUNNEL)?;
    report("directHeartbeat");
    // Answer the first Marco before opening the tunnel (bounded).
    let first = timeout(Duration::from_secs(5), heartbeat.get_marco(15)).await;
    let mut interval = 15u64;
    if let Ok(Ok(value)) = first {
        interval = value;
        let _ = heartbeat.send_polo().await;
    }
    let task = tokio::spawn(async move {
        loop {
            match heartbeat.get_marco(interval + 5).await {
                Ok(value) => {
                    interval = value;
                    if heartbeat.send_polo().await.is_err() {
                        break;
                    }
                }
                // SleepyTime/timeout keep the loop; a dead connection ends it.
                Err(IdeviceError::Heartbeat(_)) => continue,
                Err(_) => break,
            }
        }
    });
    let keepalive = DirectKeepalive { task };
    let proxy = CoreDeviceProxy::connect(&provider).await.map_err(|_| TUNNEL)?;
    report("directTunnel");
    let rsd_port = proxy.tunnel_info().server_rsd_port;
    let adapter = proxy.create_software_tunnel().map_err(|_| TUNNEL)?;
    let mut adapter = adapter.to_async_handle();
    let stream = adapter.connect(rsd_port).await.map_err(|_| TUNNEL)?;
    let handshake = RsdHandshake::new(stream).await.map_err(|_| TUNNEL)?;
    report("directRsd");
    Ok((adapter, handshake, rsd_port, keepalive))
}
