//! Links DeepFilterNet (MIT/Apache-2.0, https://github.com/Rikorose/DeepFilterNet) into a static
//! library. Its `#[no_mangle]` C API (`df_create`, `df_process_frame`, …) is exported as-is.
extern crate df;
