pub mod archive;
pub mod auth;
pub mod crypto;
pub mod fs;
pub mod keyring;
pub mod log;
pub mod macos;
pub mod net;
pub mod platform;
pub mod process;
pub mod ui;
pub mod util;
pub mod win32;

use rune::ContextError;

pub fn install_all(context: &mut rune::Context) -> Result<(), ContextError> {
    context.install(fs::module()?)?;
    context.install(crypto::module()?)?;
    context.install(net::module()?)?;
    context.install(archive::module()?)?;
    context.install(platform::module()?)?;
    context.install(process::module()?)?;
    context.install(auth::module()?)?;
    context.install(log::module()?)?;
    context.install(keyring::module()?)?;
    context.install(ui::module()?)?;
    context.install(util::module()?)?;
    Ok(())
}
