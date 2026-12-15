V3.4 DIAG - flashing handover (each filename carries its load address)
=====================================================================

lcdnode-full-v3.4-diag__base-08000000.bin     60 748 B
  sha256 4B1895FBFA6EEA5383A124FD370403A6DD85F1BA8FB5260FED86D6774BFCBADA
  = 8 192 B bootloader (0x08000000) + 52 556 B DIAG app (0x08002000).
  USE THIS with stm32flash / lcd-flash-romloader.ps1 / lcd-flash-stm32flash.ps1:
  those erase GLOBALLY, and this file restores the bootloader as well.

lcdnode-app-v3.4-diag__base-08002000.bin      52 556 B
  sha256 EF2DFF9634D074FD3F00888BA3FAE326BAD66B0FEF44FBEEE11747C6875A9605
  = DIAG application only. Its Reset vector is 0x0800C98D, i.e. it is linked to RUN
  from 0x08002000. Flashing it at 0x08000000 produces a silent board (it jumps 8 KB
  into the wrong code) - this already happened once on 2026-12-01.
  Only valid with a flasher that erases the app region alone, e.g. the bootloader
  route tools\lcd-flash-uart.ps1 (2 Mbaud). It needs the bootloader to be present.

stm32flash syntax that is easy to get wrong:
   stm32flash -w <file> -v -g 0x08000000 -b 115200 COM5   <- -w alone writes at 0x08000000
   -S <addr> is what moves the write address; there is no default of 0x08002000.

Never pass -NoErase: NOR only clears bits, so writing over live bytes gives (old AND new).

After a correct flash the console (COM5, 921600 8N1) prints: v3.4 alive
LED: 3 blinks + 3 s solid, then 1 Hz.
IDENT (0x2A1 answer to PING) d3 = 0x04 ; doctor (0x7E0 N) d2 d3 = 03 04.
