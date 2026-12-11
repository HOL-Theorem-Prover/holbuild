mod migrations;

use std::process::ExitCode;

use clap::{Arg, Command};

fn cli() -> Command {
    Command::new("holbuild-remote-exec-coordinator")
        .version(env!("CARGO_PKG_VERSION"))
        .subcommand_required(true)
        .subcommand(Command::new("migrate").about("Apply coordinator schema migrations"))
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
                        .value_parser(["0019", "-1"])
                        .default_value("-1"),
                ),
        )
}

#[tokio::main]
async fn main() -> ExitCode {
    let args = cli().get_matches();
    let command = match args.subcommand() {
        Some(("migrate", _)) => migrations::Command::Upgrade,
        Some(("heads", _)) => migrations::Command::Heads,
        Some(("show", values)) => migrations::Command::Show(
            values
                .get_one::<String>("revision")
                .expect("required revision"),
        ),
        Some(("downgrade", _)) => migrations::Command::Downgrade,
        _ => unreachable!("clap requires a known subcommand"),
    };
    if let Err(error) = command.run().await {
        eprintln!("holbuild-remote-exec-coordinator: {error}");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
