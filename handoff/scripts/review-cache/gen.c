// review11 probe tool, runs inside the sandbox: gen DIR (SIZE NAME MODE)... writes pseudo-random files.
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (argc < 2 || (argc - 2) % 3) return 9;
    puts("gen ran");
    static unsigned char buf[1 << 16];
    for (int a = 2; a < argc; a += 3) {
        long long size = atoll(argv[a]);
        char path[512]; snprintf(path, sizeof path, "%s/%s", argv[1], argv[a + 1]);
        for (char *p = path + 1; *p; p++) if (*p == '/') { *p = 0; mkdir(path, 0755); *p = '/'; }
        if (size < 0) { if (mkdir(path, 0755)) return 2; continue; }
        int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, strtol(argv[a + 2], 0, 8));
        if (fd < 0) return 3;
        unsigned long long x = 88172645463325252ULL + size + a;
        while (size > 0) {
            size_t n = size < (long long)sizeof buf ? (size_t)size : sizeof buf;
            for (size_t i = 0; i < n; i += 8) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; memcpy(buf + i, &x, 8); }
            if (write(fd, buf, n) != (ssize_t)n) return 4;
            size -= n;
        }
        if (close(fd)) return 5;
    }
    return 0;
}
