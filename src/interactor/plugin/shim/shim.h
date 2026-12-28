/* The wasmi shim's C ABI (src/interactor/plugin/shim/src/lib.rs); only engine.zig uses it. */
#include <stddef.h>
#include <stdint.h>
typedef struct swi_plugin swi_plugin;
typedef int32_t (*swi_host_fn)(void *host, uint32_t id, const int32_t *args, uint8_t *mem,
                               size_t mem_len, uint64_t *fuel_cost);
typedef struct { const char *name; uint8_t params; uint8_t results; } swi_import;
int32_t swi_load(const uint8_t *wasm, size_t wasm_len, const swi_import *imports,
                 size_t n_imports, swi_host_fn host_fn, void *host, size_t mem_max,
                 uint64_t fuel, swi_plugin **out);
int32_t swi_export(const swi_plugin *p, const char *name, const uint8_t *params,
                   size_t n_params, const uint8_t *results, size_t n_results);
void swi_free(swi_plugin *p);
void swi_set_fuel(swi_plugin *p, uint64_t fuel);
uint64_t swi_get_fuel(const swi_plugin *p);
int32_t swi_call(swi_plugin *p, const char *name, const int64_t *args, size_t n_args,
                 int64_t *result);
uint8_t *swi_memory(swi_plugin *p, size_t *len);
size_t swi_error(uint8_t *buf, size_t cap);
