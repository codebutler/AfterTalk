# ClassicShare UDP Development Notes

## Issues Encountered

### Inline assembly in C files causes branch offset errors (2026-01-03)

**Problem**: Using inline `asm()` in a `.c` file with Retro68/GCC causes "invalid byte branch offset" errors even when branches should be in range.

**Cause**: GCC wraps inline asm with `#APP`/`#NO_APP` directives and processes it through a different path. The `.section .rsrcheader` directive combined with inline asm causes the assembler to misreport branch ranges.

**Solution**: Use pure `.s` assembly files instead of inline asm in `.c` files. This works correctly (see `classicshare_udp_adev_entry.s` and `classicshare_udp_atlk.s`).

### 68000 `tst` instruction limitation (2026-01-03)

**Problem**: Assembler error "operands mismatch -- statement `tst.l %a3' ignored"

**Cause**: The 68000 CPU does not support `tst` instruction with address registers. `tst` only works with data registers and memory operands.

**Solution**: Use `move.l %an,%dn; tst.l %dn` to test address registers for zero.

**Wrong**:
```asm
tst.l %a3
beq.s label
```

**Correct**:
```asm
move.l %a3,%d0
tst.l %d0
beq.s label
```

### Synchronous MacTCP calls from LAP handler freeze system (2026-01-03)

**Problem**: System freezes completely on boot when extension is present.

**Cause**: LAP write handlers run at interrupt/deferred task level. Calling synchronous MacTCP routines (PBOpenSync, PBControlSync for init) from this context blocks indefinitely.

**Solution**: Do MacTCP initialization during `install` (AInstall control call), which runs at safe application level. The LAP handler (`doWrite`) should only do quick non-blocking operations.

### Get1Resource trap causes crash (previous session)

**Problem**: Adding Get1Resource trap (0xA81F) to ATLK code causes control panel crash even when ClassicShare UDP is NOT selected.

**Cause**: Retro68's flat binary format with `-mpcrel` doesn't handle certain Resource Manager traps correctly. The system may load/validate ATLK code in a way that triggers relocation issues.

**Solution**: Avoid Get1Resource entirely. Use lazy MacTCP initialization directly in the ATLK doWrite handler instead of loading a separate driver.
