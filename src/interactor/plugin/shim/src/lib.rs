//! The narrowest C ABI over wasmi that the Schemify plugin host needs: load (with a memory
//! limiter and fuel for the start function), check an export's type, set/get fuel, call an
//! export, see memory, read the last error's text. Every import is
//! `schemify.<name>(i32 x n) -> i32?`, dispatched to one host callback that may charge fuel.
//!
//! Mirrors main's `crates/plugins/plugin/src/runtime.rs` and `imports.rs::charge` (wasmi
//! pinned to 2.0.0, main's lock, so fuel totals match). Failure: a code (`E_FUEL`, `E_TRAP`,
//! `E_MODULE`) and a thread-local message, never a panic across the C boundary for guest
//! input.
#![allow(unsafe_code, clippy::missing_safety_doc)]

use std::cell::RefCell;
use std::ffi::{CStr, c_char, c_void};
use std::fmt::Display;

use wasmi::errors::FuncError;
use wasmi::{
    Caller, Config, Engine, Error, Func, FuncType, Linker, Memory, Module, Store, StoreLimits,
    StoreLimitsBuilder, TrapCode, Val, ValType,
};

pub const OK: i32 = 0;
pub const E_FUEL: i32 = 8;
pub const E_TRAP: i32 = 10;
pub const E_MODULE: i32 = 11;

/// `swi_export` answers.
pub const EXPORT_OK: i32 = 0;
pub const EXPORT_ABSENT: i32 = 1;
pub const EXPORT_MISTYPED: i32 = 2;

/// Host import callback: returns the import's i32 result (ignored for no-result imports);
/// `fuel_cost` is extra fuel the host charges (1 per 8 bytes moved, plugin-abi §3). `mem` is
/// null and `mem_len` 0 until the instance's memory is resolved (start function).
pub type HostFn = unsafe extern "C" fn(
    host: *mut c_void,
    id: u32,
    args: *const i32,
    mem: *mut u8,
    mem_len: usize,
    fuel_cost: *mut u64,
) -> i32;

#[repr(C)]
pub struct Import {
    pub name: *const c_char,
    pub params: u8,
    pub results: u8,
}

struct Data {
    limits: StoreLimits,
    memory: Option<Memory>,
    host_fn: HostFn,
    host: *mut c_void,
}

pub struct Plugin {
    store: Store<Data>,
    instance: wasmi::Instance,
}

thread_local! {
    /// The `Display` text of the last failure on this thread.
    static LAST_ERROR: RefCell<String> = const { RefCell::new(String::new()) };
}

fn set_error(text: impl Display) {
    LAST_ERROR.with(|last| *last.borrow_mut() = text.to_string());
}

fn code(e: &Error) -> i32 {
    match e.as_trap_code() {
        Some(TrapCode::OutOfFuel) => E_FUEL,
        _ => E_TRAP,
    }
}

fn val_type(raw: u8) -> ValType {
    if raw == 1 { ValType::I64 } else { ValType::I32 }
}

/// Charges `cost` fuel after an import, saturating at zero as main's `imports::charge`
/// does: the guest then traps with `OutOfFuel` at its next fuel check.
fn charge(caller: &mut Caller<'_, Data>, cost: u64) {
    if cost == 0 {
        return;
    }
    let left = caller.get_fuel().expect("fuel is on");
    caller.set_fuel(left.saturating_sub(cost)).expect("fuel is on");
}

fn linker(engine: &Engine, imports: &[Import]) -> Linker<Data> {
    debug_assert!(imports.len() < u32::MAX as usize, "import ids are u32");
    let mut linker = Linker::<Data>::new(engine);
    // tidy: allow(allocation-in-loop) one FuncType per import, once per load
    for (id, imp) in imports.iter().enumerate() {
        debug_assert!(imp.params <= 8, "the host callback takes 8 args");
        let name = unsafe { CStr::from_ptr(imp.name) }.to_str().expect("utf-8 import name");
        let ty = FuncType::new(
            vec![ValType::I32; imp.params as usize], // tidy: allow(allocation-in-loop) per import
            vec![ValType::I32; imp.results as usize], // tidy: allow(allocation-in-loop) per import
        );
        let id = id as u32;
        let host = move |mut caller: Caller<'_, Data>, params: &[Val], results: &mut [Val]| {
            let mut args = [0i32; 8];
            for (a, p) in args.iter_mut().zip(params) {
                *a = p.i32().expect("all params are i32");
            }
            let (f, h) = (caller.data().host_fn, caller.data().host);
            let mut cost = 0u64;
            let r = match caller.data().memory {
                Some(m) => {
                    let mem = m.data_mut(&mut caller);
                    unsafe { f(h, id, args.as_ptr(), mem.as_mut_ptr(), mem.len(), &mut cost) }
                }
                None => unsafe { f(h, id, args.as_ptr(), std::ptr::null_mut(), 0, &mut cost) },
            };
            charge(&mut caller, cost);
            if let Some(slot) = results.first_mut() {
                *slot = Val::I32(r);
            }
            Ok(())
        };
        linker.func_new("schemify", name, ty, host).expect("one definition per name");
    }
    linker
}

/// Compiles, links and starts `wasm` with `fuel` for the start function and resolves its
/// `memory` export. On failure returns the code and leaves the message for `swi_error`.
#[unsafe(no_mangle)]
// tidy: allow(too-many-parameters) fixed C ABI of shim.h, called once per plugin load
pub unsafe extern "C" fn swi_load(
    wasm: *const u8,
    wasm_len: usize,
    imports: *const Import,
    n_imports: usize,
    host_fn: HostFn,
    host: *mut c_void,
    mem_max: usize,
    fuel: u64,
    out: *mut *mut Plugin,
) -> i32 {
    assert!(!wasm.is_null(), "valid wasm pointer");
    assert!(!out.is_null(), "valid out pointer");
    debug_assert!(fuel > 0, "a zero budget can run nothing");
    let wasm = unsafe { std::slice::from_raw_parts(wasm, wasm_len) };
    let imports = unsafe { std::slice::from_raw_parts(imports, n_imports) };
    let mut config = Config::default();
    config.consume_fuel(true);
    let engine = Engine::new(&config);
    let module = match Module::new(&engine, wasm) {
        Ok(module) => module,
        Err(e) => {
            set_error(&e);
            return E_MODULE;
        }
    };
    let limits = StoreLimitsBuilder::new()
        .memory_size(mem_max)
        .memories(1)
        .instances(1)
        .tables(4)
        .table_elements(1 << 20)
        .build();
    let mut store = Store::new(&engine, Data { limits, memory: None, host_fn, host });
    store.limiter(|d| &mut d.limits);
    store.set_fuel(fuel).expect("fuel is on");
    let instance = match linker(&engine, imports).instantiate_and_start(&mut store, &module) {
        Ok(i) => i,
        Err(e) => {
            set_error(&e);
            return if e.as_trap_code().is_some() { code(&e) } else { E_MODULE };
        }
    };
    let Some(memory) = instance.get_memory(&store, "memory") else {
        set_error("export memory: absent");
        return E_MODULE;
    };
    store.data_mut().memory = Some(memory);
    unsafe { *out = Box::into_raw(Box::new(Plugin { store, instance })) };
    OK
}

/// Checks export `name` against a function type (raw types: 0 = i32, 1 = i64), as wasmi's
/// `get_typed_func` does. `EXPORT_ABSENT` only when there is no export of that name at all;
/// a non-function export or another type is `EXPORT_MISTYPED`. Both leave the message
/// `export <name>: <wasmi text>` for `swi_error`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swi_export(
    p: *const Plugin,
    name: *const c_char,
    params: *const u8,
    n_params: usize,
    results: *const u8,
    n_results: usize,
) -> i32 {
    assert!(!p.is_null(), "a loaded plugin");
    debug_assert!(n_params <= 3, "the ABI's exports take at most 3 params");
    debug_assert!(n_results <= 1, "the ABI's exports return at most 1 value");
    let p = unsafe { &*p };
    let name = unsafe { CStr::from_ptr(name) }.to_str().expect("utf-8 export name");
    let params = unsafe { std::slice::from_raw_parts(params, n_params) };
    let results = unsafe { std::slice::from_raw_parts(results, n_results) };
    let Some(export) = p.instance.get_export(&p.store, name) else {
        set_error(format_args!("export {name}: {}", Error::from(FuncError::ExportedFuncNotFound)));
        return EXPORT_ABSENT;
    };
    let Some(func) = export.into_func() else {
        set_error(format_args!("export {name}: {}", Error::from(FuncError::ExportedFuncNotFound)));
        return EXPORT_MISTYPED;
    };
    let ty = func.ty(&p.store);
    let same = |got: &[ValType], want: &[u8]| {
        got.iter().copied().eq(want.iter().map(|&t| val_type(t)))
    };
    let mismatch = if ty.params().len() != params.len() {
        Some(FuncError::MismatchingParameterLen)
    } else if !same(ty.params(), params) {
        Some(FuncError::MismatchingParameterType)
    } else if ty.results().len() != results.len() {
        Some(FuncError::MismatchingResultLen)
    } else if !same(ty.results(), results) {
        Some(FuncError::MismatchingResultType)
    } else {
        None
    };
    match mismatch {
        None => EXPORT_OK,
        Some(e) => {
            set_error(format_args!("export {name}: {}", Error::from(e)));
            EXPORT_MISTYPED
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn swi_free(p: *mut Plugin) {
    drop(unsafe { Box::from_raw(p) });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn swi_set_fuel(p: *mut Plugin, fuel: u64) {
    unsafe { &mut *p }.store.set_fuel(fuel).expect("fuel is on");
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn swi_get_fuel(p: *const Plugin) -> u64 {
    unsafe { &*p }.store.get_fuel().expect("fuel is on")
}

/// Calls export `name` with i32/i64 args (by the export's own param types); its first result,
/// widened to i64 (an i32 sign-extended), goes to `result`. `E_MODULE` if the export is
/// absent or the arity differs; `E_FUEL` / `E_TRAP` if the guest fails.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swi_call(
    p: *mut Plugin,
    name: *const c_char,
    args: *const i64,
    n_args: usize,
    result: *mut i64,
) -> i32 {
    assert!(!p.is_null(), "a loaded plugin");
    assert!(!result.is_null(), "valid result pointer");
    debug_assert!(n_args <= 3, "the ABI's exports take at most 3 args");
    let p = unsafe { &mut *p };
    let name = unsafe { CStr::from_ptr(name) }.to_str().expect("utf-8 export name");
    let Some(func): Option<Func> = p.instance.get_func(&p.store, name) else {
        set_error(format_args!("export {name}: absent"));
        return E_MODULE;
    };
    let ty = func.ty(&p.store);
    let args = unsafe { std::slice::from_raw_parts(args, n_args) };
    if ty.params().len() != n_args || ty.results().len() > 1 {
        set_error(format_args!("export {name}: arity"));
        return E_MODULE;
    }
    let vals: Vec<Val> = ty
        .params()
        .iter()
        .zip(args)
        .map(|(t, &a)| match t {
            ValType::I64 => Val::I64(a),
            _ => Val::I32(a as i32),
        })
        .collect();
    let mut out = [Val::I64(0)];
    let n_out = ty.results().len();
    if let Err(e) = func.call(&mut p.store, &vals, &mut out[..n_out]) {
        set_error(&e);
        return code(&e);
    }
    if n_out == 1 {
        let widened = match out[0] {
            Val::I32(v) => i64::from(v),
            Val::I64(v) => v,
            _ => 0,
        };
        unsafe { *result = widened };
    }
    OK
}

/// The guest's linear memory; valid until the next call (memory.grow may move it).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swi_memory(p: *mut Plugin, len: *mut usize) -> *mut u8 {
    let p = unsafe { &mut *p };
    let m = p.store.data().memory.expect("resolved at load");
    let data = m.data_mut(&mut p.store);
    unsafe { *len = data.len() };
    data.as_mut_ptr()
}

/// Copies the last failure's text on this thread into `buf` (at most `cap` bytes, no NUL)
/// and returns its full length.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swi_error(buf: *mut u8, cap: usize) -> usize {
    LAST_ERROR.with(|last| {
        let text = last.borrow();
        let n = text.len().min(cap);
        if n > 0 {
            unsafe { std::ptr::copy_nonoverlapping(text.as_ptr(), buf, n) };
        }
        text.len()
    })
}
