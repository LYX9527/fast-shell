use std::process::Command as StdCommand;
use tokio::process::Command as TokioCommand;

#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// Configures a synchronous child process so console-subsystem plugin `.exe`
/// helpers never flash a black console window on Windows.
pub fn configure_background_std_command(cmd: &mut StdCommand) {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    #[cfg(not(windows))]
    {
        let _ = cmd;
    }
}

/// Configures an asynchronous Tokio child process so console-subsystem plugin `.exe`
/// helpers never flash a black console window on Windows.
pub fn configure_background_tokio_command(cmd: &mut TokioCommand) {
    #[cfg(windows)]
    {
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    #[cfg(not(windows))]
    {
        let _ = cmd;
    }
}
