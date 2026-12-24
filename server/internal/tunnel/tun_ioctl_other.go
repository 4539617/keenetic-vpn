//go:build !mips && !mipsle && !mips64 && !mips64le

package tunnel

// TUNSETIFF = _IOW('T', 202, int) для x86, ARM и прочих архитектур с
// стандартным кодированием ioctl.
const ioctlTUNSETIFF = 0x400454ca
