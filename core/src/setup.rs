//! Setting up Nimbus on an iPhone or iPad from the Mac.
//!
//! The iPhone app talks to its own device through a loopback VPN, and needs a remote pairing
//! file to be allowed in. The Mac creates one and puts it in the app's Documents folder,
//! together with the Mac's identity so the app signs in to Apple the same way the Mac does.

use crate::{client_info, device, io};
use anyhow::{Result, anyhow};
use idevice::{
    IdeviceError, IdeviceService,
    afc::{AfcClient, errors::AfcError, opcode::AfcFopenMode},
    house_arrest::HouseArrestClient,
    installation_proxy::InstallationProxyClient,
    provider::{IdeviceProvider, UsbmuxdProvider},
    remote_pairing::{RemotePairingLockdownService, RpPairingFile},
};
use serde_json::json;
use std::collections::HashSet;
use std::time::Duration;

const PAIRING_FILE: &str = "/Documents/rp_pairing.plist";
const IDENTITY_FILE: &str = "/Documents/identity.json";
const SIGNING_FILE: &str = "/Documents/signing.json";
const LIBRARY_FILE: &str = "/Documents/library.json";
const IPA_FOLDER: &str = "/Documents/IPAs";
/// The developer disk image, so Nimbus on the device can mount it for JIT after a restart.
const DDI_FOLDER: &str = "/Documents/DDI";
/// Says which files make up the disk image. It differs between versions, though not in size.
const DDI_MANIFEST: &str = "BuildManifest.plist";
/// Written by Nimbus on the device: until when the apps it refreshed itself keep working.
const REFRESHED_FILE: &str = "/Documents/refreshed.json";
/// Written by Nimbus on the device: the apps it installed itself from .ipa files.
const LOCAL_LIBRARY_FILE: &str = "/Documents/local-library.json";
/// Where Nimbus on the device keeps the data of the apps it archived, in a folder for each.
const ARCHIVE_FOLDER: &str = "/Library/Application Support/Nimbus/Archive";
/// Where Nimbus on the device keeps each app as it signed it, as <bundle ID>.app.
const SIGNED_FOLDER: &str = "/Library/Application Support/Nimbus/Signed";
/// The lockdown pairing file of earlier versions, which devices no longer accept from themselves.
const OLD_PAIRING_FILE: &str = "/Documents/pairing.plist";
const PAIRING_TIMEOUT: Duration = Duration::from_secs(60);

/// The name the pairing-file command pairs under. A device keeps one pairing per name, so
/// pairing as "Nimbus" here would replace the pairing of Nimbus on the device and lock it out.
const TEST_HOST_NAME: &str = "Nimbus (Mac)";

/// Pairs with the device for remote connections and returns the pairing file.
async fn pair(provider: &UsbmuxdProvider, host_name: &str) -> Result<Vec<u8>> {
    let service = RemotePairingLockdownService::connect(provider as &dyn IdeviceProvider)
        .await
        .map_err(|e| {
            anyhow!("Can't start pairing. Connect your device with a cable and unlock it. ({e})")
        })?;
    let mut client = service
        .into_client(host_name)
        .map_err(|e| anyhow!("Can't start pairing: {e}"))?;

    let mut pairing = RpPairingFile::generate(host_name);
    // This Mac is already trusted, so the device doesn't ask for a code.
    tokio::time::timeout(
        PAIRING_TIMEOUT,
        client.connect(&mut pairing, async || "000000".to_string()),
    )
    .await
    .map_err(|_| anyhow!("Your device didn't answer. Unlock it and try again."))?
    .map_err(|e| anyhow!("Couldn't pair with your device: {e} ({e:?})"))?;
    Ok(pairing.to_bytes())
}

/// What lets Nimbus on the device sign in and sign like this Mac does, as stored values by key:
/// the signing key of the Apple ID's certificate and the state that identifies this Mac to
/// Apple. With them the device needs no certificate of its own, which a free Apple ID has
/// too few of, and Apple sees one machine instead of two.
fn signing_handoff(apple_id: &str) -> Option<Vec<u8>> {
    let storage = crate::storage::new();
    let key_name = crate::storage::signing_key_name(apple_id);
    let key = storage.retrieve(&key_name).ok().flatten()?;
    let mut values = serde_json::Map::new();
    values.insert(key_name, json!(key));
    if let Ok(Some(state)) = storage.retrieve(crate::storage::ANISETTE_STATE_KEY) {
        values.insert(crate::storage::ANISETTE_STATE_KEY.to_string(), json!(state));
    }
    serde_json::to_vec(&values).ok()
}

pub async fn setup_phone(udid: &str, bundle_id: &str, apple_id: Option<&str>) -> Result<()> {
    let provider = device::usb_provider(udid).await?;

    io::log("Creating a pairing file…");
    let pairing = pair(&provider, device::HOST_NAME).await?;

    io::log("Sending the pairing file to Nimbus on your device…");
    let identity = client_info::current();
    let identity = serde_json::to_vec(&json!({
        "client_info": identity.client_info,
        "user_agent": identity.user_agent,
    }))?;

    let mut documents = HouseArrestClient::connect(&provider as &dyn IdeviceProvider)
        .await
        .map_err(|e| anyhow!("Can't reach the apps on your device: {e}"))?
        .vend_documents(bundle_id)
        .await
        .map_err(|e| anyhow!("Can't open Nimbus on your device. Is it installed? ({e})"))?;
    write(&mut documents, PAIRING_FILE, &pairing).await?;
    write(&mut documents, IDENTITY_FILE, &identity).await?;
    match apple_id.and_then(signing_handoff) {
        Some(signing) => {
            write(&mut documents, SIGNING_FILE, &signing).await?;
            io::log("Sent this Mac's signing key, so your device signs apps the same way.");
        }
        None => io::log("This Mac has no signing key for your Apple ID yet, so none was sent."),
    }
    let _ = documents.remove(OLD_PAIRING_FILE).await;

    io::emit(json!({ "event": "phone_ready" }));
    Ok(())
}

#[derive(serde::Deserialize)]
struct SyncRequest {
    /// The apps Nimbus on the device can refresh, as the JSON it reads.
    library: String,
    files: Vec<SyncFile>,
}

#[derive(serde::Deserialize)]
struct SyncFile {
    path: std::path::PathBuf,
    name: String,
}

impl SyncRequest {
    /// Leaves out the apps that aren't among these, and their files.
    fn keep(&mut self, bundle_ids: &HashSet<String>) -> Result<()> {
        let mut apps: Vec<serde_json::Value> = serde_json::from_str(&self.library)?;
        apps.retain(|app| {
            app["bundleID"]
                .as_str()
                .is_some_and(|id| bundle_ids.contains(id))
        });
        self.files.retain(|file| {
            apps.iter().any(|app| {
                let tweaks = app["tweaks"].as_array().into_iter().flatten();
                tweaks
                    .chain([&app["ipaFile"]])
                    .any(|name| name == file.name.as_str())
            })
        });
        self.library = serde_json::to_string(&apps)?;
        Ok(())
    }
}

/// The apps Nimbus on the device can do something with: those on it, and those it archived.
/// `container` is Nimbus's own folder there.
async fn apps_in_use(
    provider: &UsbmuxdProvider,
    nimbus: &str,
    container: &mut AfcClient,
) -> Result<HashSet<String>> {
    let mut client = InstallationProxyClient::connect(provider as &dyn IdeviceProvider).await?;
    let mut apps = device::every_bundle_id(&mut client).await?;
    if !apps.contains(nimbus) {
        return Err(anyhow!("The list of apps isn't complete."));
    }
    match container.list_dir(ARCHIVE_FOLDER).await {
        Ok(archived) => apps.extend(archived),
        // It hasn't archived anything yet.
        Err(IdeviceError::Afc(AfcError::ObjectNotFound)) => {}
        Err(error) => return Err(error.into()),
    }
    Ok(apps)
}

/// Copies the apps this Mac installed to Nimbus on the device, so it can refresh them itself.
/// Reads which ones from a request, the way `install` does.
pub async fn sync_phone(udid: &str, bundle_id: &str) -> Result<()> {
    use anyhow::Context;
    use std::io::Read;

    let mut request: SyncRequest =
        serde_json::from_value(io::read_reply()?).context("Invalid sync request")?;
    let provider = device::usb_provider(udid).await?;
    // All of Nimbus's folder, not just its documents, as that also says what it archived.
    let mut documents = HouseArrestClient::connect(&provider as &dyn IdeviceProvider)
        .await
        .map_err(|e| anyhow!("Can't reach the apps on your device: {e}"))?
        .vend_container(bundle_id)
        .await
        .map_err(|e| anyhow!("Can't open Nimbus on your device. Is it installed? ({e})"))?;
    let failed = |e: IdeviceError| anyhow!("Couldn't send a file to your device: {e}");

    // An app that was removed doesn't need to take up space there. When the device doesn't say
    // what's on it, it gets everything.
    if let Ok(apps) = apps_in_use(&provider, bundle_id, &mut documents).await {
        request.keep(&apps).context("Invalid sync request")?;
        // Neither does the copy Nimbus on the device made when it signed the app.
        let before = read_json(&mut documents, LIBRARY_FILE).await;
        for app in before.iter().filter_map(|list| list.as_array()).flatten() {
            if let Some(id) = app["bundleID"].as_str().filter(|id| !apps.contains(*id)) {
                let _ = documents
                    .remove_all(format!("{SIGNED_FOLDER}/{id}.app"))
                    .await;
            }
        }
    }

    let _ = documents.mk_dir(IPA_FOLDER).await;
    let existing = documents.list_dir(IPA_FOLDER).await.unwrap_or_default();
    // Apps that are gone from this Mac's list don't need to take up space on the device.
    // Files named local-… are apps the device installed itself; they're not this Mac's to remove.
    let ours = |name: &&String| !name.starts_with('.') && !name.starts_with("local-");
    for name in existing.iter().filter(ours) {
        if !request.files.iter().any(|file| &file.name == name) {
            let _ = documents.remove(format!("{IPA_FOLDER}/{name}")).await;
        }
    }

    // What to copy: the apps, and the developer disk image when this Mac has one.
    let mut uploads: Vec<(std::path::PathBuf, String)> = request
        .files
        .iter()
        .map(|file| (file.path.clone(), format!("{IPA_FOLDER}/{}", file.name)))
        .collect();
    if let Some(image) = crate::ddi::image_folder() {
        // Another version on the device goes first, or its files would mix with the new ones:
        // several have the same size in every version. The manifest is copied last, so the
        // image only counts as there once it's complete.
        let ours = std::fs::read(image.join(DDI_MANIFEST))?;
        let theirs = read(&mut documents, &format!("{DDI_FOLDER}/{DDI_MANIFEST}")).await;
        if theirs.as_ref() != Some(&ours) {
            let _ = documents.remove_all(DDI_FOLDER).await;
        }
        let _ = documents.mk_dir(DDI_FOLDER).await;
        let mut folders = vec![image.clone()];
        while let Some(folder) = folders.pop() {
            for entry in std::fs::read_dir(&folder)?.flatten() {
                let path = entry.path();
                let Ok(relative) = path.strip_prefix(&image) else {
                    continue;
                };
                let remote = format!("{DDI_FOLDER}/{}", relative.to_string_lossy());
                if path.is_dir() {
                    let _ = documents.mk_dir(remote).await;
                    folders.push(path);
                } else {
                    uploads.push((path, remote));
                }
            }
        }
    }

    uploads.sort_by_key(|(_, remote)| remote.ends_with(DDI_MANIFEST));

    let total: u64 = uploads
        .iter()
        .filter_map(|(path, _)| std::fs::metadata(path).ok())
        .map(|metadata| metadata.len())
        .sum();
    let mut done = 0u64;
    for (path, remote) in uploads {
        let Ok(metadata) = std::fs::metadata(&path) else {
            continue;
        };
        let size = metadata.len();
        let already_there = documents
            .get_file_info(remote.clone())
            .await
            .is_ok_and(|info| info.size as u64 == size);
        if !already_there {
            let mut local = std::fs::File::open(&path)?;
            let mut target = documents
                .open(remote, AfcFopenMode::WrOnly)
                .await
                .map_err(failed)?;
            let mut chunk = vec![0u8; 4 * 1024 * 1024];
            let mut sent = 0u64;
            loop {
                let read = local.read(&mut chunk)?;
                if read == 0 {
                    break;
                }
                target.write_entire(&chunk[..read]).await.map_err(failed)?;
                sent += read as u64;
                io::emit(json!({
                    "event": "progress",
                    "value": (done + sent) as f64 / total.max(1) as f64,
                }));
            }
            target.close().await.map_err(failed)?;
        }
        done += size;
    }

    write(&mut documents, LIBRARY_FILE, request.library.as_bytes()).await?;
    io::emit(json!({ "event": "done" }));
    Ok(())
}

/// Reports what Nimbus on the device did on its own, so this Mac doesn't refresh apps that are
/// fine and can tell which apps the device looks after:
/// {"event": "phone_status", "refreshed": {"<bundle ID>": "<expiry date>"}, "local": [<app>, ...]}.
pub async fn phone_status(udid: &str, bundle_id: &str) -> Result<()> {
    let provider = device::usb_provider(udid).await?;
    let mut documents = HouseArrestClient::connect(&provider as &dyn IdeviceProvider)
        .await
        .map_err(|e| anyhow!("Can't reach the apps on your device: {e}"))?
        .vend_documents(bundle_id)
        .await
        .map_err(|e| anyhow!("Can't open Nimbus on your device. Is it installed? ({e})"))?;

    // No file means the device hasn't done that yet.
    let refreshed = read_json(&mut documents, REFRESHED_FILE)
        .await
        .filter(serde_json::Value::is_object)
        .unwrap_or_else(|| json!({}));
    let local = read_json(&mut documents, LOCAL_LIBRARY_FILE)
        .await
        .filter(serde_json::Value::is_array)
        .unwrap_or_else(|| json!([]));
    io::emit(json!({ "event": "phone_status", "refreshed": refreshed, "local": local }));
    Ok(())
}

async fn read(documents: &mut AfcClient, path: &str) -> Option<Vec<u8>> {
    let mut file = documents.open(path, AfcFopenMode::RdOnly).await.ok()?;
    let data = file.read_entire().await.ok();
    let _ = file.close().await;
    data
}

async fn read_json(documents: &mut AfcClient, path: &str) -> Option<serde_json::Value> {
    serde_json::from_slice(&read(documents, path).await?).ok()
}

/// Saves a remote pairing file on this Mac, to try the connection the iPhone app makes.
pub async fn save_pairing_file(udid: &str, path: &str) -> Result<()> {
    let provider = device::usb_provider(udid).await?;
    let pairing = pair(&provider, TEST_HOST_NAME).await?;
    std::fs::write(path, pairing)?;
    io::emit(json!({ "event": "done" }));
    Ok(())
}

async fn write(documents: &mut AfcClient, path: &str, data: &[u8]) -> Result<()> {
    let failed = |e: IdeviceError| anyhow!("Couldn't send a file to your device: {e}");
    let mut file = documents
        .open(path, AfcFopenMode::WrOnly)
        .await
        .map_err(failed)?;
    file.write_entire(data).await.map_err(failed)?;
    file.close().await.map_err(failed)
}

/// Prints the newest crash report on the device whose name starts with `name`.
pub async fn crash_log(udid: &str, name: &str) -> Result<()> {
    use idevice::crashreportcopymobile::{CrashReportCopyMobileClient, flush_reports};

    let provider = device::usb_provider(udid).await?;
    // Moves fresh reports to where they can be read.
    let _ = flush_reports(&provider as &dyn IdeviceProvider).await;
    let mut reports = CrashReportCopyMobileClient::connect(&provider as &dyn IdeviceProvider)
        .await
        .map_err(|e| anyhow!("Can't read the crash reports on your device: {e}"))?;
    let mut names: Vec<String> = reports
        .ls(None)
        .await
        .map_err(|e| anyhow!("Can't list the crash reports: {e}"))?
        .into_iter()
        .filter(|report| report.starts_with(name))
        .collect();
    // Report names end in their date and time, so the last one is the newest.
    names.sort();
    let newest = names
        .pop()
        .ok_or_else(|| anyhow!("No crash reports for {name} on your device."))?;
    let text = reports
        .pull(newest.clone())
        .await
        .map_err(|e| anyhow!("Can't read {newest}: {e}"))?;
    io::emit(json!({
        "event": "crash_log",
        "name": newest,
        "text": String::from_utf8_lossy(&text),
    }));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_removed_app_is_left_out_with_its_files() {
        let file = |name: &str| SyncFile {
            path: name.into(),
            name: name.into(),
        };
        let mut request = SyncRequest {
            library: json!([
                { "bundleID": "app.there", "ipaFile": "there.ipa", "expiresAt": "2026-12-30T10:00:00Z" },
                { "bundleID": "app.removed", "ipaFile": "removed.ipa", "tweaks": ["tweak-removed"] },
                { "bundleID": "app.archived", "ipaFile": "archived.ipa", "tweaks": ["tweak-archived"] },
            ])
            .to_string(),
            files: ["there.ipa", "removed.ipa", "tweak-removed", "archived.ipa", "tweak-archived"]
                .map(file)
                .into(),
        };
        let in_use = ["app.there", "app.archived", "app.from-the-store"].map(String::from);
        request.keep(&in_use.into()).unwrap();

        let library: serde_json::Value = serde_json::from_str(&request.library).unwrap();
        assert_eq!(library.as_array().unwrap().len(), 2);
        assert_eq!(library[0]["expiresAt"], "2026-12-30T10:00:00Z");
        assert_eq!(library[1]["bundleID"], "app.archived");
        let names: Vec<_> = request
            .files
            .iter()
            .map(|file| file.name.as_str())
            .collect();
        assert_eq!(names, ["there.ipa", "archived.ipa", "tweak-archived"]);
    }
}
