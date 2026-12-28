/* Lua 5.4.7's lstrlib.c, unpatched, with two hooks put in through its macros:
   - every `l_unlikely` check charges one step to the config's instruction budget
     (lua.zig `schemify_lua_step`): `match` makes one per call, so a backtracking pattern
     is bounded by the budget like VM code; the check's value is unchanged;
   - every `l_sprintf` of a float conversion (`%a %A %e %E %f %g %G`, `string.format` and
     `%q`) goes to lua_fmt.zig, so the text is the same on every target; the others
     (integers, characters, strings, pointers) stay `vsnprintf`. */
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
void schemify_lua_step(void);
int schemify_lua_format_float(char *buf, size_t sz, const char *form, double x);
#define luai_likely(x) (__builtin_expect(((x) != 0), 1))
#define luai_unlikely(x) (schemify_lua_step(), __builtin_expect(((x) != 0), 0))
#include "lprefix.h"
#define LUA_LIB
#include "luaconf.h"

/* `snprintf(buf, sz, form, one value)`, as luaconf.h's `l_sprintf`. */
static int schemify_sprintf(char *buf, size_t sz, const char *form, ...) {
  va_list ap;
  int n;
  va_start(ap, form);
  if (strchr("aAeEfFgG", form[strlen(form) - 1]) != NULL)
    n = schemify_lua_format_float(buf, sz, form, va_arg(ap, double));
  else
    n = vsnprintf(buf, sz, form, ap);
  va_end(ap);
  return n;
}
#undef l_sprintf
#define l_sprintf(s, sz, f, i) schemify_sprintf((s), (sz), (f), (i))
#include "lstrlib.c"
