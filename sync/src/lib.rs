pub mod dirs;
pub mod env;
pub mod files;
pub mod idea_workspace;
pub mod retire;
pub mod safety;
pub mod serve_static;
pub mod shims;

pub type Error = Box<dyn std::error::Error>;
pub type Result<T> = std::result::Result<T, Error>;
pub fn err<T>(msg: impl Into<String>) -> Result<T> {
    Err(msg.into().into())
}
