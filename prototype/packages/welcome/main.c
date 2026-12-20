#ifdef SCAN
[{"name":
#include "deps/config"
, "version": "^1.0.0"}]
#else
#include <stdio.h>
int main(void) {
    puts(
#if __has_include("deps/hello")
#include "deps/hello"
#else
#include "deps/goodbye"
#endif
    );
}
#endif
