//! `cargo run --bin uniffi-bindgen -- generate --library <libradio_ffi.a> --language swift --out-dir <dir>`.
fn main() {
    uniffi::uniffi_bindgen_main()
}
