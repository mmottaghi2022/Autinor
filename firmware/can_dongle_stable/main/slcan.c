//
//  slcan.c -- SLCAN (LAWICEL) CAN adapter, TWAI (ESP32-S3 CAN controller) + USB-Serial/JTAG.
//
//  The PC side of this repo already speaks SLCAN: tools\can\cansniff.ps1 sends 'C', 'S3', 'O'
//  and parses  t<id3><dlc><data>  lines back. So this firmware turns the dongle into a
//  drop-in replacement for a CANable / USB-CAN adapter and feeds tools\can\can-capture.js.
//
//  Commands implemented (host -> dongle, CR or LF terminated):
//      O            open the bus        -> CR, or BEL on failure
//      C            close the bus       -> CR
//      S0..S8       bit rate: 10k 20k 50k 100k 125k 250k 500k 800k 1M
//      V            version             -> "V1013" + CR
//      F            status flags        -> "F<2 hex>" + CR
//      t/T/r/R      transmit a frame (11-bit / 29-bit, data / remote)
//      Z0, Z1       timestamp off/on    -> CR (accepted, not emitted)
//      M..., m..., N                    accepted and ignored
//      A            pin auto-detect: sweep the safe S3 GPIOs and report which one sees traffic
//
//  Frames (dongle -> host):
//      t<id:3><dlc:1><data:2*dlc> + CR        standard data frame
//      T<id:8><dlc:1><data:2*dlc> + CR        extended data frame
//      r/R ...                                remote frames
//
#include <stdio.h>
#include <stdbool.h>
#include <string.h>

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "freertos/semphr.h"      /* V3.3-dongle FIX: xSemaphoreCreateMutex / Take / Give (s_outLock) */
#include "driver/twai.h"
#include "driver/gpio.h"
#include "driver/uart.h"
#include "driver/usb_serial_jtag.h"
#include "esp_log.h"

#include "dongle_config.h"
#include "slcan.h"
#include "bridge_api.h"
#include "wifi_bridge.h"

static const char *TAG = "slcan";

// ---------------------------------------------------------------------------
// state
// ---------------------------------------------------------------------------

static uint32_t s_bitrate    = DONGLE_CAN_BITRATE;
static int      s_tx_pin     = DONGLE_CAN_TX_GPIO;   /* X command can change these */
static int      s_rx_pin     = DONGLE_CAN_RX_GPIO;
static bool     s_open       = false;
static bool     s_bridge     = false;   /* "B": USB <-> UART0 passthrough */
static uint32_t s_bridgeBaud = DONGLE_BRIDGE_BAUD;  /* "B<rate>" changes it (B9600, B19200...) */
static bool     s_esc        = false;   /* an ESC arrived, waiting for the 'b' */
static bool     s_sawCommand = false;
static bool     s_bannerDone = false;
static uint32_t s_frames     = 0;
static uint32_t s_overrun    = 0;
static uint32_t s_busErrors  = 0;
/* V3.3-dongle FIX: declared HERE because pump_bridge() uses it; it used to be declared ~20 lines
   below its first use ("s_lastUsb undeclared"), so the file as shipped could not compile. */
static TickType_t s_lastUsb  = 0;      /* tick of the last byte that crossed the USB bridge */

static char   s_cmd[64];
static size_t s_cmdLen = 0;

static char   s_out[DONGLE_OUT_BUF];
static size_t s_outLen = 0;

/* When this points at a buffer, out_ch() writes there instead of the USB port: that is how a
   TCP client gets the replies of the SLCAN commands it sends. */
static char  *s_remOut = NULL;
static size_t s_remLen = 0;
static size_t s_remMax = 0;

/* V3.3-dongle FIX: the USB task (slcan_task) and the TCP task (slcan_net_client) BOTH call
   pump_rx(), and both use the output state above. Without serialisation one task can append to
   the TCP buffer after the other has already taken its length: the record in that buffer is sent
   a second time and the record appended behind it is thrown away when s_remLen is reset. That is
   the "same frame twice, then the next one missing, every counter still zero" signature - nothing
   overflows, so no counter can show it. Every producer of output takes this lock; out_ch() and
   out_flush() assume it is held. */
static SemaphoreHandle_t s_outLock = NULL;

/* V3.3-dongle: TEMPORARY diagnostic counters, reported by the 'D' command. They are what proves
   on the wire that one received frame produces exactly one record and one send, and they make any
   future silent drop countable instead of invisible. Remove with 'D' once verified. */
static uint32_t s_diagRxFrame  = 0;   /* twai_receive() successes                        */
static uint32_t s_diagRecord   = 0;   /* emit_frame() calls = SLCAN records formatted     */
static uint32_t s_diagUsbFlush = 0;   /* out_flush() calls that actually wrote to USB     */
static uint32_t s_diagTcpSend  = 0;   /* TCP send() calls that actually carried bytes     */
static uint32_t s_diagDrop     = 0;   /* characters discarded (remote buffer full)        */

static const char HEXD[] = "0123456789ABCDEF";

// ---------------------------------------------------------------------------
// output: buffered, written to USB in one transfer per loop
// ---------------------------------------------------------------------------

static void out_flush(void)
{
    if (s_outLen) {
        usb_serial_jtag_write_bytes((const uint8_t *)s_out, s_outLen, pdMS_TO_TICKS(20));
        s_outLen = 0;
        ++s_diagUsbFlush;
    }
}

static void out_ch(char c)
{
    if (s_remOut) {                       /* a TCP client owns the replies */
        if (s_remLen + 1 < s_remMax) { s_remOut[s_remLen++] = c; s_remOut[s_remLen] = '\0'; }
        else ++s_diagDrop;                /* the silent loss the counters now expose */
        return;
    }
    if (s_outLen >= sizeof(s_out)) out_flush();
    s_out[s_outLen++] = c;
}

static void out_str(const char *s)
{
    while (*s) out_ch(*s++);
}

static void out_hex(uint32_t v, int digits)
{
    for (int i = digits - 1; i >= 0; --i) out_ch(HEXD[(v >> (4 * i)) & 0x0F]);
}

static void out_hex8(uint8_t v) { out_hex(v, 2); }

static void out_bel(void) { out_ch('\r'); out_ch('\a'); }

// ---------------------------------------------------------------------------
// TWAI
// ---------------------------------------------------------------------------

static twai_timing_config_t make_timing(uint32_t bitrate)
{
    /* In C the TWAI_TIMING_CONFIG_* macros expand to brace initialisers, so they only work
       in an initialisation or behind a compound-literal cast - not in a bare `return {}`. */
    switch (bitrate) {
        case 10000:   return (twai_timing_config_t)TWAI_TIMING_CONFIG_10KBITS();
        case 20000:   return (twai_timing_config_t)TWAI_TIMING_CONFIG_20KBITS();
        case 50000:   return (twai_timing_config_t)TWAI_TIMING_CONFIG_50KBITS();
        case 125000:  return (twai_timing_config_t)TWAI_TIMING_CONFIG_125KBITS();
        case 250000:  return (twai_timing_config_t)TWAI_TIMING_CONFIG_250KBITS();
        case 500000:  return (twai_timing_config_t)TWAI_TIMING_CONFIG_500KBITS();
        case 800000:  return (twai_timing_config_t)TWAI_TIMING_CONFIG_800KBITS();
        case 1000000: return (twai_timing_config_t)TWAI_TIMING_CONFIG_1MBITS();
        case 100000:
        default:      return (twai_timing_config_t)TWAI_TIMING_CONFIG_100KBITS();
    }
}

static void bus_close(void)
{
    if (!s_open) return;
    twai_stop();
    twai_driver_uninstall();
    s_open = false;
}

static bool bus_open(void)
{
    bus_close();

    twai_general_config_t g = TWAI_GENERAL_CONFIG_DEFAULT(
        (gpio_num_t)s_tx_pin, (gpio_num_t)s_rx_pin, TWAI_MODE_NORMAL);
    g.rx_queue_len = DONGLE_RX_QUEUE_LEN;
    g.tx_queue_len = DONGLE_TX_QUEUE_LEN;

    twai_timing_config_t t = make_timing(s_bitrate);
    twai_filter_config_t f = TWAI_FILTER_CONFIG_ACCEPT_ALL();

    if (twai_driver_install(&g, &t, &f) != ESP_OK) {
        ESP_LOGE(TAG, "twai_driver_install failed (tx=%d rx=%d)",
                 DONGLE_CAN_TX_GPIO, DONGLE_CAN_RX_GPIO);
        return false;
    }
    if (twai_start() != ESP_OK) {
        ESP_LOGE(TAG, "twai_start failed");
        twai_driver_uninstall();
        return false;
    }
    s_open = true;
    ESP_LOGI(TAG, "bus open, %lu bit/s, tx=%d rx=%d", (unsigned long)s_bitrate,
             s_tx_pin, s_rx_pin);
    return true;
}

static void emit_frame(const twai_message_t *m)
{
    const bool ext = (m->extd != 0);
    const bool rtr = (m->rtr != 0);

    out_ch(rtr ? (ext ? 'R' : 'r') : (ext ? 'T' : 't'));
    out_hex(m->identifier, ext ? 8 : 3);

    uint8_t dlc = m->data_length_code;
    if (dlc > 8) dlc = 8;
    out_ch((char)('0' + dlc));

    if (!rtr) {
        for (uint8_t i = 0; i < dlc; ++i) out_hex8(m->data[i]);
    }
    out_ch('\r');
    ++s_diagRecord;
}

static void pump_rx(void)
{
    if (!s_open) return;

    twai_status_info_t st;
    if (twai_get_status_info(&st) == ESP_OK) {
        if (st.bus_error_count > s_busErrors) s_busErrors = st.bus_error_count;
        if (st.msgs_to_rx >= DONGLE_RX_QUEUE_LEN) ++s_overrun;
        if (st.state == TWAI_STATE_BUS_OFF) {
            ESP_LOGW(TAG, "bus off - restarting");
            twai_initiate_recovery();
        }
    }

    twai_message_t msg;
    for (int i = 0; i < 32; ++i) {
        if (twai_receive(&msg, 0) != ESP_OK) break;
        ++s_diagRxFrame;
        emit_frame(&msg);
        ++s_frames;
        if (s_outLen > sizeof(s_out) - 32) out_flush();
    }
}


// ---------------------------------------------------------------------------
// SLCAN command parsing
// ---------------------------------------------------------------------------

static int8_t hex_nibble(char c)
{
    if (c >= '0' && c <= '9') return (int8_t)(c - '0');
    if (c >= 'A' && c <= 'F') return (int8_t)(c - 'A' + 10);
    if (c >= 'a' && c <= 'f') return (int8_t)(c - 'a' + 10);
    return -1;
}

static bool parse_hex(const char *s, uint8_t n, uint32_t *out)
{
    uint32_t v = 0;
    for (uint8_t i = 0; i < n; ++i) {
        int8_t d = hex_nibble(s[i]);
        if (d < 0) return false;
        v = (v << 4) | (uint32_t)d;
    }
    *out = v;
    return true;
}

static void transmit_from_command(char kind)
{
    if (!s_open) { out_bel(); return; }

    const bool ext = (kind == 'T' || kind == 'R');
    const bool rtr = (kind == 'r' || kind == 'R');
    const uint8_t id_len = ext ? 8 : 3;
    const uint8_t need   = 1 + id_len + 1;      /* kind + id + dlc */

    if (s_cmdLen < need) { out_bel(); return; }

    uint32_t id = 0;
    if (!parse_hex(s_cmd + 1, id_len, &id)) { out_bel(); return; }

    int8_t dlc = hex_nibble(s_cmd[1 + id_len]);
    if (dlc < 0 || dlc > 8) { out_bel(); return; }

    twai_message_t msg = { 0 };
    msg.identifier       = id;
    msg.extd             = ext ? 1 : 0;
    msg.rtr              = rtr ? 1 : 0;
    msg.data_length_code = (uint8_t)dlc;

    if (!rtr) {
        if (s_cmdLen < (size_t)(need + 2 * dlc)) { out_bel(); return; }
        for (uint8_t i = 0; i < (uint8_t)dlc; ++i) {
            uint32_t b = 0;
            if (!parse_hex(s_cmd + need + 2 * i, 2, &b)) { out_bel(); return; }
            msg.data[i] = (uint8_t)b;
        }
    }

    if (twai_transmit(&msg, pdMS_TO_TICKS(20)) == ESP_OK) out_ch('\r');
    else out_bel();
}

// ---------------------------------------------------------------------------
// "A" - pin auto-detect
//
// The dongle hardware is custom, so when the transceiver pins are not known this sweeps every
// safe ESP32-S3 GPIO as the TWAI RX input in LISTEN ONLY mode (it never transmits, so it
// cannot disturb a live bus) and reports the pins that actually see frames.
// ---------------------------------------------------------------------------

// Safe ESP32-S3 GPIOs to try as the transceiver RX input: strapping pins (0, 3, 45, 46),
// the SPI flash (26..32) and the native USB pins (19, 20) are excluded.
static const int SCAN_PINS[] = {
    1, 2, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14,
    15, 16, 17, 18, 21, 38, 39, 40, 41, 42, 47, 48
};
#define SCAN_PIN_COUNT ((int)(sizeof(SCAN_PINS) / sizeof(SCAN_PINS[0])))

static uint32_t scan_pin_count(int pin, uint32_t bitrate, uint32_t ms)
{
    twai_general_config_t g = TWAI_GENERAL_CONFIG_DEFAULT(
        GPIO_NUM_NC, (gpio_num_t)pin, TWAI_MODE_LISTEN_ONLY);
    g.rx_queue_len = 8;
    g.tx_queue_len = 1;

    twai_timing_config_t t = make_timing(bitrate);
    twai_filter_config_t f = TWAI_FILTER_CONFIG_ACCEPT_ALL();

    if (twai_driver_install(&g, &t, &f) != ESP_OK) return 0;
    if (twai_start() != ESP_OK) {
        twai_driver_uninstall();
        return 0;
    }

    uint32_t count = 0;
    twai_message_t msg;
    TickType_t deadline = xTaskGetTickCount() + pdMS_TO_TICKS(ms);
    while (xTaskGetTickCount() < deadline) {
        if (twai_receive(&msg, pdMS_TO_TICKS(10)) == ESP_OK) ++count;
    }

    twai_stop();
    twai_driver_uninstall();
    return count;
}

static void scan_pins(void)
{
    char line[80];

    if (s_open) { out_bel(); return; }

    snprintf(line, sizeof(line), "# pin scan: %lu bit/s, 200 ms per pin\r\n",
             (unsigned long)s_bitrate);
    out_str(line);
    out_flush();

    int best_pin = -1;
    uint32_t best_count = 0;

    for (int i = 0; i < SCAN_PIN_COUNT; ++i) {
        const int pin = SCAN_PINS[i];
        uint32_t n = scan_pin_count(pin, s_bitrate, 200);
        if (n) {
            snprintf(line, sizeof(line), "#   GPIO%d: %lu frames\r\n", pin, (unsigned long)n);
            out_str(line);
            out_flush();
            if (n > best_count) { best_count = n; best_pin = pin; }
        }
        vTaskDelay(pdMS_TO_TICKS(10));
    }

    if (best_pin < 0) {
        out_str("# pin scan: no traffic on any pin (bus idle, wrong bit rate, transceiver off)\r\n");
    } else {
        snprintf(line, sizeof(line), "# pin scan: RX looks like GPIO%d (%lu frames)\r\n",
                 best_pin, (unsigned long)best_count);
        out_str(line);
    }
    out_flush();
}

// ---------------------------------------------------------------------------
// serial bridge ("B"): USB <-> UART0, transparent
//
// The dongle's own serial pair (module pads 36/37 = GPIO44/GPIO43) is wired to the iCAN's
// RS232 side, so the controller can be reached through the very same COM port that carries
// SLCAN. While the bridge is up nothing SLCAN-shaped is written, and CAN frames are not
// pumped, so the byte stream stays exactly what the host sends and what the iCAN answers.
// Leave it with ESC 'b'.
// ---------------------------------------------------------------------------

static bool bridge_open(void)
{
    uart_config_t cfg = {
        .baud_rate  = s_bridgeBaud,
        .data_bits  = UART_DATA_8_BITS,
        .parity     = UART_PARITY_DISABLE,
        .stop_bits  = UART_STOP_BITS_1,
        .flow_ctrl  = UART_HW_FLOWCTRL_DISABLE,
        .source_clk = UART_SCLK_DEFAULT,
    };

    if (uart_is_driver_installed((uart_port_t)DONGLE_BRIDGE_UART)) {
        uart_driver_delete((uart_port_t)DONGLE_BRIDGE_UART);
    }
    /* order matters: configure the pins and the frame format BEFORE installing the driver.
       Installed the other way round the driver keeps its defaults (RX = GPIO44, 115200) and
       the bridge silently talks to the wrong pin - which is what a loopback test exposed. */
    if (uart_param_config((uart_port_t)DONGLE_BRIDGE_UART, &cfg) != ESP_OK) return false;
    if (uart_set_pin((uart_port_t)DONGLE_BRIDGE_UART,
                     DONGLE_BRIDGE_TX_GPIO, DONGLE_BRIDGE_RX_GPIO,
                     UART_PIN_NO_CHANGE, UART_PIN_NO_CHANGE) != ESP_OK) return false;
    if (uart_driver_install((uart_port_t)DONGLE_BRIDGE_UART, 1024, 1024, 0, NULL, 0) != ESP_OK) {
        return false;
    }
    /* whatever the ROM/bootloader left in the ring is not ours */
    uart_flush_input((uart_port_t)DONGLE_BRIDGE_UART);
    return true;
}

static void bridge_close(void)
{
    uart_wait_tx_done((uart_port_t)DONGLE_BRIDGE_UART, pdMS_TO_TICKS(200));
    uart_driver_delete((uart_port_t)DONGLE_BRIDGE_UART);
}

static void pump_bridge(void)
{
    uint8_t buf[128];

    /* host -> iCAN  (a small timeout: a 0-tick read can miss the bytes that just arrived) */
    int n = usb_serial_jtag_read_bytes(buf, sizeof(buf), pdMS_TO_TICKS(5));
    if (n > 0) s_lastUsb = xTaskGetTickCount();
    if (n > 0) {
        uint8_t fwd[160];
        int m = 0;
        for (int i = 0; i < n; ++i) {
            const uint8_t c = buf[i];
            if (s_esc) {
                s_esc = false;
                if (c == 'b' || c == 'B') {          /* leave the bridge */
                    if (m) uart_write_bytes((uart_port_t)DONGLE_BRIDGE_UART, (const char *)fwd, m);
                    m = 0;
                    bridge_close();
                    s_bridge = false;
                    dongle_bridge_release(DONGLE_OWNER_USB);
                    out_str("\r\n# bridge closed - SLCAN again\r\n");
                    out_flush();
                    return;
                }
                fwd[m++] = 0x1B;                     /* a lone ESC is data: forward it */
                fwd[m++] = c;
            } else if (c == 0x1B) {
                s_esc = true;
            } else {
                fwd[m++] = c;
            }
            if (m >= (int)sizeof(fwd) - 2) {
                uart_write_bytes((uart_port_t)DONGLE_BRIDGE_UART, (const char *)fwd, m);
                m = 0;
            }
        }
        if (m) uart_write_bytes((uart_port_t)DONGLE_BRIDGE_UART, (const char *)fwd, m);
    }

    /* iCAN -> host  (block briefly so a byte that arrives mid-loop is not missed) */
    int r = uart_read_bytes((uart_port_t)DONGLE_BRIDGE_UART, buf, sizeof(buf), pdMS_TO_TICKS(10));
    if (r > 0) {
        usb_serial_jtag_write_bytes(buf, r, pdMS_TO_TICKS(20));
    }
}

// ---------------------------------------------------------------------------
// bridge API for the other transports (see bridge_api.h)
// ---------------------------------------------------------------------------

static dongle_owner_t s_owner = DONGLE_OWNER_NONE;
/* s_lastUsb is declared with the other state at the top of the file (pump_bridge uses it). */

uint32_t dongle_bridge_idle_ms(void)
{
    if (s_lastUsb == 0) return 0xFFFFFFFFu;
    return (uint32_t)((xTaskGetTickCount() - s_lastUsb) * portTICK_PERIOD_MS);
}

bool     dongle_bridge_open(void)              { return bridge_open(); }
void     dongle_bridge_close(void)             { bridge_close(); }
bool     dongle_bridge_is_open(void)           { return uart_is_driver_installed((uart_port_t)DONGLE_BRIDGE_UART); }
int      dongle_bridge_read(uint8_t *b, int n) { return uart_read_bytes((uart_port_t)DONGLE_BRIDGE_UART, b, n, 0); }
int      dongle_bridge_write(const uint8_t *b, int n)
{
    return uart_write_bytes((uart_port_t)DONGLE_BRIDGE_UART, (const char *)b, n);
}
dongle_owner_t dongle_bridge_owner(void)       { return s_owner; }

bool dongle_bridge_take(dongle_owner_t who)
{
    if (s_owner != DONGLE_OWNER_NONE && s_owner != who) return false;
    s_owner = who;
    return true;
}

void dongle_bridge_release(dongle_owner_t who)
{
    if (s_owner == who) s_owner = DONGLE_OWNER_NONE;
}

// ---------------------------------------------------------------------------
// command dispatch
// ---------------------------------------------------------------------------

static void handle_command(void)
{
    if (s_cmdLen == 0) return;
    s_sawCommand = true;

    switch (s_cmd[0]) {
        case 'O':
            if (bus_open()) out_ch('\r');
            else out_bel();
            break;

        case 'C':
            bus_close();
            out_ch('\r');
            break;

        case 'S': {
            if (s_cmdLen < 2) { out_bel(); break; }
            static const uint32_t RATES[9] = { 10000, 20000, 50000, 100000, 125000,
                                               250000, 500000, 800000, 1000000 };
            int8_t n = hex_nibble(s_cmd[1]);
            if (n < 0 || n > 8) { out_bel(); break; }
            s_bitrate = RATES[n];
            if (s_open) bus_open();
            out_ch('\r');
            break;
        }

        case 'V':
            out_ch('V');
            out_str(DONGLE_FW_VERSION);
            out_ch('\r');
            break;

        case 'F': {
            uint8_t flags = 0;
            if (s_overrun)   flags |= 0x01;
            if (s_busErrors) flags |= 0x02;
            out_ch('F');
            out_hex8(flags);
            out_ch('\r');
            break;
        }

        /* P - TWAI link diagnostics (not part of SLCAN):
           P <state> <TEC> <REC> <arb_lost> <bus_err> <tx_failed> <rx_missed> <rx_overrun>
           state 0 running, 1 bus-off, 2 recovering, 3 stopped.  All fields hex. */
        case 'P': {
            char line[80];
            twai_status_info_t st;
            if (!s_open || twai_get_status_info(&st) != ESP_OK) { out_bel(); break; }
            const int state = (st.state == TWAI_STATE_RUNNING)    ? 0 :
                              (st.state == TWAI_STATE_BUS_OFF)    ? 1 :
                              (st.state == TWAI_STATE_RECOVERING) ? 2 : 3;
            snprintf(line, sizeof(line), "P%d%02X%02X%02X%02X%04X%04X%04X\r",
                     state,
                     (unsigned)st.tx_error_counter,
                     (unsigned)st.rx_error_counter,
                     (unsigned)st.arb_lost_count,
                     (unsigned)st.bus_error_count,
                     (unsigned)st.tx_failed_count,
                     (unsigned)st.rx_missed_count,
                     (unsigned)st.rx_overrun_count);
            out_str(line);
            break;
        }

        case 'Z':
            out_ch('\r');
            break;

        case 'M':
        case 'm':
        case 'N':
            out_ch('\r');
            break;

        case 'A':
            scan_pins();
            break;

        /* G - GPIO sense: which pins are externally driven?
           Each candidate pin is read with an internal pull-down (a driven-high output stays
           1) and then with a pull-up (a driven-low output stays 0). A CAN transceiver's RXD
           idles recessive = high, so it shows up as pd=1. Pins with nothing attached read
           pd=0 pu=1. This finds the transceiver wiring without a schematic. */
        case 'G': {
            char line[80];
            int found = 0;
            if (s_open) { out_bel(); break; }
            out_str("# gpio sense: pulled-down level / pulled-up level\r\n");
            out_flush();
            for (int i = 0; i < SCAN_PIN_COUNT; ++i) {
                const int pin = SCAN_PINS[i];
                gpio_config_t cfg = {};
                cfg.pin_bit_mask = (1ULL << pin);
                cfg.mode = GPIO_MODE_INPUT;
                cfg.pull_up_en = GPIO_PULLUP_DISABLE;
                cfg.pull_down_en = GPIO_PULLDOWN_ENABLE;
                cfg.intr_type = GPIO_INTR_DISABLE;
                gpio_config(&cfg);
                vTaskDelay(pdMS_TO_TICKS(3));
                const int pd = gpio_get_level((gpio_num_t)pin);

                cfg.pull_up_en = GPIO_PULLUP_ENABLE;
                cfg.pull_down_en = GPIO_PULLDOWN_DISABLE;
                gpio_config(&cfg);
                vTaskDelay(pdMS_TO_TICKS(3));
                const int pu = gpio_get_level((gpio_num_t)pin);

                if (pd != 0 || pu != 1) {
                    snprintf(line, sizeof(line), "#   GPIO%d pd=%d pu=%d\r\n", pin, pd, pu);
                    out_str(line);
                    out_flush();
                    ++found;
                }
                cfg.pin_bit_mask = (1ULL << pin);
                cfg.mode = GPIO_MODE_DISABLE;
                cfg.pull_up_en = GPIO_PULLUP_DISABLE;
                cfg.pull_down_en = GPIO_PULLDOWN_DISABLE;
                gpio_config(&cfg);
            }
            if (!found) {
                out_str("#   nothing driven: no external output on any scanned pin\r\n");
            }
            out_str("# gpio sense done\r\n");
            break;
        }

        /* Q<tx:2hex><rx:2hex> - electrical pair test through the transceiver.
           TXD is driven high (recessive) and then low (dominant) while RXD is sampled.
           A TJA1042/TJA1051 mirrors the bus on RXD, so a genuine TXD/RXD pair answers
           "Q10"; anything else answers "Q11" (or Q00/Q01 if the pin is held). */
        case 'Q': {
            char line[24];
            uint32_t tx = 0, rx = 0;
            if (s_open) { out_bel(); break; }
            if (s_cmdLen < 5) { out_bel(); break; }
            if (!parse_hex(s_cmd + 1, 2, &tx) || !parse_hex(s_cmd + 3, 2, &rx)) { out_bel(); break; }
            if (tx > 48 || rx > 48 || tx == rx) { out_bel(); break; }

            gpio_config_t o = {};
            o.pin_bit_mask = (1ULL << tx);
            o.mode = GPIO_MODE_OUTPUT;
            o.pull_up_en = GPIO_PULLUP_DISABLE;
            o.pull_down_en = GPIO_PULLDOWN_DISABLE;
            o.intr_type = GPIO_INTR_DISABLE;
            gpio_config(&o);

            gpio_config_t i = {};
            i.pin_bit_mask = (1ULL << rx);
            i.mode = GPIO_MODE_INPUT;
            i.pull_up_en = GPIO_PULLUP_DISABLE;
            i.pull_down_en = GPIO_PULLDOWN_DISABLE;
            i.intr_type = GPIO_INTR_DISABLE;
            gpio_config(&i);

            gpio_set_level((gpio_num_t)tx, 1);
            vTaskDelay(pdMS_TO_TICKS(2));
            const int hi = gpio_get_level((gpio_num_t)rx);

            gpio_set_level((gpio_num_t)tx, 0);
            vTaskDelay(pdMS_TO_TICKS(2));
            const int lo = gpio_get_level((gpio_num_t)rx);

            gpio_set_level((gpio_num_t)tx, 1);
            vTaskDelay(pdMS_TO_TICKS(1));

            o.mode = GPIO_MODE_DISABLE;
            i.mode = GPIO_MODE_DISABLE;
            gpio_config(&o);
            gpio_config(&i);

            snprintf(line, sizeof(line), "Q%d%d\r", hi, lo);
            out_str(line);
            break;
        }

        /* X<tx:2hex><rx:2hex> - set the TWAI pins at run time (hardware bring-up aid) */
        case 'X': {
            uint32_t tx = 0, rx = 0;
            if (s_cmdLen < 5) { out_bel(); break; }
            if (!parse_hex(s_cmd + 1, 2, &tx) || !parse_hex(s_cmd + 3, 2, &rx)) { out_bel(); break; }
            if (tx > 48 || rx > 48) { out_bel(); break; }
            bus_close();
            s_tx_pin = (int)tx;
            s_rx_pin = (int)rx;
            out_ch('\r');
            break;
        }

        /* (loopback self-test removed: uart_set_loopback() is not available in this IDF tree.
           Use a physical jumper between the dongle's TX and RX and "B9600" instead.) */

        /* W - WiFi transport: W? status | WS<hex ssid> | WP<hex pass> | WC connect | W0 off */
        case 'W': {
            char reply[192];
            wifi_bridge_command(s_cmd, (int)s_cmdLen, reply, sizeof(reply));
            out_str(reply);
            break;
        }

        /* B - transparent serial bridge on the dongle's own UART (module pads 36/37).
           SLCAN traffic stops; ESC 'b' brings it back. */
        case 'B':
            if (s_bridge) { out_ch('\r'); break; }
            /* B alone keeps the stored rate; B9600 / B19200 / B115200 set it for this session */
            if (s_cmdLen > 1) {
                uint32_t baud = 0;
                bool digits = true;
                for (int i = 1; i < s_cmdLen; ++i) {
                    if (s_cmd[i] < '0' || s_cmd[i] > '9') { digits = false; break; }
                    baud = baud * 10 + (uint32_t)(s_cmd[i] - '0');
                }
                if (digits && baud >= 1200 && baud <= 1000000) s_bridgeBaud = baud;
                else { out_bel(); break; }
            }
            if (!dongle_bridge_take(DONGLE_OWNER_USB)) { out_bel(); break; }
            if (!bridge_open()) { dongle_bridge_release(DONGLE_OWNER_USB); out_bel(); break; }
            bus_close();
            s_bridge = true;
            s_esc = false;
            {
                char line[96];
                snprintf(line, sizeof(line),
                         "# bridge open %d 8N1 on GPIO%d/%d - ESC b to leave\r\n",
                         (int)s_bridgeBaud, DONGLE_BRIDGE_TX_GPIO, DONGLE_BRIDGE_RX_GPIO);
                out_str(line);
            }
            break;

        case 't':
        case 'T':
        case 'r':
        case 'R':
            transmit_from_command(s_cmd[0]);
            break;

        /* D - TEMPORARY diagnostic counters (V3.3 dongle review):
           D<twaiFrames>,<records>,<usbFlushes>,<tcpSends>,<drops>[CR]
           records == twaiFrames proves one record per received frame; usbFlushes/tcpSends show
           which transport carried them; drops must stay 0. */
        case 'D': {
            char line[96];
            snprintf(line, sizeof(line), "D%lu,%lu,%lu,%lu,%lu\r",
                     (unsigned long)s_diagRxFrame, (unsigned long)s_diagRecord,
                     (unsigned long)s_diagUsbFlush, (unsigned long)s_diagTcpSend,
                     (unsigned long)s_diagDrop);
            out_str(line);
            break;
        }

        default:
            out_bel();
            break;
    }
}

static void pump_commands(void)
{
    uint8_t buf[DONGLE_IN_BUF];
    int n = usb_serial_jtag_read_bytes(buf, sizeof(buf), pdMS_TO_TICKS(10));
    if (n <= 0) return;

    for (int i = 0; i < n; ++i) {
        char c = (char)buf[i];
        if (c == '\r' || c == '\n') {
            s_cmd[s_cmdLen] = '\0';
            handle_command();
            s_cmdLen = 0;
            continue;
        }
        if (s_cmdLen < sizeof(s_cmd) - 1) s_cmd[s_cmdLen++] = c;
        else s_cmdLen = 0;
    }
}

// ---------------------------------------------------------------------------
// banner: only when the host is not driving the port, so it never pollutes a capture
// ---------------------------------------------------------------------------

static void maybe_banner(void)
{
    if (s_bannerDone || s_sawCommand) return;
    if (xTaskGetTickCount() < pdMS_TO_TICKS(1500)) return;
    s_bannerDone = true;

    char line[96];
    out_str("\r\niCAN USB-CAN dongle (SLCAN) v" DONGLE_FW_VERSION "\r\n");

    snprintf(line, sizeof(line), "twai tx=GPIO%d rx=GPIO%d  %lu bit/s\r\n",
             s_tx_pin, s_rx_pin, (unsigned long)s_bitrate);
    out_str(line);
    out_str("commands: O open, C close, S3=100k, V version, A pin scan\r\n");
    out_flush();
}

// ---------------------------------------------------------------------------
// task
// ---------------------------------------------------------------------------

/* V3.5-dongle FIX: exactly ONE task may consume the CAN receive stream.
 *
 * pump_rx() was called from the USB task below AND from the TCP client task. Whichever grabbed
 * s_outLock first took the frame, and the USB task loops with no delay, so it won almost every time:
 * frames were appended to the USB console and the network client saw a short burst and then nothing.
 * Measured 2026-12-02 15:47 on the bench: 15 frames right after connecting, then zero for 12 s while
 * the iCan controller kept transmitting 0x0E0 about once a second - and with only that controller on
 * the pair. While a network client is attached it owns the receive stream; the USB path keeps it when
 * nobody is connected, which is what a serial terminal expects. */
static volatile int s_netClient = -1;

static void slcan_task(void *arg)
{
    (void)arg;

    ESP_LOGI(TAG, "SLCAN task up (tx=%d rx=%d %lu bit/s)", DONGLE_CAN_TX_GPIO,
             DONGLE_CAN_RX_GPIO, (unsigned long)s_bitrate);

    for (;;) {
        if (s_bridge) {
            pump_bridge();
        } else if (xSemaphoreTake(s_outLock, portMAX_DELAY) == pdTRUE) {
            pump_commands();
            /* V3.5-dongle FIX: while a TCP client is attached IT owns the receive stream (see s_netClient). */
            if (s_netClient < 0) pump_rx();
            maybe_banner();
            out_flush();
            xSemaphoreGive(s_outLock);
        }
        vTaskDelay(1);                     /* was a bare spin: it starved every other task and the lock */
    }
}

// ---------------------------------------------------------------------------
// SLCAN over WiFi: TCP 8090 speaks the same commands as the USB port, so the CAN tab works
// without the cable. Replies are captured through s_remOut (see out_ch).
// ---------------------------------------------------------------------------
#include <string.h>
#include "lwip/sockets.h"

#define SLCAN_NET_PORT 8090

static char s_netOut[1536];

static void slcan_net_client(int cl)
{
    char    line[64];
    int     lineLen = 0;
    uint8_t buf[128];

    s_netClient = cl;                      /* this client owns the receive stream from now on */

    for (;;) {
        fd_set rd;
        FD_ZERO(&rd);
        FD_SET(cl, &rd);
        struct timeval tv = { .tv_sec = 0, .tv_usec = 20000 };
        int r = select(cl + 1, &rd, NULL, NULL, &tv);

        if (r > 0 && FD_ISSET(cl, &rd)) {
            int n = recv(cl, (char *)buf, sizeof(buf), 0);
            if (n <= 0) break;                       /* client closed */
            for (int i = 0; i < n; ++i) {
                char c = (char)buf[i];
                if (c == '\r' || c == '\n') {
                    if (lineLen > 0) {
                        size_t outLen = 0;
                        memcpy(s_cmd, line, (size_t)lineLen);
                        s_cmd[lineLen] = '\0';
                        s_cmdLen = (size_t)lineLen;
                        if (xSemaphoreTake(s_outLock, portMAX_DELAY) == pdTRUE) {
                            s_remOut = s_netOut; s_remLen = 0;
                            s_remMax = sizeof(s_netOut); s_netOut[0] = '\0';
                            handle_command();
                            outLen = s_remLen;
                            s_remOut = NULL;
                            s_cmdLen = 0;
                            xSemaphoreGive(s_outLock);
                        }
                        if (outLen) { send(cl, s_netOut, outLen, 0); ++s_diagTcpSend; }
                        lineLen = 0;
                    }
                } else if (lineLen < (int)sizeof(line) - 1) {
                    line[lineLen++] = c;
                }
            }
        }

        if (s_open) {                                /* stream what the bus delivered */
            size_t outLen = 0;
            if (xSemaphoreTake(s_outLock, portMAX_DELAY) == pdTRUE) {
                s_remOut = s_netOut; s_remLen = 0; s_remMax = sizeof(s_netOut); s_netOut[0] = '\0';
                pump_rx();
                outLen = s_remLen;
                s_remOut = NULL;
                xSemaphoreGive(s_outLock);
            }
            if (outLen) { send(cl, s_netOut, outLen, 0); ++s_diagTcpSend; }
        }
    }

    s_netClient = -1;                      /* client gone: the USB path takes the receive stream back */
}

static void slcan_net_task(void *arg)
{
    (void)arg;
    int srv = socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0) { vTaskDelete(NULL); return; }

    int yes = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family      = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_ANY);
    a.sin_port        = htons(SLCAN_NET_PORT);
    if (bind(srv, (struct sockaddr *)&a, sizeof(a)) < 0 || listen(srv, 1) < 0) {
        close(srv);
        vTaskDelete(NULL);
        return;
    }

    for (;;) {
        struct sockaddr_in peer;
        socklen_t pl = sizeof(peer);
        int cl = accept(srv, (struct sockaddr *)&peer, &pl);
        if (cl < 0) { vTaskDelay(pdMS_TO_TICKS(200)); continue; }
        slcan_net_client(cl);
        close(cl);
    }
}

void slcan_start(void)
{
    /* V3.3-dongle FIX: the output lock must exist before either task can produce output. If it
       cannot be created NOTHING is started: two unsynchronised producers are worse than a silent
       dongle, because they corrupt the byte stream without any counter showing it. */
    s_outLock = xSemaphoreCreateMutex();
    if (s_outLock == NULL) {
        ESP_LOGE(TAG, "output mutex allocation failed - SLCAN tasks NOT started");
        return;
    }

    xTaskCreate(slcan_task, "slcan", DONGLE_TASK_STACK, NULL, DONGLE_TASK_PRIO, NULL);
    // WiFi transport: loads stored credentials and, if there are any, joins the network and
    // serves the same byte stream on TCP 8089 (see wifi_bridge.h)
    wifi_bridge_init();
    // SLCAN over TCP 8090 (CAN tab without the USB cable); harmless if WiFi is not up yet
    xTaskCreate(slcan_net_task, "slcan_net", 4096, NULL, 5, NULL);
}


