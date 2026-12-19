//! The CLI and its HTTP requests identify the same Rho build, without host metadata.
pub const release = "0.1.0-dev";
pub const version = "rho " ++ release ++ "\n";
pub const user_agent = "rho/" ++ release;
