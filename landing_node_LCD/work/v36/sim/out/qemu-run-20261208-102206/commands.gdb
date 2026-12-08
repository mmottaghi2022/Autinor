set confirm off
set pagination off
set width 0
set height 0
set breakpoint pending off
file D:/Projects/Autinor/landing_node_LCD/work/v36/sim/out/store_harness_qemu.elf
target remote localhost:56067
break harness.c:99
printf "RUNNER-CONNECTED port=56067\n"
continue
printf "RUNNER-STOP pc=0x%x\n", $pc
printf "RUNNER-DONE %d\n", sim_done
printf "RUNNER-N %d\n", sim_nresults
set $i = 0
while $i < sim_nresults
  printf "RUNNER-PAIR %d %d\n", sim_results[$i], sim_results[$i + 1]
  set $i = $i + 2
end
printf "RUNNER-STATE count=%d nextPage=%d seq=%d upOn=%d oldOk=%d slot=%d\n", s_dir.count, s_dir.nextPage, s_dir.seq, s_upOn, s_oldOk, s_slot
printf "RUNNER-ENT used=%d kind=%d index=%d startPage=%d pages=%d len=%d crc=%u\n", s_dir.ent[0].used, s_dir.ent[0].kind, s_dir.ent[0].index, s_dir.ent[0].startPage, s_dir.ent[0].pages, s_dir.ent[0].len, s_dir.ent[0].crc
printf "RUNNER-COMPLETION: reached\n"
monitor quit
quit
