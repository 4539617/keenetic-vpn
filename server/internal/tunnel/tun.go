// Package tunnel provides a simple TUN interface abstraction.
// On Linux this uses the universal TUN/TAP driver.
package tunnel

import (
	"fmt"
	"net"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"unsafe"
)

const (
	tunPath   = "/dev/net/tun"
	ifNameMax = 16

	// ioctl codes (Linux). TUNSETIFF зависит от архитектуры (на MIPS другое
	// кодирование _IOW) — см. tun_ioctl_*.go.
	ioctlSIOCSIFADDR = 0x8914
	ioctlSIOCSIFNETMASK = 0x891c
	ioctlSIOCSIFFLAGS = 0x8914

	iffTUN   = 0x0001
	iffNOPI  = 0x1000
)

// IFReq is the low-level ifreq struct (matches Linux kernel layout).
type ifreq struct {
	name  [ifNameMax]byte
	flags uint16
	_     [22]byte
}

// TUN represents an open TUN interface.
type TUN struct {
	f    *os.File
	name string
	mtu  int
}

// Open creates or opens a named TUN interface.
// If name is empty, the kernel assigns a name (tun0, tun1, …).
func Open(name string, mtu int) (*TUN, error) {
	// Порядок важен. os.OpenFile регистрирует файл в epoll сразу при открытии,
	// когда /dev/net/tun ещё не привязан к интерфейсу: ядро отвечает EPOLLERR, и
	// каждый Read дальше падает с "not pollable". Поэтому: открыть дескриптор,
	// TUNSETIFF, включить O_NONBLOCK и только потом os.NewFile (он увидит
	// неблокирующий режим и зарегистрирует файл в epoll уже привязанным).
	fd, err := syscall.Open(tunPath, syscall.O_RDWR|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", tunPath, err)
	}

	var req ifreq
	if name != "" {
		copy(req.name[:], name)
	}
	req.flags = iffTUN | iffNOPI

	if _, _, errno := syscall.Syscall(
		syscall.SYS_IOCTL,
		uintptr(fd),
		ioctlTUNSETIFF,
		uintptr(unsafe.Pointer(&req)),
	); errno != 0 {
		syscall.Close(fd)
		return nil, fmt.Errorf("TUNSETIFF: %w", errno)
	}

	if err := syscall.SetNonblock(fd, true); err != nil {
		syscall.Close(fd)
		return nil, fmt.Errorf("set nonblock: %w", err)
	}
	f := os.NewFile(uintptr(fd), tunPath)

	assignedName := strings.TrimRight(string(req.name[:]), "\x00")
	if mtu <= 0 {
		mtu = 1420 // sensible default for a tunneled interface
	}

	t := &TUN{f: f, name: assignedName, mtu: mtu}
	return t, nil
}

// Name returns the kernel-assigned interface name.
func (t *TUN) Name() string { return t.name }

// MTU returns the configured MTU.
func (t *TUN) MTU() int { return t.mtu }

// Read reads one IP packet from the TUN device.
func (t *TUN) Read(buf []byte) (int, error) { return t.f.Read(buf) }

// Write writes one IP packet to the TUN device.
func (t *TUN) Write(pkt []byte) (int, error) { return t.f.Write(pkt) }

// Close closes the TUN device (brings the interface down automatically).
func (t *TUN) Close() error { return t.f.Close() }

// SetupAddr assigns an IPv4 address to the TUN interface and brings it up.
// addr is in CIDR notation, e.g. "10.100.0.1/24".
func (t *TUN) SetupAddr(addr string) error {
	ip, ipNet, err := net.ParseCIDR(addr)
	if err != nil {
		return fmt.Errorf("parse addr %s: %w", addr, err)
	}

	// Use `ip addr add` — simpler than raw ioctl, works on all Linux.
	// TUN остаётся открытым между переподключениями, поэтому адрес с прошлой
	// попытки уже висит на интерфейсе, и повторный add падает ("File exists").
	// Сначала убираем его (ошибку игнорируем: на первой попытке его нет).
	// del+add, а не `replace`: в BusyBox ip команды replace нет.
	_ = exec.Command("ip", "addr", "del", addr, "dev", t.name).Run()
	if err := exec.Command("ip", "addr", "add", addr, "dev", t.name).Run(); err != nil {
		return fmt.Errorf("ip addr add: %w", err)
	}
	if err := exec.Command("ip", "link", "set", t.name, "up", "mtu", fmt.Sprint(t.mtu)).Run(); err != nil {
		return fmt.Errorf("ip link set up: %w", err)
	}

	_ = ip
	_ = ipNet
	return nil
}

// AddRoute adds a route pointing to this TUN interface.
func (t *TUN) AddRoute(dst string) error {
	return exec.Command("ip", "route", "add", dst, "dev", t.name).Run()
}
