// The Rust core's C entry (`native/core/src/ffi.rs`): one JSON request, one JSON reply.
#pragma once
#include <stddef.h>
#include <stdint.h>

/// The reply, owned by the caller: return it with `bledrop_free`.
uint8_t *bledrop_call(const uint8_t *request, size_t len, size_t *out_len);
void bledrop_free(uint8_t *ptr, size_t len);
