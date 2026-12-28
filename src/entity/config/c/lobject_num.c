/* Lua 5.4.7's lobject.c with its number <-> text conversions in Zig (lua_num.zig), so
   `tostring`, `..`, `tonumber` and the lexer give the same bytes on every target: no
   `snprintf` for floats or integers, no `strtod`. */
#include <stddef.h>
#include "lprefix.h"
#define LUA_CORE
#include "luaconf.h"
int schemify_lua_number2str(char *s, size_t sz, double n);
int schemify_lua_integer2str(char *s, size_t sz, long long i);
double schemify_lua_str2number(const char *s, char **end);
#undef lua_number2str
#undef lua_integer2str
#undef lua_str2number
#define lua_number2str(s, sz, n) schemify_lua_number2str((s), (sz), (n))
#define lua_integer2str(s, sz, n) schemify_lua_integer2str((s), (sz), (n))
#define lua_str2number(s, p) ((lua_Number)schemify_lua_str2number((s), (p)))
#include "lobject.c"
