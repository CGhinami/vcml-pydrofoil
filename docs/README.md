How I debugged the linux boot:
gdb-multiarch -q \
  -ex 'set arch riscv:rv64' \
  -ex "file sw/images/buildroot/vmlinux.elf" \
  -ex "add-symbol-file ~/pydrofoil_riscv_benchmarks/sw/linux/build/build/opensbi-1.6/build/platform/generic/firmware/fw_jump.elf -o 0x80000000" \
  -ex "add-symbol-file sw/images/buildroot/vmlinux.elf -o 0x100200000" \
  -ex "set substitute-path /app /home/chiara/pydrofoil_riscv_benchmarks/sw/linux" \
  -ex 'target remote :5001'          # :5000 for core0

set substitute-path is needed because OpenSBI was compiled in a container under /app/.... It maps those paths to your local copy, so list and bt can show OpenSBI source lines.

file $IMG/vmlinux.elf tells GDB: "Start with this program and use its address table."

add-symbol-file $IMG/vmlinux.elf -o 0x100200000 tells GDB: "Keep what you already loaded, and also load a second copy of vmlinux.elf's address table, adding 0x100200000 to every address in it."
This gives GDB a second lookup table so GDB can translate addresses into names in two different situations. a CPU core can hit Linux code before its MMU is switched on (for example, early boot or a secondary core waking up). If the CPU is at 0x80200100 with the MMU off, and you only loaded the high 0xffffffff80... addresses, GDB won't match 0x80200100 to a Linux function. Adding vmlinux.elf a second time with -o 0x100200000 shifts the table so GDB also recognizes those addresses around 0x80200000

then continue and then, when it gets stuck: cntrl C and 
(gdb) info symbol $pc
(gdb) bt                   # works in OpenSBI thanks to its DWARF
(gdb) x/6i $pc

(gdb) dprintf sbi_timer_event_start,"SET  next=%lu  clint_mtime=%lu\n",$a0,*(unsigned long*)0x0200bff8
(gdb) dprintf sbi_timer_process,"FIRE clint_mtime=%lu  cmp1=%lu\n",*(unsigned long*)0x0200bff8,*(unsigned long*)0x02004008
(gdb) c
