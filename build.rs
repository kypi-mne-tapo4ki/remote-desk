fn main() {
    for (lib, file) in [("rdserver", "native/server.m"), ("rdclient", "native/client.m"), ("rdclip", "native/clip.m")] {
        cc::Build::new()
            .file(file)
            .flag("-fobjc-arc")
            .flag("-Wno-unguarded-availability-new")
            .flag("-Wno-deprecated-declarations")
            .flag("-Wno-unused-parameter")
            .compile(lib);
        println!("cargo:rerun-if-changed={file}");
    }
    println!("cargo:rerun-if-changed=native/rd.h");
    for fw in [
        "Foundation", "AppKit", "CoreGraphics", "CoreMedia", "CoreVideo", "VideoToolbox",
        "ScreenCaptureKit", "AVFoundation", "Security", "Accelerate", "QuartzCore", "IOKit", "ApplicationServices",
    ] {
        println!("cargo:rustc-link-lib=framework={fw}");
    }
}
