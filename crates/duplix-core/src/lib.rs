//! Platform-independent Duplix engine. Native hosts own permissions and desktop I/O.
pub mod accessibility;
pub mod action;
pub mod agent;
mod ffi;
pub mod input;
pub mod review;
pub mod wire;
