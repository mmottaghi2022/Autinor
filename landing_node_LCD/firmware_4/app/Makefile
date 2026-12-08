#
#  Makefile -- build the LCD node V2.0 application with an ARM GNU toolchain.
#
#      cd firmware\app
#      make                 -> out\lcdnode.elf / .hex / .bin
#      make size            -> the flash/RAM budget
#      make clean
#
#  The Keil project (lcdnode.uvprojx) builds the same sources; this file exists so the tree can be
#  compiled on a machine without Keil. Both must obey the same memory map:
#      IROM 0x08002000 .. 0x0800FBFF  (8 KB bootloader below, 1 KB settings page above)
#      IRAM 0x20000000 .. 0x20004FFF  (20 KB)
#
#  The vendor CMSIS tree lives under a path with spaces, which make cannot carry comfortably, so it is
#  reached through a junction:  firmware\vendor-cmsis  ->  ...\Display5inch-Firmware 1398-11-08\Libraries\CMSIS
#
TOOLCHAIN ?= ../../../tools/gcc-arm
GCC       := $(firstword $(wildcard $(TOOLCHAIN)/*/bin/arm-none-eabi-gcc.exe) $(wildcard $(TOOLCHAIN)/bin/arm-none-eabi-gcc.exe))
ifeq ($(GCC),)
$(error arm-none-eabi-gcc not found - run tools\out\get-arm-gcc.ps1 first or set TOOLCHAIN=)
endif
CC   := $(GCC)
OBJCOPY := $(subst gcc.exe,objcopy.exe,$(GCC))
SIZE    := $(subst gcc.exe,size.exe,$(GCC))

CMSIS := ../vendor-cmsis

DEFS  := -DSTM32F10X_MD -DVECT_TAB_OFFSET=0x2000
INCS  := -I. -I$(CMSIS)/CM3/CoreSupport -I$(CMSIS)/CM3/DeviceSupport/ST/STM32F10x
CPU   := -mcpu=cortex-m3 -mthumb
CFLAGS := $(CPU) -Os -g3 -Wall -Wextra -std=gnu99 $(DEFS) $(INCS) \
          -ffunction-sections -fdata-sections -fno-common -Wno-unused-parameter
ASFLAGS := $(CPU) -g
LDFLAGS := $(CPU) -Tlinker.ld -specs=nosys.specs -specs=nano.specs \
           -Wl,--gc-sections -Wl,-Map=out/lcdnode.map -Wl,--print-memory-usage

SRC := main.c app.c lcd.c nand.c store.c font.c layout.c map.c proto.c ican.c uart.c uio.c crep.c config.c menu.c crc32.c
CMSIS_SRC := $(CMSIS)/CM3/CoreSupport/core_cm3.c \
             $(CMSIS)/CM3/DeviceSupport/ST/STM32F10x/system_stm32f10x-.c
ASM_SRC := $(CMSIS)/CM3/DeviceSupport/ST/STM32F10x/startup/gcc_ride7/startup_stm32f10x_md.s

OBJDIR := out/obj
OBJS := $(addprefix $(OBJDIR)/,$(SRC:.c=.o)) \
        $(OBJDIR)/core_cm3.o $(OBJDIR)/system_stm32f10x.o \
        $(OBJDIR)/startup_stm32f10x_md.o

.PHONY: all clean size
all: out/lcdnode.hex out/lcdnode.bin

$(OBJDIR):
	@mkdir $(OBJDIR) 2>nul || true

$(OBJDIR)/%.o: %.c | $(OBJDIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(OBJDIR)/core_cm3.o: $(CMSIS)/CM3/CoreSupport/core_cm3.c | $(OBJDIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(OBJDIR)/system_stm32f10x.o: $(CMSIS)/CM3/DeviceSupport/ST/STM32F10x/system_stm32f10x-.c | $(OBJDIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(OBJDIR)/startup_stm32f10x_md.o: $(ASM_SRC) | $(OBJDIR)
	$(CC) $(ASFLAGS) -c $< -o $@

out/lcdnode.elf: $(OBJS) linker.ld
	$(CC) $(LDFLAGS) $(OBJS) -o $@
	$(SIZE) $@

out/lcdnode.hex: out/lcdnode.elf
	$(OBJCOPY) -O ihex $< $@

out/lcdnode.bin: out/lcdnode.elf
	$(OBJCOPY) -O binary $< $@

size: out/lcdnode.elf
	$(SIZE) -A -x $<

clean:
	-rmdir /s /q $(OBJDIR) 2>nul || true
	-del /q out\lcdnode.elf out\lcdnode.hex out\lcdnode.bin out\lcdnode.map 2>nul || true
