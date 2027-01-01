use std::collections::{HashMap, VecDeque};
use std::mem::ManuallyDrop;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::slice;
use std::sync::{Arc, Mutex};

use serde_json::{json, Value};

use crate::dispatch::{self, envelope_err, envelope_ok};
use crate::{ratings_cache, ratings_db, spina_defaults, webchannel};

pub const SPINA_KERNEL_ABI_VERSION: u32 = 1;
const MAX_WEBCHANNEL_CACHE_ENTRIES: usize = 64;

const STATUS_OK: i32 = 0;
const STATUS_INVALID_ARG: i32 = 1;
const STATUS_PANIC: i32 = 4;
const STATUS_POISONED: i32 = 5;

#[repr(C)]
pub struct SpinaBuf {
    pub ptr: *mut u8,
    pub len: usize,
    pub cap: usize,
}

type WebChannelCacheKey = (String, [u8; 32]);

#[derive(Default)]
pub struct WebChannelCache {
    entries: HashMap<WebChannelCacheKey, Arc<webchannel::CompiledWebChannel>>,
    lru: VecDeque<WebChannelCacheKey>,
}

impl WebChannelCache {
    pub fn get(&mut self, key: &WebChannelCacheKey) -> Option<Arc<webchannel::CompiledWebChannel>> {
        let val = self.entries.get(key).cloned()?;
        if let Some(pos) = self.lru.iter().position(|k| k == key) {
            let moved = self.lru.remove(pos).expect("pos in bounds");
            self.lru.push_back(moved);
        }
        Some(val)
    }

    pub fn insert(
        &mut self,
        key: WebChannelCacheKey,
        compiled: Arc<webchannel::CompiledWebChannel>,
    ) {
        if let Some(pos) = self.lru.iter().position(|k| k == &key) {
            self.lru.remove(pos);
        }
        while self.entries.len() >= MAX_WEBCHANNEL_CACHE_ENTRIES {
            if let Some(oldest) = self.lru.pop_front() {
                self.entries.remove(&oldest);
            } else {
                break;
            }
        }
        self.lru.push_back(key.clone());
        self.entries.insert(key, compiled);
    }

    #[cfg(test)]
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    #[cfg(test)]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

#[derive(Default)]
pub struct KernelResources {
    pub ratings_caches: HashMap<String, Arc<Mutex<ratings_cache::CacheEntry>>>,
    pub imdb_readers: HashMap<String, Arc<Mutex<ratings_db::CachedReader>>>,
    pub exclusive_locks: HashMap<String, rusqlite::Connection>,
    pub webchannel_cache: WebChannelCache,
}

struct KernelState {
    dispatched_count: u64,
    last_op: Option<String>,
    config: Value,
    effects: VecDeque<Value>,
}

pub struct SpinaKernelHandle {
    state: Mutex<KernelState>,
    resources: Mutex<KernelResources>,
}

fn buf_from_vec(bytes: Vec<u8>) -> SpinaBuf {
    let mut owned = ManuallyDrop::new(bytes);
    SpinaBuf {
        ptr: owned.as_mut_ptr(),
        len: owned.len(),
        cap: owned.capacity(),
    }
}

fn empty_buf() -> SpinaBuf {
    SpinaBuf {
        ptr: std::ptr::null_mut(),
        len: 0,
        cap: 0,
    }
}

unsafe fn write_out_buf(out_buf: *mut SpinaBuf, bytes: Vec<u8>) {
    if !out_buf.is_null() {
        unsafe {
            *out_buf = buf_from_vec(bytes);
        }
    }
}

unsafe fn read_input_slice<'a>(ptr: *const u8, len: usize) -> Result<&'a [u8], &'static str> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() {
        return Err("null input pointer with non-zero length");
    }
    Ok(unsafe { slice::from_raw_parts(ptr, len) })
}

#[no_mangle]
pub extern "C" fn spina_kernel_abi_version() -> u32 {
    catch_unwind(|| SPINA_KERNEL_ABI_VERSION).unwrap_or(0)
}

/// Opens a new kernel handle from optional UTF-8 JSON configuration bytes.
///
/// # Safety
/// - `out_handle` and `out_buf` must be either null or valid, writable, properly aligned pointers.
/// - When `cfg_len > 0`, `cfg_ptr` must be valid for reads of `cfg_len` bytes for the duration of the call.
/// - On success, the caller owns `*out_handle` (free once with `spina_kernel_close`) and `*out_buf` (free once with `spina_buf_free`).
#[no_mangle]
pub unsafe extern "C" fn spina_kernel_open(
    cfg_ptr: *const u8,
    cfg_len: usize,
    out_handle: *mut *mut SpinaKernelHandle,
    out_buf: *mut SpinaBuf,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| unsafe {
        if out_buf.is_null() {
            return STATUS_INVALID_ARG;
        }
        *out_buf = empty_buf();
        if out_handle.is_null() {
            write_out_buf(
                out_buf,
                envelope_err("invalidArg", "out_handle must not be null"),
            );
            return STATUS_INVALID_ARG;
        }
        *out_handle = std::ptr::null_mut();

        let cfg_bytes = match read_input_slice(cfg_ptr, cfg_len) {
            Ok(b) => b,
            Err(msg) => {
                write_out_buf(out_buf, envelope_err("invalidArg", msg));
                return STATUS_INVALID_ARG;
            }
        };

        let config: Value = if cfg_bytes.is_empty() {
            json!({})
        } else {
            match serde_json::from_slice(cfg_bytes) {
                Ok(v) => v,
                Err(e) => {
                    write_out_buf(
                        out_buf,
                        envelope_err("invalidConfig", &format!("Invalid config JSON: {e}")),
                    );
                    return STATUS_INVALID_ARG;
                }
            }
        };

        let handle = Box::new(SpinaKernelHandle {
            state: Mutex::new(KernelState {
                dispatched_count: 0,
                last_op: None,
                config,
                effects: VecDeque::new(),
            }),
            resources: Mutex::new(KernelResources::default()),
        });
        *out_handle = Box::into_raw(handle);

        let data = json!({
            "abiVersion": SPINA_KERNEL_ABI_VERSION,
            "appName": "scena",
            "defaults": {
                "appearanceMode": spina_defaults::DEFAULT_APPEARANCE_MODE,
                "volume": spina_defaults::DEFAULT_VOLUME,
                "playbackSpeed": spina_defaults::DEFAULT_PLAYBACK_SPEED,
                "autoNextEpisode": spina_defaults::DEFAULT_AUTO_NEXT_EPISODE,
                "loopEnabled": spina_defaults::DEFAULT_LOOP_ENABLED
            }
        });
        write_out_buf(out_buf, envelope_ok(data));
        STATUS_OK
    }));

    match result {
        Ok(code) => code,
        Err(_) => {
            if !out_buf.is_null() {
                unsafe {
                    write_out_buf(
                        out_buf,
                        envelope_err("panic", "panic inside spina_kernel_open"),
                    );
                }
            }
            STATUS_PANIC
        }
    }
}

/// Dispatches a JSON command envelope against an open kernel handle.
///
/// # Safety
/// - `handle` must be null or a live handle returned by `spina_kernel_open` and not yet closed.
/// - `out_buf` must be null or a valid, writable, properly aligned pointer.
/// - When `cmd_len > 0`, `cmd_ptr` must be valid for reads of `cmd_len` bytes for the duration of the call.
/// - Any non-null buffer written to `*out_buf` must be freed exactly once with `spina_buf_free`.
#[no_mangle]
pub unsafe extern "C" fn spina_kernel_dispatch(
    handle: *mut SpinaKernelHandle,
    cmd_ptr: *const u8,
    cmd_len: usize,
    out_buf: *mut SpinaBuf,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| unsafe {
        if out_buf.is_null() {
            return STATUS_INVALID_ARG;
        }
        *out_buf = empty_buf();
        if handle.is_null() {
            write_out_buf(
                out_buf,
                envelope_err("invalidArg", "handle must not be null"),
            );
            return STATUS_INVALID_ARG;
        }
        let cmd_bytes = match read_input_slice(cmd_ptr, cmd_len) {
            Ok(b) => b,
            Err(msg) => {
                write_out_buf(out_buf, envelope_err("invalidArg", msg));
                return STATUS_INVALID_ARG;
            }
        };

        let (code, op_name, out_bytes) =
            dispatch::dispatch_bytes_with_resources(cmd_bytes, &(*handle).resources);

        let mut guard = match (*handle).state.lock() {
            Ok(g) => g,
            Err(_) => {
                write_out_buf(
                    out_buf,
                    envelope_err("lockPoisoned", "kernel mutex poisoned"),
                );
                return STATUS_POISONED;
            }
        };
        guard.dispatched_count = guard.dispatched_count.saturating_add(1);
        if let Some(op) = op_name {
            guard.last_op = Some(op);
        }
        drop(guard);

        write_out_buf(out_buf, out_bytes);
        code
    }));

    match result {
        Ok(code) => code,
        Err(_) => {
            if !out_buf.is_null() {
                unsafe {
                    write_out_buf(
                        out_buf,
                        envelope_err("panic", "panic inside spina_kernel_dispatch"),
                    );
                }
            }
            STATUS_PANIC
        }
    }
}

/// Captures a JSON snapshot of kernel metadata and counters.
///
/// # Safety
/// - `handle` must be null or a live handle returned by `spina_kernel_open` and not yet closed.
/// - `out_buf` must be null or a valid, writable, properly aligned pointer.
/// - Any non-null buffer written to `*out_buf` must be freed exactly once with `spina_buf_free`.
#[no_mangle]
pub unsafe extern "C" fn spina_kernel_snapshot(
    handle: *mut SpinaKernelHandle,
    out_buf: *mut SpinaBuf,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| unsafe {
        if out_buf.is_null() {
            return STATUS_INVALID_ARG;
        }
        *out_buf = empty_buf();
        if handle.is_null() {
            write_out_buf(
                out_buf,
                envelope_err("invalidArg", "handle must not be null"),
            );
            return STATUS_INVALID_ARG;
        }
        let guard = match (*handle).state.lock() {
            Ok(g) => g,
            Err(_) => {
                write_out_buf(
                    out_buf,
                    envelope_err("lockPoisoned", "kernel mutex poisoned"),
                );
                return STATUS_POISONED;
            }
        };
        let data = json!({
            "abiVersion": SPINA_KERNEL_ABI_VERSION,
            "dispatchedCount": guard.dispatched_count,
            "lastOp": guard.last_op,
            "pendingEffects": guard.effects.len(),
            "hasConfig": !guard.config.is_null()
        });
        write_out_buf(out_buf, envelope_ok(data));
        STATUS_OK
    }));

    match result {
        Ok(code) => code,
        Err(_) => {
            if !out_buf.is_null() {
                unsafe {
                    write_out_buf(
                        out_buf,
                        envelope_err("panic", "panic inside spina_kernel_snapshot"),
                    );
                }
            }
            STATUS_PANIC
        }
    }
}

/// Drains up to `max_items` pending effects from the kernel queue as JSON.
///
/// # Safety
/// - `handle` must be null or a live handle returned by `spina_kernel_open` and not yet closed.
/// - `out_buf` must be null or a valid, writable, properly aligned pointer.
/// - Any non-null buffer written to `*out_buf` must be freed exactly once with `spina_buf_free`.
#[no_mangle]
pub unsafe extern "C" fn spina_kernel_poll_effects(
    handle: *mut SpinaKernelHandle,
    max_items: u32,
    out_buf: *mut SpinaBuf,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| unsafe {
        if out_buf.is_null() {
            return STATUS_INVALID_ARG;
        }
        *out_buf = empty_buf();
        if handle.is_null() {
            write_out_buf(
                out_buf,
                envelope_err("invalidArg", "handle must not be null"),
            );
            return STATUS_INVALID_ARG;
        }
        let mut guard = match (*handle).state.lock() {
            Ok(g) => g,
            Err(_) => {
                write_out_buf(
                    out_buf,
                    envelope_err("lockPoisoned", "kernel mutex poisoned"),
                );
                return STATUS_POISONED;
            }
        };
        let limit = max_items as usize;
        let mut drained = Vec::new();
        while drained.len() < limit {
            match guard.effects.pop_front() {
                Some(item) => drained.push(item),
                None => break,
            }
        }
        write_out_buf(out_buf, envelope_ok(json!({ "effects": drained })));
        STATUS_OK
    }));

    match result {
        Ok(code) => code,
        Err(_) => {
            if !out_buf.is_null() {
                unsafe {
                    write_out_buf(
                        out_buf,
                        envelope_err("panic", "panic inside spina_kernel_poll_effects"),
                    );
                }
            }
            STATUS_PANIC
        }
    }
}

/// Closes and frees a kernel handle returned by `spina_kernel_open`.
///
/// # Safety
/// - `handle` must be null or a unique, live handle returned by `spina_kernel_open` that is not concurrently accessed elsewhere and has not already been closed.
#[no_mangle]
pub unsafe extern "C" fn spina_kernel_close(handle: *mut SpinaKernelHandle) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !handle.is_null() {
            unsafe {
                drop(Box::from_raw(handle));
            }
        }
    }));
}

/// Releases a buffer previously allocated by this library.
///
/// # Safety
/// - `buf` must either have a null `ptr` (or `cap == 0`) or be the exact, unaliased `SpinaBuf` returned by a `spina_kernel_*` call and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn spina_buf_free(buf: SpinaBuf) {
    unsafe { spina_buf_free_parts(buf.ptr, buf.len, buf.cap) };
}

/// Releases a buffer previously allocated by this library using flat scalar parts.
///
/// # Safety
/// - `ptr` must either be null (or `cap == 0`) or be the exact, unaliased pointer returned in a `SpinaBuf` by a `spina_kernel_*` call with matching `len` and `cap`, and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn spina_buf_free_parts(ptr: *mut u8, len: usize, cap: usize) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !ptr.is_null() && cap > 0 && len <= cap {
            unsafe {
                drop(Vec::from_raw_parts(ptr, len, cap));
            }
        }
    }));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spina_buf_free_parts_handles_null_empty_and_allocated_buffers() {
        unsafe {
            spina_buf_free_parts(std::ptr::null_mut(), 0, 0);
            spina_buf_free_parts(std::ptr::null_mut(), 10, 10);
            spina_buf_free_parts(std::ptr::NonNull::<u8>::dangling().as_ptr(), 0, 0);
        }

        let mut handle: *mut SpinaKernelHandle = std::ptr::null_mut();
        let mut out = empty_buf();
        let rc = unsafe { spina_kernel_open(std::ptr::null(), 0, &mut handle, &mut out) };
        assert_eq!(rc, STATUS_OK);
        assert!(!out.ptr.is_null());
        assert!(out.len > 0);
        assert!(out.cap >= out.len);
        unsafe {
            spina_buf_free_parts(out.ptr, out.len, out.cap);
            spina_kernel_close(handle);
        }
    }

    #[test]
    fn webchannel_cache_is_bounded_at_64_lru_entries() {
        let mut cache = WebChannelCache::default();
        for i in 0..65u8 {
            let desc: webchannel::WebChannelDescriptor = serde_json::from_value(json!({
                "id": format!("com.example.c{i}"),
                "name": format!("Channel {i}"),
                "homeURL": "https://example.com/",
                "allowedHosts": ["example.com"]
            }))
            .unwrap();
            let compiled = Arc::new(webchannel::CompiledWebChannel::new(desc));
            cache.insert((format!("com.example.c{i}"), [i; 32]), compiled);
            if i == 63 {
                // Touch entry 0 right before capacity fills so entry 1 becomes oldest and is evicted first.
                assert!(cache
                    .get(&("com.example.c0".to_string(), [0u8; 32]))
                    .is_some());
            }
        }
        assert_eq!(cache.len(), MAX_WEBCHANNEL_CACHE_ENTRIES);
        assert!(cache
            .get(&("com.example.c0".to_string(), [0u8; 32]))
            .is_some());
        assert!(cache
            .get(&("com.example.c1".to_string(), [1u8; 32]))
            .is_none());
    }
}
