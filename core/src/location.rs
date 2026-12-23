//! Teleport: makes the device report a location of your choosing, through the Instruments
//! service Xcode uses to test locations. iOS keeps the location only while the connection
//! that set it stays open, so a task holds it open, apart from the engine's commands. The
//! device is back on its real location as soon as the task stops.

use crate::io;
use anyhow::{Result, anyhow};
use idevice::RsdService;
use idevice::dvt::{
    location_simulation::LocationSimulationClient, remote_server::RemoteServerClient,
};
use serde_json::json;
use std::sync::Mutex;
use std::time::Duration;
use tokio::sync::{mpsc, oneshot};

/// How often the location is set again, which keeps the connection from going idle.
const KEEP_ALIVE: Duration = Duration::from_secs(20);

const STACK_SIZE: usize = 16 * 1024 * 1024;

/// How long the device gets to answer. A connection that's gone often doesn't say so, and
/// Teleport would wait for it forever.
const ANSWER: Duration = Duration::from_secs(15);

/// Waits for `step`, but not forever. `what` starts the message when it fails.
async fn within<T, E: std::fmt::Display>(
    limit: Duration,
    what: &str,
    step: impl Future<Output = std::result::Result<T, E>>,
) -> Result<T> {
    match tokio::time::timeout(limit, step).await {
        Ok(Ok(value)) => Ok(value),
        Ok(Err(e)) => Err(anyhow!("{what} failed: {e}")),
        Err(_) => Err(anyhow!("{what} didn't answer.")),
    }
}

enum Command {
    Move(f64, f64, oneshot::Sender<Result<()>>),
    Stop(oneshot::Sender<()>),
}

/// The task holding the location, while there is one.
static HOLDER: Mutex<Option<mpsc::Sender<Command>>> = Mutex::new(None);

fn holder() -> Option<mpsc::Sender<Command>> {
    let holder = HOLDER.lock().ok()?;
    holder.as_ref().filter(|sender| !sender.is_closed()).cloned()
}

fn check(latitude: f64, longitude: f64) -> Result<()> {
    if (-90.0..=90.0).contains(&latitude) && (-180.0..=180.0).contains(&longitude) {
        Ok(())
    } else {
        Err(anyhow!("That place isn't on Earth."))
    }
}

/// Moves the device to a place and keeps it there, until `stop` or until the connection is
/// lost. Moving again reuses the connection.
pub async fn teleport(udid: &str, latitude: f64, longitude: f64) -> Result<()> {
    check(latitude, longitude)?;
    if let Some(sender) = holder() {
        let (reply, answer) = oneshot::channel();
        if sender.send(Command::Move(latitude, longitude, reply)).await.is_ok()
            && let Ok(result) = answer.await
        {
            return result;
        }
    }
    let (sender, commands) = mpsc::channel(4);
    let (ready, started) = oneshot::channel();
    // Its own thread and runtime: the connection's futures can't move between threads, and
    // the engine's futures need a large stack. The runtime is the kind commands use.
    let udid = udid.to_string();
    std::thread::Builder::new()
        .name("nimbus-teleport-hold".to_string())
        .stack_size(STACK_SIZE)
        .spawn(move || {
            let runtime = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .thread_stack_size(STACK_SIZE)
                .enable_all()
                .build();
            match runtime {
                Ok(runtime) => runtime.block_on(hold(udid, latitude, longitude, commands, ready)),
                Err(e) => drop(ready.send(Err(anyhow!("Couldn't start Teleport: {e}")))),
            }
        })
        .map_err(|e| anyhow!("Couldn't start Teleport: {e}"))?;
    started
        .await
        .map_err(|_| anyhow!("Teleport stopped before it started."))??;
    if let Ok(mut holder) = HOLDER.lock() {
        *holder = Some(sender);
    }
    Ok(())
}

/// Puts the device back on its real location.
pub async fn stop() {
    let sender = HOLDER.lock().ok().and_then(|mut holder| holder.take());
    if let Some(sender) = sender {
        let (reply, done) = oneshot::channel();
        if sender.send(Command::Stop(reply)).await.is_ok() {
            let _ = tokio::time::timeout(Duration::from_secs(10), done).await;
        }
    }
}

/// Whether a location is being held right now.
pub fn is_active() -> bool {
    holder().is_some()
}

async fn hold(
    udid: String,
    latitude: f64,
    longitude: f64,
    mut commands: mpsc::Receiver<Command>,
    ready: oneshot::Sender<Result<()>>,
) {
    // The Instruments service comes with the developer disk image.
    let mut tunnel = match crate::ddi::mounted_tunnel(&udid).await {
        Ok(tunnel) => tunnel,
        Err(e) => return drop(ready.send(Err(e))),
    };
    let server = RemoteServerClient::connect_rsd(&mut tunnel.adapter, &mut tunnel.services);
    let mut server = match within(ANSWER, "The device's developer services", server).await {
        Ok(server) => server,
        Err(e) => return drop(ready.send(Err(e))),
    };
    // The service introduces itself first. Without that, the next step says what's wrong.
    let _ = tokio::time::timeout(ANSWER, server.read_message(0)).await;
    let client = LocationSimulationClient::new(&mut server);
    let mut location = match within(ANSWER, "The device's location service", client).await {
        Ok(location) => location,
        Err(e) => return drop(ready.send(Err(e))),
    };
    let (mut latitude, mut longitude) = (latitude, longitude);
    let set = location.set(latitude, longitude);
    if let Err(e) = within(ANSWER, "The device's location service", set).await {
        return drop(ready.send(Err(e)));
    }
    let _ = ready.send(Ok(()));

    loop {
        tokio::select! {
            command = commands.recv() => match command {
                Some(Command::Move(new_latitude, new_longitude, reply)) => {
                    let set = location.set(new_latitude, new_longitude);
                    let result = within(ANSWER, "The device's location service", set).await;
                    let failed = result.is_err();
                    if !failed {
                        (latitude, longitude) = (new_latitude, new_longitude);
                    }
                    let _ = reply.send(result);
                    if failed {
                        return;
                    }
                }
                Some(Command::Stop(reply)) => {
                    let _ = location.clear().await;
                    let _ = reply.send(());
                    return;
                }
                None => {
                    let _ = location.clear().await;
                    return;
                }
            },
            _ = tokio::time::sleep(KEEP_ALIVE) => {
                let set = location.set(latitude, longitude);
                if within(ANSWER, "The device's location service", set).await.is_err() {
                    // The connection is gone, and with it the location.
                    return;
                }
            }
        }
    }
}

/// For nimbus-helper: moves the device to a place and holds it there until the helper is
/// stopped. With more places, it goes to the next one every second first.
pub async fn hold_until_stopped(udid: &str, places: &[String]) -> Result<()> {
    if places.is_empty() || places.len() % 2 != 0 {
        return Err(anyhow!("Give a latitude and a longitude for each place."));
    }
    let number = |text: &String| -> Result<f64> {
        text.parse()
            .map_err(|_| anyhow!("That's not a latitude or longitude: {text}"))
    };
    for (index, place) in places.chunks(2).enumerate() {
        if index > 0 {
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
        let (latitude, longitude) = (number(&place[0])?, number(&place[1])?);
        teleport(udid, latitude, longitude).await?;
        io::emit(json!({ "event": "location", "latitude": latitude, "longitude": longitude }));
    }
    while is_active() {
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
    Err(anyhow!("Lost the connection to the device, which is back on its real location."))
}
