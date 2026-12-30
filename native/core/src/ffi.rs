//! One call into the core for every binding (C ABI and JNI).
//!
//! A request is a JSON object with an `"op"` and its arguments. Byte strings
//! travel as hex. The reply is `{"ok": value}` or `{"err": "message"}`. The ops
//! are v3's (`ffi_v3.rs`), and `version`.

/// Bumped when an op changes shape, so a binding can refuse a stale library.
pub const VERSION: u32 = 2;

use serde_json::{json, Map, Value};

type Args = Map<String, Value>;

fn run(op: &str, a: &Args) -> Result<Value, String> {
    match op {
        "version" => Ok(json!(VERSION)),
        _ => crate::ffi_v3::run(op, a).unwrap_or_else(|| Err(format!("unknown op {op}"))),
    }
}

fn parse(request: &str) -> Result<(String, Args), String> {
    match serde_json::from_str::<Value>(request) {
        Ok(Value::Object(args)) => match args.get("op").and_then(Value::as_str) {
            Some(op) => Ok((op.to_string(), args)),
            None => Err("missing op".to_string()),
        },
        _ => Err("request is not a JSON object".to_string()),
    }
}

fn reply(result: Result<Value, String>) -> String {
    match result {
        Ok(value) => json!({"ok": value}),
        Err(message) => json!({"err": message}),
    }
    .to_string()
}

/// Answer one JSON request. Never panics on bad input.
pub fn call(request: &str) -> String {
    reply(parse(request).and_then(|(op, args)| run(&op, &args)))
}

/// C entry point. The caller owns the reply and returns it with [`bledrop_free`].
///
/// # Safety
/// `request` must point to `len` readable bytes and `out_len` to a writable `usize`.
#[no_mangle]
pub unsafe extern "C" fn bledrop_call(
    request: *const u8,
    len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    let reply = std::panic::catch_unwind(|| {
        let request = if len == 0 {
            &[][..]
        } else {
            std::slice::from_raw_parts(request, len)
        };
        match std::str::from_utf8(request) {
            Ok(request) => call(request),
            Err(_) => json!({"err": "request is not UTF-8"}).to_string(),
        }
    })
    .unwrap_or_else(|_| json!({"err": "internal error"}).to_string());
    let reply = reply.into_bytes().into_boxed_slice();
    *out_len = reply.len();
    Box::into_raw(reply) as *mut u8
}

/// Android entry point: `org.bledrop.Core.call(request: ByteArray): ByteArray`, the same
/// JSON request and reply as [`call`].
#[cfg(feature = "jni")]
#[no_mangle]
pub extern "system" fn Java_org_bledrop_Core_call<'l>(
    mut env: jni::EnvUnowned<'l>,
    _class: jni::objects::JClass<'l>,
    request: jni::objects::JByteArray<'l>,
) -> jni::sys::jbyteArray {
    let outcome = env.with_env(|env| -> jni::errors::Result<_> {
        let reply = match env.convert_byte_array(&request) {
            Ok(request) => std::panic::catch_unwind(|| match std::str::from_utf8(&request) {
                Ok(request) => call(request),
                Err(_) => json!({"err": "request is not UTF-8"}).to_string(),
            })
            .unwrap_or_else(|_| json!({"err": "internal error"}).to_string()),
            Err(_) => json!({"err": "request is not a byte array"}).to_string(),
        };
        Ok(env.byte_array_from_slice(reply.as_bytes())?.into_raw())
    });
    // A reply that could not be made into a Java array comes back as null, as before.
    match outcome.into_outcome() {
        jni::Outcome::Ok(array) => array,
        _ => std::ptr::null_mut(),
    }
}

/// Free a reply from [`bledrop_call`].
///
/// # Safety
/// `ptr` and `len` must be exactly what one `bledrop_call` returned, freed once.
#[no_mangle]
pub unsafe extern "C" fn bledrop_free(ptr: *mut u8, len: usize) {
    drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_its_errors() {
        let ask = |request: Value| -> Value {
            serde_json::from_str(&call(&request.to_string())).unwrap()
        };
        assert_eq!(
            ask(json!({"op": "nope"})),
            json!({"err": "unknown op nope"})
        );
        assert_eq!(
            ask(json!({"op": "decrypt_secret"})),
            json!({"err": "unknown op decrypt_secret"})
        );
        assert_eq!(ask(json!({})), json!({"err": "missing op"}));
        assert_eq!(call("[]"), r#"{"err":"request is not a JSON object"}"#);
    }

    #[test]
    fn answers_through_the_c_entry_point() {
        let c_call = |request: &[u8]| -> Value {
            let mut len = 0usize;
            unsafe {
                let ptr = bledrop_call(request.as_ptr(), request.len(), &mut len);
                let reply = serde_json::from_slice(std::slice::from_raw_parts(ptr, len)).unwrap();
                bledrop_free(ptr, len);
                reply
            }
        };
        assert_eq!(
            c_call(json!({"op": "version"}).to_string().as_bytes()),
            json!({"ok": VERSION})
        );
        let id = c_call(json!({"op": "v3_new_device_id"}).to_string().as_bytes());
        assert_eq!(id["ok"].as_str().map(str::len), Some(32));
        assert_eq!(c_call(&[0xff]), json!({"err": "request is not UTF-8"}));
    }
}
