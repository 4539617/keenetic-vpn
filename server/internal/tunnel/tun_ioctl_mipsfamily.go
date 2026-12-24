//go:build mips || mipsle || mips64 || mips64le

package tunnel

// TUNSETIFF = _IOW('T', 202, int). На MIPS направление _IOW кодируется как 4
// (а не 1, как на x86/ARM), поэтому значение 0x800454ca, а не 0x400454ca.
const ioctlTUNSETIFF = 0x800454ca
