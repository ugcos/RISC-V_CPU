/* Shared library half of mmutest: proves the dynamic linker resolved a symbol from a non-libc .so. */
int mmut_lib_add(int a, int b) { return a + b + 1000; }
