//
//  board.h -- the LCD node V2.0 hardware map.
//
//  Every pin here was read out of the vendor drivers that run on this board and cross-checked
//  against the schematic (docs\lcd-node-v2-milestone.md §1). Nothing is guessed.
//
//  The LCD and the NAND share one 8-bit bus (PC0-PC7), so they can never be driven at the same
//  instant: painting from NAND is a read-then-write stream, and an upload paints between chunks.
//
#ifndef BOARD_H
#define BOARD_H

#include "stm32f10x.h"

// ---------------------------------------------------------------- clocks ---
#define HSE_HZ              8000000UL
/* The clock clock_init() actually achieved. UART and TIM4 derive from these rather than from the
   constants above, so a board whose crystal does not start still runs (at HSI 8 MHz) and can be
   talked to instead of hanging silently in the HSE wait loop. */
extern uint32_t g_core_hz;
extern uint32_t g_apb2_hz;
#define SYSCLK_HZ           72000000UL
#define APB1_HZ             36000000UL      /* HCLK/2                                */
#define APB2_HZ             72000000UL      /* HCLK                                  */
#define TIM_CLK_HZ          72000000UL      /* APB1 prescaler != 1 -> timer x2       */

// --------------------------------------------------------------- the bus ---
// data: PC0-PC7   control: PORTB
#define BUS_DATA_PORT       GPIOC
#define BUS_CTRL_PORT       GPIOB
#define BUS_DATA_MASK       0x00FFUL

#define PIN_LCD_CS          15
#define PIN_LCD_DC          13
#define PIN_LCD_WR          0
#define PIN_LCD_RD          14
#define PIN_LCD_RST         6

#define PIN_NAND_RE         1
#define PIN_NAND_WP         2
#define PIN_NAND_CE         4
#define PIN_NAND_RB         5
#define PIN_NAND_WE         10
#define PIN_NAND_CLE        11
#define PIN_NAND_ALE        12

#define LO(p)               (1UL << (p))
#define HI(p)               (1UL << ((p) + 16))   /* BSRR clear half            */

#define LCD_CS_L            BUS_CTRL_PORT->BSRR = HI(PIN_LCD_CS)
#define LCD_CS_H            BUS_CTRL_PORT->BSRR = LO(PIN_LCD_CS)
#define LCD_DC_L            BUS_CTRL_PORT->BSRR = HI(PIN_LCD_DC)
#define LCD_DC_H            BUS_CTRL_PORT->BSRR = LO(PIN_LCD_DC)
#define LCD_WR_L            BUS_CTRL_PORT->BSRR = HI(PIN_LCD_WR)
#define LCD_WR_H            BUS_CTRL_PORT->BSRR = LO(PIN_LCD_WR)
#define LCD_RD_L            BUS_CTRL_PORT->BSRR = HI(PIN_LCD_RD)
#define LCD_RD_H            BUS_CTRL_PORT->BSRR = LO(PIN_LCD_RD)
#define LCD_RST_L           BUS_CTRL_PORT->BSRR = HI(PIN_LCD_RST)
#define LCD_RST_H           BUS_CTRL_PORT->BSRR = LO(PIN_LCD_RST)

#define NAND_CE_L           BUS_CTRL_PORT->BSRR = HI(PIN_NAND_CE)
#define NAND_CE_H           BUS_CTRL_PORT->BSRR = LO(PIN_NAND_CE)
#define NAND_CLE_H          BUS_CTRL_PORT->BSRR = LO(PIN_NAND_CLE)
#define NAND_CLE_L          BUS_CTRL_PORT->BSRR = HI(PIN_NAND_CLE)
#define NAND_ALE_H          BUS_CTRL_PORT->BSRR = LO(PIN_NAND_ALE)
#define NAND_ALE_L          BUS_CTRL_PORT->BSRR = HI(PIN_NAND_ALE)
#define NAND_WE_H           BUS_CTRL_PORT->BSRR = LO(PIN_NAND_WE)
#define NAND_WE_L           BUS_CTRL_PORT->BSRR = HI(PIN_NAND_WE)
#define NAND_RE_H           BUS_CTRL_PORT->BSRR = LO(PIN_NAND_RE)
#define NAND_RE_L           BUS_CTRL_PORT->BSRR = HI(PIN_NAND_RE)
#define NAND_WP_H           BUS_CTRL_PORT->BSRR = LO(PIN_NAND_WP)
#define NAND_WP_L           BUS_CTRL_PORT->BSRR = HI(PIN_NAND_WP)   /* vendor idle state: protected */
#define NAND_RB             (BUS_CTRL_PORT->IDR & LO(PIN_NAND_RB))

/* one byte on the shared bus, LCD side */
#define BUS_OUT(x)          BUS_DATA_PORT->BSRR = (BUS_DATA_MASK << 16) | ((x) & BUS_DATA_MASK)
/* read one byte back (the NAND drives the bus) */
#define BUS_IN(x)           do { BUS_CTRL_PORT->BSRR = LO(PIN_NAND_RE); \
                                 BUS_CTRL_PORT->BSRR = LO(PIN_NAND_RE); \
                                 (x) = (uint8_t)(BUS_DATA_PORT->IDR & BUS_DATA_MASK); \
                                 NAND_RE_H; } while (0)

#define BUS_DIR_OUT()       BUS_DATA_PORT->CRL = 0x33333333
#define BUS_DIR_IN()        BUS_DATA_PORT->CRL = 0x44444444

// ------------------------------------------------------------- the panel ---
// 8-bit bus, 3 bytes per pixel (RGB888), colour word convention 0xBBGGRR:
//  COLOR_RED (0x0000FF) is sent as 00 00 FF and lands as red because MADCTL sets BGR.
#define COLOR_BLACK         0x000000UL
#define COLOR_WHITE         0xFFFFFFUL
#define COLOR_AMBER         0x00A5FFUL
#define COLOR_GREEN         0x00FF00UL
#define COLOR_RED           0x0000FFUL
#define COLOR_BLUE          0xFF0000UL
#define COLOR_GREY          0x808080UL

#define PANEL_W_LANDSCAPE   854
#define PANEL_H_LANDSCAPE   480
#define PANEL_W_PORTRAIT    480
#define PANEL_H_PORTRAIT    854

// ------------------------------------------------------------- the NAND ---
#define NAND_PAGE_SIZE      2048
#define NAND_SPARE_SIZE     64
#define NAND_PAGES_PER_BLK  64
#define NAND_OK             0
#define NAND_FAIL           1

// ---------------------------------------------------------- user inputs ---
#define PIN_KEY1            1       /* PA1, menu key 1                            */
#define PIN_KEY2            4       /* PA4, menu key 2                            */
#define PIN_BTN_UP          6       /* PA6, call up   (ADC_IN6 if analogue mode)  */
#define PIN_BTN_DN          3       /* PA3, call down (ADC_IN3 if analogue mode)  */
#define PIN_LED_UP          5       /* PA5                                        */
#define PIN_LED_DN          2       /* PA2                                        */
#define PIN_LED_RW          15      /* PA15, heartbeat                            */
#define PIN_BUZZER          7       /* PA7                                        */

#define KEY_DOWN(k)         ((GPIOA->IDR & (1UL << (k))) == 0)   /* active low     */

// ------------------------------------------------------------- the CAN ----
#define CAN_BAUD_PRESCALER  36      /* 36 MHz / 36 = 1 MHz tq -> 100 kbit/s       */

// ---------------------------------------------------------- Mini-USB ------
//  The Mini-USB connector (USB, 5-pin + shield) is the STM32F103 USB full-speed device port:
//      PA11 = USB_DM  -> pin 44 -> R45 27 R -> USB.2 (D-)
//      PA12 = USB_DP  -> pin 45 -> R48 27 R -> USB.3 (D+), R47 1.5 K pull-up to VDD
//  USB.1 = VBUS = the VUSB rail (also PROGRAM.6), USB.5 = GND.  Both pins are driven by usb.c only
//  when ENABLE_MINI_USB=1 (app.h); the production build leaves them at their reset state (floating
//  input) and never enables the USB peripheral or the shared USB_LP_CAN1_RX0 interrupt.
//  Cross-checked against the schematic: docs\hw\pinout-hardware-vs-firmware.md §2.3 and §4.
#define PIN_USB_DM          11
#define PIN_USB_DP          12

// ------------------------------------------------------- panel timings ----
#define LCD_FILL_MS_PER_MB  300     /* measured on this panel, used for sanity    */

#endif /* BOARD_H */
