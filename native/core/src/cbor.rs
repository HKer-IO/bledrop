//! Deterministic CBOR, as v3 encodes its records (RFC 8949 §4.2.1).

use ciborium::Value;

/// One CBOR map in RFC 8949 deterministic order (bytewise on the encoded key).
pub(crate) fn canonical_map(entries: Vec<(&str, Value)>) -> Value {
    let mut entries: Vec<(Vec<u8>, Value, Value)> = entries
        .into_iter()
        .map(|(k, v)| {
            let key = Value::Text(k.to_string());
            let mut enc = Vec::new();
            ciborium::into_writer(&key, &mut enc).expect("CBOR text key encodes");
            (enc, key, v)
        })
        .collect();
    entries.sort_by(|a, b| a.0.cmp(&b.0));
    Value::Map(entries.into_iter().map(|(_, k, v)| (k, v)).collect())
}

pub(crate) fn encode(value: &Value) -> Vec<u8> {
    let mut out = Vec::new();
    ciborium::into_writer(value, &mut out).expect("CBOR encodes to memory");
    out
}
