//! Android-only helper: hides the status bar and the navigation buttons (immersive mode).
//! The bars come back for a moment when you swipe from the screen edge, then hide again.
//! The code compiles on every platform (the `jni` crate is plain Rust), but it is only
//! called from the Android entry point.

#![allow(dead_code)]

use std::ffi::c_void;

use jni::objects::{JObject, JValue};
use jni::JavaVM;

// View.SYSTEM_UI_FLAG_* values
const FLAGS: i32 = 0x0000_1000 // IMMERSIVE_STICKY
    | 0x0000_0002 // HIDE_NAVIGATION
    | 0x0000_0004 // FULLSCREEN
    | 0x0000_0100 // LAYOUT_STABLE
    | 0x0000_0200 // LAYOUT_HIDE_NAVIGATION
    | 0x0000_0400; // LAYOUT_FULLSCREEN

/// `vm` and `activity` are the raw pointers from `AndroidApp::vm_as_ptr()` and
/// `AndroidApp::activity_as_ptr()`.
pub fn hide_system_ui(vm: *mut c_void, activity: *mut c_void) -> jni::errors::Result<()> {
    let vm = unsafe { JavaVM::from_raw(vm.cast())? };
    let mut env = vm.attach_current_thread()?;
    let activity = unsafe { JObject::from_raw(activity.cast()) };

    // A local frame frees the temporary Java references after every call, so running this
    // repeatedly can't exhaust the reference table.
    let result = env.with_local_frame(16, |env| -> jni::errors::Result<()> {
        let window = env
            .call_method(&activity, "getWindow", "()Landroid/view/Window;", &[])?
            .l()?;
        let decor = env
            .call_method(&window, "getDecorView", "()Landroid/view/View;", &[])?
            .l()?;
        env.call_method(&decor, "setSystemUiVisibility", "(I)V", &[JValue::Int(FLAGS)])?;
        Ok(())
    });
    // A Java exception left pending would crash the app on the next JNI call.
    if env.exception_check().unwrap_or(false) {
        let _ = env.exception_clear();
    }
    result
}
