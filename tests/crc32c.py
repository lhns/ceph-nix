# Ceph's crc32c as the CPU dispatch picks it, on every alignment of short buffers and a few long ones, against the
# table-driven code (ceph_crc32c_sctp) and a known check value. Run with the image's or the package's Python (it needs
# the rados module, which loads libceph-common), under tests/cpu.sh's qemu-user CPU models and in the crc32c VM test.
# 21.2.0's SSE 4.2 path without PCLMUL (ceph_crc32c_intel_fast) read past short buffers whose end lies more bytes past
# an 8-byte boundary than they are long, and segfaulted (patch 0038); the messenger checksums such buffers.
import ctypes
import rados  # noqa: F401 (loads libceph-common.so.2, which the CDLL below then finds by its soname)

lib = ctypes.CDLL("libceph-common.so.2")
Crc = ctypes.CFUNCTYPE(ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_uint)
chosen_addr = ctypes.CFUNCTYPE(ctypes.c_void_p)(("ceph_choose_crc32", lib))()
chosen, table = Crc(chosen_addr), Crc(("ceph_crc32c_sctp", lib))
names = [n for n in ("ceph_crc32c_intel_fast_avx512_vpclmul", "ceph_crc32c_intel_fast_pclmul",
                     "ceph_crc32c_intel_fast", "ceph_crc32c_sctp")
         if hasattr(lib, n) and ctypes.cast(getattr(lib, n), ctypes.c_void_p).value == chosen_addr]
print("crc32c dispatch:", names[0] if names else hex(chosen_addr), flush=True)

check = ctypes.create_string_buffer(b"123456789", 9)
assert chosen(0xFFFFFFFF, ctypes.addressof(check), 9) ^ 0xFFFFFFFF == 0xE3069283, "crc32c check value"

data = bytes((i * 7 + 3) & 0xFF for i in range(8192))
buf = ctypes.create_string_buffer(data, len(data) + 64)
base = (ctypes.addressof(buf) + 7) & ~7  # 8-byte aligned, so offset o puts the start o bytes past a boundary
bad = [(o, n) for o in range(8) for n in list(range(65)) + [100, 255, 1000, 4096, 8000]
       if chosen(0xFFFFFFFF, base + o, n) != table(0xFFFFFFFF, base + o, n)]
assert not bad, f"dispatched crc32c differs from the table code at (offset, length) {bad[:10]}"
print("crc32c ok", flush=True)
