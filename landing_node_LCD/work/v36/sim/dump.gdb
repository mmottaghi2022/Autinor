#
#  dump.gdb -- attach to the QEMU model, let the harness finish, read the results out of RAM.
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
echo \n=== stopped at reset; hardware breakpoint on sim_done ===\n
break sim_done
continue
echo \n=== sim_results[] (id, value pairs; ids are commented in harness.c) ===\n
x/48dw &sim_results
echo \n=== the store statics, straight from the running target ===\n
print/x s_dir
print s_dir.count
print s_dir.nextPage
print s_upOn
print s_oldOk
detach
quit
