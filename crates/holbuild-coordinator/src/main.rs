include!(concat!(env!("OUT_DIR"), "/queries.rs"));

mod batches;
mod errors;
mod export;
mod http;
mod migrations;
mod settings;
mod summary;
mod work;

use std::process::ExitCode;

use clap::{Arg, Command};

fn cli() -> Command {
    Command::new("holbuild-remote-exec-coordinator")
        .version(env!("CARGO_PKG_VERSION"))
        .subcommand_required(true)
        .subcommand(
            Command::new("coordinator")
                .about("Serve the remote execution API")
                .arg(
                    Arg::new("host")
                        .long("host")
                        .default_value("0.0.0.0")
                        .value_parser(clap::value_parser!(std::net::IpAddr)),
                )
                .arg(
                    Arg::new("port")
                        .long("port")
                        .default_value("8090")
                        .value_parser(clap::value_parser!(u16)),
                ),
        )
        .subcommand(Command::new("migrate").about("Apply coordinator schema migrations"))
        .subcommand(
            Command::new("export-attempts")
                .about("Export coordinator attempts and observations as JSON lines")
                .arg(
                    Arg::new("since")
                        .long("since")
                        .required(true)
                        .value_parser(clap::value_parser!(chrono::DateTime<chrono::Utc>)),
                )
                .arg(
                    Arg::new("until")
                        .long("until")
                        .required(true)
                        .value_parser(clap::value_parser!(chrono::DateTime<chrono::Utc>)),
                ),
        )
        .subcommand(Command::new("heads").about("Show the latest schema migration"))
        .subcommand(
            Command::new("show")
                .about("Show a schema migration")
                .arg(Arg::new("revision").required(true)),
        )
        .subcommand(
            Command::new("downgrade")
                .about("Undo the check summary indexes")
                .arg(
                    Arg::new("revision")
                        .allow_hyphen_values(true)
                        .value_parser(["0019", "-1"])
                        .default_value("-1"),
                ),
        )
}

#[tokio::main]
async fn main() -> ExitCode {
    let args = cli().get_matches();
    if let Ok(filter) = tracing_subscriber::EnvFilter::try_from_default_env() {
        tracing_subscriber::fmt()
            .with_env_filter(filter)
            .with_writer(std::io::stderr)
            .with_ansi(false)
            .init();
    }
    let result = match args.subcommand() {
        Some(("coordinator", values)) => {
            let host = *values.get_one("host").expect("default host");
            let port = *values.get_one("port").expect("default port");
            http::serve(host, port).await
        }
        Some(("export-attempts", values)) => {
            export::run(summary::Window {
                since: *values.get_one("since").expect("required since"),
                until: *values.get_one("until").expect("required until"),
            })
            .await
        }
        Some(("migrate", _)) => migrations::Command::Upgrade.run().await,
        Some(("heads", _)) => migrations::Command::Heads.run().await,
        Some(("show", values)) => {
            migrations::Command::Show(
                values
                    .get_one::<String>("revision")
                    .expect("required revision"),
            )
            .run()
            .await
        }
        Some(("downgrade", _)) => migrations::Command::Downgrade.run().await,
        _ => unreachable!("clap requires a known subcommand"),
    };
    if let Err(error) = result {
        eprintln!("holbuild-remote-exec-coordinator: {error}");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
