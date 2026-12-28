(module (memory (export "memory") 1)
             (func (export "schemify_abi") (result i32) i32.const 1)
             (func (export "schemify_alloc") (param i32) (result i32) i32.const 16)
             (func (export "schemify_on_event") (param i32 i32) (result i64) i64.const 0))