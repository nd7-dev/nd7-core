use std::env;
use std::fs;
use std::path::PathBuf;

const MODULEMAP: &str = r#"module CNd7Render {
    header "nd7_render.h"
    export *
}
"#;

fn write_if_changed(path: &PathBuf, content: &[u8]) {
    if let Ok(existing) = fs::read(path)
        && existing == content
    {
        return;
    }
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    fs::write(path, content).expect("failed to write generated header/modulemap");
}

fn main() {
    println!("cargo:rerun-if-changed=src/ffi.rs");
    println!("cargo:rerun-if-changed=src/lib.rs");
    println!("cargo:rerun-if-changed=cbindgen.toml");

    let crate_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let include_dir = crate_dir.join("include");
    let header_path = include_dir.join("nd7_render.h");
    let modulemap_path = include_dir.join("module.modulemap");

    let config = cbindgen::Config::from_file(crate_dir.join("cbindgen.toml"))
        .expect("failed to read cbindgen.toml");

    let mut buf = Vec::new();
    cbindgen::Builder::new()
        .with_crate(&crate_dir)
        .with_config(config)
        .generate()
        .expect("cbindgen failed to generate nd7_render.h")
        .write(&mut buf);

    write_if_changed(&header_path, &buf);
    write_if_changed(&modulemap_path, MODULEMAP.as_bytes());
}
