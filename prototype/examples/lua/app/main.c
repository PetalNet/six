// Embeds the Lua package's library and runs a script with it.
#include <lauxlib.h>
#include <lualib.h>

int main(void) {
  lua_State *L = luaL_newstate();
  luaL_openlibs(L);
  int failed = luaL_dostring(L, "print(('Hello from %s!'):format(_VERSION))");
  if (failed) lua_writestringerror("%s\n", lua_tostring(L, -1));
  lua_close(L);
  return failed;
}
