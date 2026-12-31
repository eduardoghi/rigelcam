// A console would open beside the window on Windows.
#![cfg_attr(windows, windows_subsystem = "windows")]

mod camera_stream;
mod export;
mod grid;
mod i18n;
#[cfg(windows)]
mod update;

use rigelcam_core::recorders::RecorderList;

use std::time::Duration;

use cxx_qt_lib::{QGuiApplication, QQmlApplicationEngine, QUrl};

extern "C" {
    /// Ends the process without the cleanup of exit, from the C runtime.
    fn _exit(code: i32) -> !;
    fn rigel_prepare_graphics();
    fn rigel_register_types();
    fn rigel_set_app_identity();
    fn rigel_has_window() -> bool;
}

/// Inside Rigelcam.app only the plugins it brought are loaded, since those of a GStreamer installed
/// on the Mac would bring a second copy of its libraries.
#[cfg(target_os = "macos")]
fn use_bundled_plugins() {
    let Some(contents) = std::env::current_exe()
        .ok()
        .and_then(|exe| Some(exe.parent()?.parent()?.to_owned()))
    else {
        return;
    };
    let plugins = contents.join("PlugIns/gstreamer");
    if !plugins.is_dir() {
        return;
    }
    std::env::set_var("GST_PLUGIN_SYSTEM_PATH_1_0", plugins);
    std::env::remove_var("GST_PLUGIN_PATH_1_0");
    std::env::remove_var("GST_PLUGIN_PATH");
    // The scanner is a program of its own, which the app doesn't bring.
    std::env::set_var("GST_REGISTRY_FORK", "no");
    // Apart from the registry of an installed GStreamer, which lists other plugins.
    if let Some(home) = std::env::var_os("HOME") {
        let registry = std::path::Path::new(&home).join("Library/Caches/rigelcam/gstreamer.bin");
        std::env::set_var("GST_REGISTRY_1_0", registry);
    }
    // GLib would otherwise load the modules of the installed one. The folder doesn't exist.
    std::env::set_var("GIO_MODULE_DIR", contents.join("PlugIns/gio"));
}

fn main() {
    #[cfg(target_os = "macos")]
    use_bundled_plugins();
    // Scanning the plugins in a process of its own would flash a console on Windows.
    #[cfg(windows)]
    std::env::set_var("GST_REGISTRY_FORK", "no");
    // Recorders sit on the local network, and rtspsrc would otherwise use the proxy of the system.
    if std::env::var_os("GIO_USE_PROXY_RESOLVER").is_none() {
        std::env::set_var("GIO_USE_PROXY_RESOLVER", "dummy");
    }
    #[cfg(windows)]
    std::env::set_var("QSG_RHI_BACKEND", "d3d11");
    #[cfg(target_os = "linux")]
    std::env::set_var("QSG_RHI_BACKEND", "opengl");
    #[cfg(target_os = "macos")]
    std::env::set_var("QSG_RHI_BACKEND", "metal");
    // Under X11 Qt defaults to GLX, and the video item imports frames through EGL.
    if std::env::var_os("QT_XCB_GL_INTEGRATION").is_none() {
        std::env::set_var("QT_XCB_GL_INTEGRATION", "xcb_egl");
    }
    // Always, since the interface customizes controls that other styles don't let it change.
    std::env::set_var("QT_QUICK_CONTROLS_STYLE", "Basic");
    // After every change to the environment, which isn't safe once GLib has threads running.
    gstreamer::init().expect("could not start GStreamer");

    // Linux needs OpenGL ES for external textures, and Windows a device shared with the decoders.
    // macOS needs nothing before the window.
    unsafe { rigel_prepare_graphics() };

    let mut app = QGuiApplication::new();
    unsafe {
        rigel_register_types();
        rigel_set_app_identity();
    }
    // Before QML loads, so the first screen already comes in the saved language.
    let saved = RecorderList::open_default().ok();
    let language = saved.as_ref().and_then(|list| list.language());
    i18n::install(i18n::resolve(language.unwrap_or_default()));
    let mut engine = QQmlApplicationEngine::new();
    if let Some(engine) = engine.as_mut() {
        engine.load(&QUrl::from("qrc:/qt/qml/rigelcam/qml/Main.qml"));
    }
    // Without this the process would stay alive with no window to close.
    if !unsafe { rigel_has_window() } {
        eprintln!("the interface could not be loaded");
        std::process::exit(1);
    }
    if let Some(app) = app.as_mut() {
        app.exec();
    }
    // The items go with the engine, which tells their camera threads to stop.
    drop(engine);
    if !camera_stream::wait_for_workers(Duration::from_secs(5)) {
        // A camera still closing would race the cleanup of the graphics driver that exit runs.
        // Ending without that cleanup is safe, since the list is saved and nothing else is open.
        unsafe { _exit(0) };
    }
}
