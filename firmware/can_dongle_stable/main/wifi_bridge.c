//
//  wifi_bridge.c -- WiFi transport: joined as a station, TCP server on WIFI_PORT that carries
//  the iCAN byte stream exactly like the USB bridge does. See wifi_bridge.h for the protocol.
//
#include <string.h>
#include <stdio.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "esp_wifi.h"
#include "esp_event.h"
#include "esp_netif.h"
#include "nvs.h"
#include "nvs_flash.h"
#include "esp_log.h"

#include "wifi_bridge.h"
#include "bridge_api.h"

#define WIFI_PORT      8089
#define NVS_NS         "dongle"
#define MAX_SSID       32
#define MAX_PASS       64

static const char *TAG = "wifi";

static char     s_ssid[MAX_SSID + 1];
static char     s_pass[MAX_PASS + 1];
static bool     s_started = false;
static volatile bool s_haveIp = false;
static char     s_ip[20] = "-";
static int      s_reason = 0;      /* last disconnect reason from the driver */

// --------------------------------------------------------------------------- NVS

static void load_creds(void)
{
    nvs_handle_t h;
    if (nvs_open(NVS_NS, NVS_READONLY, &h) != ESP_OK) return;
    size_t n = sizeof(s_ssid);
    if (nvs_get_str(h, "ssid", s_ssid, &n) != ESP_OK) s_ssid[0] = '\0';
    n = sizeof(s_pass);
    if (nvs_get_str(h, "pass", s_pass, &n) != ESP_OK) s_pass[0] = '\0';
    nvs_close(h);
}

static void save_creds(void)
{
    nvs_handle_t h;
    if (nvs_open(NVS_NS, NVS_READWRITE, &h) != ESP_OK) return;
    nvs_set_str(h, "ssid", s_ssid);
    nvs_set_str(h, "pass", s_pass);
    nvs_commit(h);
    nvs_close(h);
}

// --------------------------------------------------------------------------- events

static void on_wifi_event(void *arg, esp_event_base_t base, int32_t id, void *data)
{
    (void)arg; (void)base; (void)data;
    if (id == WIFI_EVENT_STA_START) {
        esp_wifi_connect();
    } else if (id == WIFI_EVENT_STA_DISCONNECTED) {
        s_reason = (int)((wifi_event_sta_disconnected_t *)data)->reason;
        s_haveIp = false;
        strcpy(s_ip, "-");
        vTaskDelay(pdMS_TO_TICKS(500));
        esp_wifi_connect();
    }
}

static void on_ip_event(void *arg, esp_event_base_t base, int32_t id, void *data)
{
    (void)arg; (void)base;
    if (id == IP_EVENT_STA_GOT_IP) {
        const ip_event_got_ip_t *e = (const ip_event_got_ip_t *)data;
        snprintf(s_ip, sizeof(s_ip), IPSTR, IP2STR(&e->ip_info.ip));
        s_haveIp = true;
        ESP_LOGI(TAG, "got ip %s", s_ip);
    }
}

// --------------------------------------------------------------------------- station

static bool wifi_up(void)
{
    if (s_started) return true;
    if (s_ssid[0] == '\0') return false;

    wifi_init_config_t ic = WIFI_INIT_CONFIG_DEFAULT();
    if (esp_wifi_init(&ic) != ESP_OK) return false;
    /* allow channels 12-13: with the default country the driver refuses to scan them, and an
       AP on those channels then simply looks absent ("connecting" forever) */
    esp_wifi_set_country_code("FR", true);
    esp_event_handler_instance_register(WIFI_EVENT, ESP_EVENT_ANY_ID, on_wifi_event, NULL, NULL);
    esp_event_handler_instance_register(IP_EVENT, IP_EVENT_STA_GOT_IP, on_ip_event, NULL, NULL);

    wifi_config_t wc;
    memset(&wc, 0, sizeof(wc));
    memcpy(wc.sta.ssid, s_ssid, strnlen(s_ssid, MAX_SSID));
    memcpy(wc.sta.password, s_pass, strnlen(s_pass, MAX_PASS));
    wc.sta.threshold.authmode = s_pass[0] ? WIFI_AUTH_WPA2_PSK : WIFI_AUTH_OPEN;

    if (esp_wifi_set_mode(WIFI_MODE_STA) != ESP_OK) return false;
    if (esp_wifi_set_config(WIFI_IF_STA, &wc) != ESP_OK) return false;
    if (esp_wifi_start() != ESP_OK) return false;

    s_started = true;
    ESP_LOGI(TAG, "station up, ssid '%s'", s_ssid);
    return true;
}

static void wifi_down(void)
{
    if (!s_started) return;
    esp_wifi_disconnect();
    esp_wifi_stop();
    esp_wifi_deinit();
    s_started = false;
    s_haveIp = false;
    strcpy(s_ip, "-");
}

// --------------------------------------------------------------------------- data path

static void serve_client(int cl)
{
    if (!dongle_bridge_take(DONGLE_OWNER_NET)) {
        /* The USB side may be a STALE bridge: the cable was yanked, or the host pressed
           "Connect via dongle" once and never sent ESC b. If nothing crossed it for 5 s the
           session is dead, so take the UART over instead of refusing the network client -
           that deadlock is what made every WiFi read fail with "connection aborted". */
        if (dongle_bridge_idle_ms() > 5000) {
            dongle_bridge_release(DONGLE_OWNER_USB);
            (void)dongle_bridge_take(DONGLE_OWNER_NET);
        }
    }
    if (dongle_bridge_owner() != DONGLE_OWNER_NET) {
        const char *why = "# closed: take (the USB bridge owns the UART)\r\n";
        send(cl, why, strlen(why), 0);
        return;
    }
    if (!dongle_bridge_is_open() && !dongle_bridge_open()) {
        const char *why = "# closed: open (UART driver could not start)\r\n";
        send(cl, why, strlen(why), 0);
        dongle_bridge_release(DONGLE_OWNER_NET);
        return;
    }
    /* a silent or stuck client must never wedge the single client slot again */
    {
        struct timeval rto = { .tv_sec = 30, .tv_usec = 0 };
        setsockopt(cl, SOL_SOCKET, SO_RCVTIMEO, &rto, sizeof(rto));
        setsockopt(cl, SOL_SOCKET, SO_SNDTIMEO, &rto, sizeof(rto));
    }
    ESP_LOGI(TAG, "client connected");

    uint8_t buf[256];
    for (;;) {
        fd_set rd;
        FD_ZERO(&rd);
        FD_SET(cl, &rd);
        struct timeval tv = { .tv_sec = 0, .tv_usec = 50000 };
        int r = select(cl + 1, &rd, NULL, NULL, &tv);
        if (r > 0 && FD_ISSET(cl, &rd)) {
            int n = recv(cl, buf, sizeof(buf), 0);
            if (n <= 0) break;                       /* client closed */
            dongle_bridge_write(buf, n);
        }
        int m = dongle_bridge_read(buf, sizeof(buf));
        if (m > 0) {
            if (send(cl, buf, m, 0) <= 0) break;
        }
    }

    dongle_bridge_close();               /* leave a clean UART driver for the next session */
    dongle_bridge_release(DONGLE_OWNER_NET);
    ESP_LOGI(TAG, "client gone");
}

static void net_task(void *arg)
{
    (void)arg;
    int srv = -1;

    for (;;) {
        if (!s_haveIp) {
            /* Keep the listener open. Closing it on every transient WiFi event (roam,
               power-save, PMF re-key clears s_haveIp) dropped the connected client and made
               the host see "connection aborted" on the next write. */
            vTaskDelay(pdMS_TO_TICKS(500));
            continue;
        }
        if (srv < 0) {
            srv = socket(AF_INET, SOCK_STREAM, 0);
            if (srv < 0) { vTaskDelay(pdMS_TO_TICKS(1000)); continue; }
            int yes = 1;
            setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
            struct sockaddr_in a;
            memset(&a, 0, sizeof(a));
            a.sin_family      = AF_INET;
            a.sin_addr.s_addr = htonl(INADDR_ANY);
            a.sin_port        = htons(WIFI_PORT);
            if (bind(srv, (struct sockaddr *)&a, sizeof(a)) < 0 || listen(srv, 1) < 0) {
                close(srv);
                srv = -1;
                vTaskDelay(pdMS_TO_TICKS(1000));
                continue;
            }
            ESP_LOGI(TAG, "listening on %d", WIFI_PORT);
        }

        struct sockaddr_in peer;
        socklen_t pl = sizeof(peer);
        int cl = accept(srv, (struct sockaddr *)&peer, &pl);
        if (cl < 0) { vTaskDelay(pdMS_TO_TICKS(200)); continue; }
        serve_client(cl);
        close(cl);
    }
}

// --------------------------------------------------------------------------- init

void wifi_bridge_init(void)
{
    esp_err_t err = nvs_flash_init();
    if (err == ESP_ERR_NVS_NO_FREE_PAGES || err == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        nvs_flash_erase();
        err = nvs_flash_init();
    }
    if (err != ESP_OK) return;

    load_creds();
    if (esp_netif_init() != ESP_OK) return;
    esp_event_loop_create_default();
    (void)esp_netif_create_default_wifi_sta();

    xTaskCreate(net_task, "wifi_net", 4096, NULL, 5, NULL);

    if (s_ssid[0]) {
        wifi_up();
    } else {
        ESP_LOGI(TAG, "no credentials stored - set them with WS/WP/WC");
    }
}

// --------------------------------------------------------------------------- commands

static int hexval(char c)
{
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    return -1;
}

/* "4D594E4554" -> "MYNET"; returns the byte count, or -1 when a digit is bad */
static int hex_to_text(const char *src, int chars, char *dst, int dstMax)
{
    if (chars <= 0 || (chars & 1)) return -1;
    int n = chars / 2;
    if (n >= dstMax) return -1;
    for (int i = 0; i < n; ++i) {
        int hi = hexval(src[2 * i]), lo = hexval(src[2 * i + 1]);
        if (hi < 0 || lo < 0) return -1;
        dst[i] = (char)((hi << 4) | lo);
    }
    dst[n] = '\0';
    return n;
}

void wifi_bridge_command(const char *cmd, int len, char *out, size_t outLen)
{
    if (!out || outLen == 0) return;
    out[0] = '\0';
    if (len < 2) {
        snprintf(out, outLen, "# W? | WS<hex ssid> | WP<hex pass> | WC | W0\r\n");
        return;
    }

    const char what = cmd[1];
    switch (what) {
        case '?':
            if (!s_started) {
                snprintf(out, outLen, "Woff,%s,%d,%s\r\n", s_ip, WIFI_PORT, s_ssid[0] ? s_ssid : "-");
            } else if (s_haveIp) {
                snprintf(out, outLen, "Wup,%s,%d,%s\r\n", s_ip, WIFI_PORT, s_ssid[0] ? s_ssid : "-");
            } else {
                /* the reason code is what makes a failing association diagnosable:
                   15/204 = wrong password, 201 = AP not found, 205 = connect failed,
                   2/3 = auth expired/left, 200 = beacon timeout */
                snprintf(out, outLen, "Wconnecting(%d),%s,%d,%s\r\n",
                         s_reason, s_ip, WIFI_PORT, s_ssid[0] ? s_ssid : "-");
            }
            break;

        case 'S': {
            char tmp[MAX_SSID + 1];
            if (hex_to_text(cmd + 2, len - 2, tmp, sizeof(tmp)) < 0) {
                snprintf(out, outLen, "# bad hex\r\n");
                break;
            }
            strcpy(s_ssid, tmp);
            snprintf(out, outLen, "# ssid '%s' stored%s\r\n", s_ssid,
                     s_started ? "" : " - WC to connect");
            break;
        }

        case 'P': {
            char tmp[MAX_PASS + 1];
            int n = hex_to_text(cmd + 2, len - 2, tmp, sizeof(tmp));
            if (n < 0) { snprintf(out, outLen, "# bad hex\r\n"); break; }
            strcpy(s_pass, tmp);
            snprintf(out, outLen, "# password stored (%d chars)\r\n", n);
            break;
        }

        case 'C':
        case 'c':
            if (!s_ssid[0]) { snprintf(out, outLen, "# no ssid stored\r\n"); break; }
            save_creds();
            if (s_started) wifi_down();
            if (!wifi_up()) { snprintf(out, outLen, "# wifi start failed\r\n"); break; }
            snprintf(out, outLen, "# connecting to '%s' - W? for the address\r\n", s_ssid);
            break;

        case '0':
            wifi_down();
            snprintf(out, outLen, "# wifi off\r\n");
            break;

        default:
            snprintf(out, outLen, "# unknown W%c\r\n", what);
            break;
    }
}
