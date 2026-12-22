//! The developer disk image: the part of iOS that holds the debugger. It isn't on a device
//! until something mounts it, and it's gone again after a restart.
//!
//! Since iOS 26.4 the image is a "cryptex" that the device only accepts with a ticket Apple
//! signs for that one device. Nimbus mounts that kind. Xcode ships the image; on a device,
//! Nimbus uses the copy its Mac sent along.

use crate::device::{self, Tunnel};
use crate::{config, io};
use anyhow::{Result, anyhow, bail};
use idevice::cryptexd::{self, Cryptex1Assets};
use std::path::PathBuf;
use std::time::Duration;

/// The debugger's service only shows up once the image is mounted.
const DEBUG_SERVICE: &str = "com.apple.internal.dt.remote.debugproxy";
const CRYPTEX_SERVICE: &str = "com.apple.security.cryptexd.remote";
/// Where Xcode keeps the image on a Mac.
const XCODE_IMAGE: &str = "/Library/Developer/DeveloperDiskImages/iOS_DDI/Restore";

pub fn is_mounted(tunnel: &Tunnel) -> bool {
    tunnel.services.services.contains_key(DEBUG_SERVICE)
}

/// The folder with the image: the one the app passed in, or else Xcode's.
pub fn image_folder() -> Option<PathBuf> {
    let folder = config::get()
        .ddi_dir
        .unwrap_or_else(|| PathBuf::from(XCODE_IMAGE));
    folder
        .join("BuildManifest.plist")
        .is_file()
        .then_some(folder)
}

/// Mounts the image. The list of services in `tunnel` is from before the mount, so open a new
/// tunnel to use the debugger.
async fn mount(tunnel: &mut Tunnel) -> Result<()> {
    if !tunnel.services.services.contains_key(CRYPTEX_SERVICE) {
        bail!(
            "Nimbus can only mount the developer disk image on iOS 26.4 and later. On older \
             versions, connect the device to a Mac with Xcode open; that mounts it."
        );
    }
    let folder = image_folder().ok_or_else(|| {
        anyhow!(
            "Nimbus has no developer disk image to mount. It comes with Xcode: install Xcode on \
             your Mac, then let Nimbus on the Mac copy your apps to this device again."
        )
    })?;
    let assets = Cryptex1Assets::load(&folder)
        .await
        .map_err(|e| anyhow!("The developer disk image is incomplete: {e}"))?;

    io::log("Mounting the developer disk image. Apple signs it for this device first…");
    cryptexd::install_ddi(&mut tunnel.adapter, &mut tunnel.services, &assets)
        .await
        .map_err(|e| anyhow!("Couldn't mount the developer disk image: {e} ({e:?})"))?;
    io::log("The developer disk image is mounted.");
    Ok(())
}

/// How long each try at mounting gets. It normally takes a few seconds.
const TRIES: [Duration; 4] = [
    Duration::from_secs(10),
    Duration::from_secs(10),
    Duration::from_secs(20),
    Duration::from_secs(30),
];
/// Opening a tunnel takes several steps.
const TUNNEL_TIMEOUT: Duration = Duration::from_secs(20);

async fn tunnel(udid: &str) -> Result<Tunnel> {
    tokio::time::timeout(TUNNEL_TIMEOUT, device::tunnel_for(Some(udid)))
        .await
        .map_err(|_| anyhow!("The connection to the device didn't answer."))?
}

/// A tunnel to a device with the image mounted, mounting it first when needed: a restart or an
/// iOS update removes it.
///
/// Now and then, about one time in ten on iOS 27.3, the device takes in the whole image and then
/// never answers, or says it couldn't mount it. Another try over a new connection works.
pub async fn mounted_tunnel(udid: &str) -> Result<Tunnel> {
    let mut problem = None;
    for (attempt, limit) in TRIES.into_iter().enumerate() {
        if attempt > 0 {
            io::log("Mounting the developer disk image didn't work. Trying again…");
        }
        let mut connection = tunnel(udid).await?;
        if is_mounted(&connection) {
            return Ok(connection);
        }
        // Without an image or a way to mount it, trying again won't help. This says which.
        if image_folder().is_none() || !connection.services.services.contains_key(CRYPTEX_SERVICE) {
            mount(&mut connection).await?;
        }
        match tokio::time::timeout(limit, mount(&mut connection)).await {
            // Its services show up in a fresh list, which the next round gets.
            Ok(Ok(())) => {
                drop(connection);
                let connection = tunnel(udid).await?;
                if is_mounted(&connection) {
                    return Ok(connection);
                }
                problem = Some(anyhow!(
                    "The developer disk image is mounted, but the device still offers no developer services."
                ));
            }
            Ok(Err(error)) => problem = Some(error),
            Err(_) => {
                problem = Some(anyhow!(
                    "The device didn't answer while mounting the developer disk image. Restart it and try again."
                ));
            }
        }
    }
    Err(problem.unwrap_or_else(|| anyhow!("Couldn't mount the developer disk image.")))
}

/// Unmounts the image, which is what a restart does. For trying the mount again.
pub async fn unmount(tunnel: &mut Tunnel) -> Result<()> {
    let Some(installed) = cryptexd::installed_ddi(&mut tunnel.adapter, &mut tunnel.services)
        .await
        .map_err(|e| anyhow!("Can't read what's mounted: {e}"))?
    else {
        io::log("The developer disk image isn't mounted.");
        return Ok(());
    };
    use idevice::RsdService as _;
    let client: cryptexd::CryptexdClient<Box<dyn idevice::ReadWrite>> =
        cryptexd::CryptexdClient::connect_rsd(&mut tunnel.adapter, &mut tunnel.services)
            .await
            .map_err(|e| anyhow!("Can't reach the device: {e}"))?;
    client
        .uninstall(&installed.identifier, Some(&installed.version))
        .await
        .map_err(|e| anyhow!("Couldn't unmount the developer disk image: {e} ({e:?})"))?;
    io::log("The developer disk image is unmounted.");
    Ok(())
}
