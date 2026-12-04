# `pci.config`

Configuration-space access, function binding, and ECAM/PIO backends.

## Access boundary

| API | Contract |
| --- | --- |
| `ConfigSpace.from()` | Binds caller context and callbacks without validation or I/O. |
| `ConfigSpace.read(T, sbdf, offset)` / `ConfigSpace.write(T, sbdf, offset, value)` | `T` is `u8`, `u16`, or `u32`; requires `core.Offset(T)`. Raw, relative, and mismatched-width offsets are rejected at compile time. |
| Backend callbacks | Receive raw byte positions already validated by the typed offset. Enforce backend coverage and width support; do not reinterpret register semantics. Direct calls must satisfy the same trusted-offset requirements. |
| Values/errors | Native-endian integers; the backend converts PCI byte order. `OutOfBounds`, `UnsupportedAccessWidth`, and `UnalignedAccess` propagate unchanged. |

Handles borrow backend state; callers keep it valid and own presence checks,
payload construction, and compound-operation synchronization. Primitive accesses
perform no readback, retries, or rollback. Failed writes may already have changed
hardware.

## Primitive ordering

| Requirement | Contract |
| --- | --- |
| Width | Backend performs the requested target-register width without speculative, merged, repeated, or split accesses. |
| Ordering domain | Backend preserves sequential configuration transaction order, including across SBDFs. Dependent reads cannot overtake prior writes. Copied handles retain the same domain. |
| Platform access | Backend supplies required compiler/CPU ordering and host-controller access sequences. Callers supply suitable mappings and serialize conflicting users. |
| Side effects | No implicit target-register readback or retry. Host-controller accesses required to implement a transaction are permitted. |
| Completion | Register access does not imply command completion, device readiness, interrupt draining, or DMA synchronization. |

Ordering against BAR accesses, normal memory, or another backend domain requires
an explicit platform guarantee. Callers provide the required cross-domain
synchronization and device-specific waits.

## Functions

| Operation | Contract |
| --- | --- |
| `Function.from()` | Bind an SBDF without reads or validation. |
| `Function.tryFrom()` | Check Vendor ID first, then supported header format. `0xFFFF` returns `AbsentFunction` without reading header type; unsupported formats return `BadHeaderType`. |
| `Function.read(T, offset)` / `Function.write(T, offset, value)` | Bound-SBDF access with the same absolute `core.Offset(T)` requirement. |
| `Function.format()` | Live Type 0/1 check, ignoring the multifunction bit. CardBus and unknown encodings return `BadHeaderType`. |
| Identification/register reads | Live register values; presence can change after construction. |
| Setters / `Function.clearStatusBits()` | Write the supplied payload unchanged. Callers select ordinary fields, W1C bits, and triggers correctly. |
| `Function.eql()` | Same SBDF, backend context, and callback table. |

## ECAM

| Value/operation | Contract |
| --- | --- |
| `Segment` | Configuration-access coverage: segment ID and inclusive bus range. `Segment.contains()` rejects invalid ranges. |
| `Ecam(Access)` | Instantiate an ECAM backend with a caller-supplied ordered access implementation. No default access policy. |
| `Ecam.Region.base` | Mapped address corresponding to the region's first bus. |
| `Ecam.tryFrom(regions, access)` | Borrow the table and store `access` by value. Reject empty input (`NoRegions`), invalid bus ranges (`InvalidBusRange`), or repeated IDs (`DuplicateSegment`). Construction performs no I/O. |
| `Ecam.find(sbdf)` | Match segment ID; bus containment is checked during access. |
| Access | Require a matching segment and contained bus; address overflow returns `OutOfBounds` before calling the access implementation. |

Addresses use `(bus - first_bus) << 20 | device << 15 | function << 12 | offset`,
added to the region base. Reads/writes use the requested native width and PCI
little-endian encoding.

| Access method | Contract |
| --- | --- |
| `load(self: *Access, comptime T: type, address: VirtAddr) ConfigSpace.Error!T` | Ordered native-width load, for `u8`, `u16`, or `u32`. |
| `store(self: *Access, comptime T: type, address: VirtAddr, value: T) ConfigSpace.Error!void` | Ordered native-width store at the supplied address. |

Access methods are public. They interpret memory as native integers; ECAM performs
PCI byte conversion. The implementation owns compiler/platform ordering and
mapping requirements; borrowed platform state must remain valid. ECAM adds no
fences, completion operations, or access-policy allocation.

## PIO

- x86_64 mechanism 1: segment zero, conventional 256-byte window, ports CF8/CFC.
- Nonzero segments and extended accesses return `OutOfBounds` before port I/O.
  Otherwise, non-x86_64 targets return `UnsupportedAccessWidth`.
- The caller provides port-I/O permission and serializes each complete CF8/CFC
  address/data pair against every other user.
- Port primitives use compiler memory clobbers. No BAR/DMA ordering or device
  operation completion is implied.

## References

- [Configuration access](../../src/config/config.zig), [function operations](../../src/config/function.zig)
- [Segment coverage](../../src/config/segment.zig), [ECAM](../../src/config/ecam.zig), [PIO](../../src/config/pio.zig)
- [Typed offsets and wire values](core.md)
