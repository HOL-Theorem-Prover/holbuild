#[cfg(target_os = "linux")]
mod action;
#[cfg(target_os = "linux")]
mod admission;
#[cfg(target_os = "linux")]
mod child;
#[cfg(target_os = "linux")]
mod config;
#[cfg(target_os = "linux")]
mod coordinator;
#[cfg(target_os = "linux")]
mod lease;
#[cfg(target_os = "linux")]
mod legacy;
#[cfg(target_os = "linux")]
mod lifecycle;
#[cfg(target_os = "linux")]
mod protection;
#[cfg(target_os = "linux")]
mod reaper;
#[cfg(target_os = "linux")]
mod releases;
#[cfg(target_os = "linux")]
mod rss;
#[cfg(target_os = "linux")]
mod runner;
#[cfg(target_os = "linux")]
mod telemetry;
#[cfg(target_os = "linux")]
mod worker;

#[cfg(target_os = "linux")]
fn main() -> anyhow::Result<()> {
    holbuild_core::run_supervisor_if_requested();
    worker::run()
}

#[cfg(not(target_os = "linux"))]
fn main() -> std::process::ExitCode {
    eprintln!("the holbuild remote-execution worker requires Linux");
    std::process::ExitCode::FAILURE
}
