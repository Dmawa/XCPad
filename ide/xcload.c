// probe dylib: if dlopen + call works, the sandbox allowed L3
// (file-map-executable). TrollStore re-signs every file inside the bundle,
// which is why a bundled dylib can be mmap'd -- not a bypass, just signing.
int xcload_probe(void) { return 20261128; }
