// review8 probe tool: runs inside the sandbox.
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>
static int cmp(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }
static void name(const char *s) {
    for (; *s; s++) if (*s > 32 && *s < 127 && *s != '%') putchar(*s); else printf("%%%02x", (unsigned char)*s);
}
static void walk(const char *path, const char *shown) {
    DIR *d = opendir(path);
    if (!d) { printf("E "); name(shown); printf("\n"); return; }
    char **names = 0; size_t n = 0; struct dirent *e;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        names = realloc(names, (n + 1) * sizeof *names); names[n++] = strdup(e->d_name);
    }
    closedir(d);
    qsort(names, n, sizeof *names, cmp);
    for (size_t i = 0; i < n; i++) {
        size_t len = strlen(path) + strlen(names[i]) + 2, slen = strlen(shown) + strlen(names[i]) + 2;
        char *child = malloc(len), *cs = malloc(slen);
        snprintf(child, len, "%s/%s", path, names[i]);
        snprintf(cs, slen, "%s%s%s", shown, *shown ? "/" : "", names[i]);
        struct stat st;
        if (lstat(child, &st)) { printf("? "); name(cs); printf("\n"); continue; }
        if (S_ISDIR(st.st_mode)) { printf("D "); name(cs); printf("\n"); walk(child, cs); }
        else {
            unsigned long sum = 5381; int c; FILE *f = fopen(child, "r");
            if (f) { while ((c = fgetc(f)) != EOF) sum = sum * 33 + c; fclose(f); }
            printf("%c ", S_ISREG(st.st_mode) ? 'F' : S_ISLNK(st.st_mode) ? 'L' : 'O'); name(cs);
            printf(" %o %ld %lx\n", st.st_mode & 0777, (long)st.st_size, sum);
        }
    }
}
int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[1], "ls")) { walk(argv[2], ""); return 0; }
    if (argc == 2 && !strcmp(argv[1], "nofile")) {
        struct rlimit r; getrlimit(RLIMIT_NOFILE, &r);
        printf("%llu %llu\n", (unsigned long long)r.rlim_cur, (unsigned long long)r.rlim_max); return 0;
    }
    return 9;
}
