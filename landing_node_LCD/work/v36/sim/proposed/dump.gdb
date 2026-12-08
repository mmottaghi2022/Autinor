#
#  dump.gdb -- PROPOSED REPLACEMENT for work\v36\sim\dump.gdb (not applied).
#
#  Attach to a QEMU model that was started with `-S` and read the harness results out of RAM.
#
#  The original script stopped with `break sim_done`.  That does not work: sim_done is DATA in .bss
#  (nm -S: 20202fc8 00000004 B sim_done), so gdb replies
#      Function "sim_done" not defined.
#  and creates no breakpoint at all; the following `continue` then runs the harness's final
#      fd0: e7fe   b.n 0xfd0
#  for ever.  Stopping on CODE instead is deterministic: harness.c:99 resolves to 0xfd0, the self-loop
#  that is only reachable after the `str` that sets sim_done = 1 (0xfce), i.e. after every test ran.
#
#  sim_results[] layout (harness.c):  [0] = count of values, then (id, value) pairs.
#  Expected: id 3 = 0 (first upload committed)          id 8  = 0 (replacement committed)
#            id 6 = 0 (image written where expected)    id 10 = 0 (OLD bytes still on the media)
#            id 11 = 9 (erase refused, clean failure)   id 15 = 5 (CRC mismatch refused)
#            id 5 = 0 (ObjRead ok)                      id 19 = 0 (font intact after failures)
#
set confirm off
set pagination off
set architecture armv7
file D:/Projects/Autinor/landing_node_LCD/work/v36/sim/out/store_harness_qemu.elf
target remote localhost:1234
echo \n=== stopped at reset; breakpoint on harness.c:99 (the loop after sim_done = 1) ===\n
break harness.c:99
continue
echo \n=== the harness finished; sim_done must be 1, sim_nresults 42 ===\n
print sim_done
print sim_nresults
echo \n=== sim_results[] (id, value pairs; ids are commented in harness.c) ===\n
x/48dw &sim_results
echo \n=== the store statics, straight from the running target ===\n
print/x s_dir
print s_dir.count
print s_dir.nextPage
print s_dir.seq
print s_upOn
print s_oldOk
detach
quit
