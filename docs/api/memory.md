# `pci.memory`

Bounded 32-bit access to backend-owned BAR memory.

| API/value | Contract |
| --- | --- |
| `BarMemory.from()` | Bind context, callbacks, and byte length without I/O or mapping validation. |
| `BarMemory.read32()` / `BarMemory.write32()` | BAR-relative byte offset; require the complete four-byte access inside `len`, aligned to four bytes. Bounds errors precede alignment errors. |
| Rejected access | `BarMemoryOutOfBounds` or `UnalignedAccess` before any callback, including overflowing offsets and zero-length regions. |
| Backend | Performs ordered 32-bit device accesses and PCI little-endian conversion; errors propagate unchanged. The accessor adds no volatile access, barriers, readback, or rollback. |

The handle borrows backend state. Callers provide valid backing resources,
serialize device-specific compound operations, and resolve MSI-X table/PBA
offsets within the selected BAR.

## Primitive ordering

| Requirement | Contract |
| --- | --- |
| Access | One aligned 32-bit register access per callback; no speculative, merged, repeated, or split target accesses. |
| Ordering | Backend preserves sequential access order within its documented device ordering domain, including required compiler/CPU barriers and mapping attributes. Copied handles retain the same domain. |
| Posted writes | A successful write may remain posted. Neither callback return nor an arbitrary `read32()` is a portable completion guarantee. |
| Other domains | No implicit ordering against configuration access, other mappings, normal memory, or DMA. |

Callers establish required completion and cross-domain ordering, serialize
conflicting users, and synchronize in-flight device activity. Read-modify-write
and multi-register operations are non-atomic. Failed writes may have taken effect;
no implicit verification, rollback, or retry.

## References

- [BAR-memory accessor](../../src/memory/bar.zig)
- [Configuration access](config.md), [BAR decoding](bar.md)
