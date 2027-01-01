// review8 probe tool: cp SRC DST, creating DST's parent directories; argv[3] = mode in octal (default 755).
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
int main(int argc, char **argv) {
    if (argc < 3) return 9;
    char path[512]; snprintf(path, sizeof path, "%s", argv[2]);
    for (char *p = path + 1; *p; p++) if (*p == '/') { *p = 0; mkdir(path, 0755); *p = '/'; }
    FILE *in = fopen(argv[1], "rb"), *out = fopen(argv[2], "wb");
    if (!in || !out) return 1;
    char buf[65536]; size_t n;
    while ((n = fread(buf, 1, sizeof buf, in)) > 0) if (fwrite(buf, 1, n, out) != n) return 2;
    if (fclose(out)) return 3;
    return chmod(argv[2], argc > 3 ? strtol(argv[3], 0, 8) : 0755);
}
