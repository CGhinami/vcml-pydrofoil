"""Layer 1: what does it cost to interrupt Pydrofoil's JIT, without SystemC?

Runs one benchmark with Pydrofoil alone, set up like the VP sets it up
(callbacks + DMI memory, start at 0x80000000, external CLINT, IRQ lines
pointer), and drives it like the VP does: cpu.run(quantum) in a loop, asking
get_htif_done() after every call.

Usage: pypy3 quantum_sweep.py <elf> <quantum> <tick>
  quantum  instructions per cpu.run() call; 0 = the whole program in one call
  tick     instructions per tick (_set_instructions_per_tick)

Prints one line:
  RESULT <quantum> <tick> <calls> <instructions> <total s> <time in run() s>
instructions is minstret; a quantum lost to ExitNow shows up as a gap between
it and the sum of what run() returned (printed as WARNING).
"""
import sys, time, gc, _pydrofoil
from cffi import FFI

ffi = FFI()
elf, quantum, tick = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])

# Guest RAM: the same window the VP gives Pydrofoil through DMI (256 KB SRAM)
RAM_BASE, RAM_SIZE = 0x80000000, 0x40000
ram = ffi.new("uint8_t[]", RAM_SIZE)
other = {}   # anything outside RAM goes through the callbacks, like MMIO in the VP

def rd(addr, width):
    a = int(addr) - RAM_BASE
    if 0 <= a and a + width <= RAM_SIZE:
        v = int.from_bytes(ffi.buffer(ram + a, width)[:], 'little')
    else:
        v = 0
        for k in range(width):
            v |= other.get(int(addr) + k, 0) << (8 * k)
    return _pydrofoil.bitvector(8 * width, v)

def wr(addr, width, value):
    a = int(addr) - RAM_BASE
    value = int(value)
    if 0 <= a and a + width <= RAM_SIZE:
        ffi.buffer(ram + a, width)[:] = value.to_bytes(width, 'little')
    else:
        for k in range(width):
            other[int(addr) + k] = (value >> (8 * k)) & 0xff

def cas(addr, width, expected, value):
    if int(rd(addr, width)) == int(expected):
        wr(addr, width, value)
        return True
    return False

callbacks = _pydrofoil.Callbacks(mem_read_intercept=rd, mem_write_intercept=wr, cas_intercept=cas)
cpu = _pydrofoil.RISCV64(elf, callbacks=callbacks)
cpu._set_sail_memory_bounds(0, 0x4000000000)          # as in gluecode.py reset()
cpu.set_verbosity(False)
cpu.add_dmi_region(RAM_BASE, RAM_SIZE, int(ffi.cast("uintptr_t", ram)))
cpu.write_register('pc', 0x80000000)                  # the VP skips the boot ROM
irq_lines = ffi.new("uint64_t *", 0)
cpu._set_ext_clint(1)
cpu._set_irq_lines_ptr(int(ffi.cast("uintptr_t", irq_lines)))
cpu._set_instructions_per_tick(tick)

# Without this a GC finalizer can raise ExitNow mid-run and lose a quantum
gc.collect()

calls = 0
instructions = 0
in_run = 0.0
t_start = time.time()
if quantum == 0:
    instructions = cpu.run(0)
    calls = 1
    in_run = time.time() - t_start
else:
    while not cpu.get_htif_done():
        t0 = time.time()
        instructions += cpu.run(quantum)
        in_run += time.time() - t0
        calls += 1
total = time.time() - t_start

minstret = int(cpu.read_register("minstret"))
if quantum != 0 and instructions != minstret:
    print("WARNING: run() returned %d instructions, minstret is %d" % (instructions, minstret))
print("RESULT %d %d %d %d %.4f %.4f" % (quantum, tick, calls, minstret, total, in_run))