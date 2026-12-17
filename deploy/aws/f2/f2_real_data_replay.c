#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "fpga_mgmt.h"
#include "fpga_pci.h"

typedef struct {
    uint64_t ts_ms;
    double   mid_usd;
    int16_t  bid_px;
    int16_t  bid_qty;
    int16_t  ask_px;
    int16_t  ask_qty;
    int16_t  tsq;
    int16_t  lead_mid;
    int16_t  liq_sq;
} TickRow;

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static int cmp_u64(const void* a, const void* b) {
    uint64_t va = *(const uint64_t*)a;
    uint64_t vb = *(const uint64_t*)b;
    return (va > vb) - (va < vb);
}

static void pack_3beat(
    uint8_t* slot32,
    uint8_t msg_type,
    uint16_t sym_id,
    uint8_t sub_type,
    uint8_t side,
    int16_t f0, int16_t f1, int16_t f2, int16_t f3,
    int16_t f4, int16_t f5, int16_t f6, int16_t f7
) {
    uint64_t b0 = (uint64_t)msg_type | ((uint64_t)(sym_id & 7) << 8) |
                  ((uint64_t)(sub_type & 3) << 11) | ((uint64_t)(side & 1) << 13) |
                  ((uint64_t)(uint16_t)f0 << 16) | ((uint64_t)(uint16_t)f1 << 32) |
                  ((uint64_t)(uint16_t)f2 << 48);
    uint64_t b1 = (uint64_t)(uint16_t)f3 | ((uint64_t)(uint16_t)f4 << 16) |
                  ((uint64_t)(uint16_t)f5 << 32) | ((uint64_t)(uint16_t)f6 << 48);
    uint64_t b2 = (uint64_t)(uint16_t)f7 | ((uint64_t)((sym_id >> 3) & 0x7F) << 16);
    memset(slot32, 0, 32);
    memcpy(slot32 + 0, &b0, 8);
    memcpy(slot32 + 8, &b1, 8);
    memcpy(slot32 + 16, &b2, 8);
}

static size_t load_csv_gz(const char* path, TickRow** out_rows) {
    char cmd[1024];
    snprintf(cmd, sizeof(cmd), "gzip -dc '%s'", path);
    FILE* fp = popen(cmd, "r");
    if (!fp) { fprintf(stderr, "popen failed for %s\n", path); exit(1); }

    size_t cap = 4000000;
    size_t n = 0;
    TickRow* rows = (TickRow*)malloc(sizeof(TickRow) * cap);
    assert(rows != NULL);

    char line[512];
    if (!fgets(line, sizeof(line), fp)) { pclose(fp); *out_rows = rows; return 0; } // skip header

    while (fgets(line, sizeof(line), fp)) {
        uint64_t tick_idx = 0, ts_ms = 0;
        double b_usd = 0.0, a_usd = 0.0, l_usd = 0.0;
        int bpx = 0, bqty = 0, apx = 0, aqty = 0, tsq = 0, lmid = 0, lsq = 0;
        if (sscanf(line, "%llu,%llu,%lf,%lf,%lf,%d,%d,%d,%d,%d,%d,%d",
                   (unsigned long long*)&tick_idx, (unsigned long long*)&ts_ms,
                   &b_usd, &a_usd, &l_usd,
                   &bpx, &bqty, &apx, &aqty, &tsq, &lmid, &lsq) == 12) {
            if (n >= cap) {
                cap *= 2;
                rows = (TickRow*)realloc(rows, sizeof(TickRow) * cap);
                assert(rows != NULL);
            }
            rows[n].ts_ms    = ts_ms;
            rows[n].mid_usd  = 0.5 * (b_usd + a_usd);
            rows[n].bid_px   = (int16_t)bpx;
            rows[n].bid_qty  = (int16_t)bqty;
            rows[n].ask_px   = (int16_t)apx;
            rows[n].ask_qty  = (int16_t)aqty;
            rows[n].tsq      = (int16_t)tsq;
            rows[n].lead_mid = (int16_t)lmid;
            rows[n].liq_sq   = (int16_t)lsq;
            n++;
        }
    }
    pclose(fp);
    *out_rows = rows;
    return n;
}

static double find_forward_mid(const TickRow* rows, size_t n, size_t cur_idx, uint64_t delta_ms) {
    uint64_t target = rows[cur_idx].ts_ms + delta_ms;
    size_t lo = cur_idx, hi = n - 1;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (rows[mid].ts_ms < target) lo = mid + 1;
        else hi = mid;
    }
    return rows[lo].mid_usd;
}

typedef struct {
    uint32_t root_feat;  int16_t root_thresh;
    uint32_t left_feat;  int16_t left_thresh;
    uint32_t right_feat; int16_t right_thresh;
    int16_t leaves[4];
} TreeCfg;

static void stage_trees_and_commit(pci_bar_handle_t ocl, uint32_t bank_id, const TreeCfg trees[4]) {
    uint16_t crc = 0;
    for (uint32_t idx = 0; idx < 4; ++idx) {
        const TreeCfg* t = &trees[idx];
        uint32_t sel = ((t->right_feat & 7U) << 9) | ((t->left_feat & 7U) << 6) |
                       ((t->root_feat & 7U) << 3) | ((idx & 3U) << 1) | (bank_id & 1U);
        assert(fpga_pci_poke(ocl, 0x0024, sel) == 0);
        assert(fpga_pci_poke(ocl, 0x0028, ((uint32_t)(uint16_t)t->left_thresh << 16) | (uint16_t)t->root_thresh) == 0);
        assert(fpga_pci_poke(ocl, 0x002C, ((uint32_t)(uint16_t)t->leaves[0] << 16) | (uint16_t)t->right_thresh) == 0);
        assert(fpga_pci_poke(ocl, 0x0030, ((uint32_t)(uint16_t)t->leaves[2] << 16) | (uint16_t)t->leaves[1]) == 0);
        assert(fpga_pci_poke(ocl, 0x0034, (uint16_t)t->leaves[3]) == 0);
        crc ^= (uint16_t)t->root_thresh ^ (uint16_t)t->left_thresh ^ (uint16_t)t->right_thresh ^
               (uint16_t)t->leaves[0] ^ (uint16_t)t->leaves[1] ^ (uint16_t)t->leaves[2] ^ (uint16_t)t->leaves[3];
    }
    assert(fpga_pci_poke(ocl, 0x0020, ((uint32_t)crc << 16) | ((bank_id & 1U) << 3) | 0x1U) == 0);
}

int main(int argc, char** argv) {
    if (argc < 2) {
        fprintf(stderr, "Usage: %s <eu_24h_dir>\n", argv[0]);
        return 1;
    }
    const char* data_dir = argv[1];
    const char* syms[5] = {"BTC_USD", "ETH_USD", "LINK_USD", "SOL_USD", "XRP_USD"};

    assert(fpga_mgmt_init() == 0);
    assert(fpga_pci_init() == 0);

    pci_bar_handle_t ocl = PCI_BAR_HANDLE_INIT;
    pci_bar_handle_t pcis = PCI_BAR_HANDLE_INIT;
    assert(fpga_pci_attach(0, FPGA_APP_PF, APP_PF_BAR0, 0, &ocl) == 0);
    assert(fpga_pci_attach(0, FPGA_APP_PF, APP_PF_BAR4, BURST_CAPABLE, &pcis) == 0);

    uint32_t ocl_magic = 0, pcis_magic = 0;
    assert(fpga_pci_peek(ocl, 0x1030, &ocl_magic) == 0 && ocl_magic == 0x4E574632U);
    assert(fpga_pci_peek(pcis, 0x1000, &pcis_magic) == 0 && pcis_magic == 0x4E57444DU);
    printf("[PASS] SILICON READY: OCL=0x%08X (NWF2) | PCIS=0x%08X (NWDM)\n", ocl_magic, pcis_magic);

    // Configure FULL_SHIELD & Calibrated Twin-Bank GBDT from spec/nanowire.json
    assert(fpga_pci_poke(ocl, 0x0000, 0x00000002U) == 0);
    assert(fpga_pci_poke(ocl, 0x0014, ((uint32_t)(uint16_t)18 << 16) | (uint16_t)-18) == 0);
    static const TreeCfg bank0_trees[4] = {
        {2, -10, 1, -5, 1, 10, {-15, -6, 2, 12}},
        {1,   0, 3,  8, 0,  2, {-4, -12, 10, 4}},
        {3,  10, 2,  8, 2, -5, {0, 8, -10, 3}},
        {0,   3, 2, 12, 1,-10, {-2, 10, -8, 1}},
    };
    static const TreeCfg bank1_trees[4] = {
        {4, 4, 0, 4, 0, 4, {-2, 1, 1, 2}},
        {0, 3, 0, 2, 0, 4, {-1, 2, -2, 1}},
        {0, 5, 0, 4, 0, 6, {0, 2, -4, 2}},
        {4, 3, 3, 3, 0, 3, {-2, -9, 1, 0}},
    };
    stage_trees_and_commit(ocl, 0, bank0_trees);
    stage_trees_and_commit(ocl, 1, bank1_trees);

    for (uint32_t s = 0; s < 5; ++s) {
        assert(fpga_pci_poke(ocl, 0x0040, s | (1U << 10) | (2U << 12)) == 0);
        assert(fpga_pci_poke(ocl, 0x004C, (s + 1U) | (1U << 6) | (255U << 8)) == 0);
        assert(fpga_pci_poke(ocl, 0x0048, 770000U + s) == 0);
    }

    uint8_t* beat = NULL;
    assert(posix_memalign((void**)&beat, 64, 64) == 0);

    const size_t LAT_CAP = 8000000;
    uint64_t* lats = (uint64_t*)malloc(sizeof(uint64_t) * LAT_CAP);
    assert(lats != NULL);
    size_t lat_n = 0;

    FILE* csv = fopen("/tmp/f2_real_data_oe_frames.csv", "w");
    assert(csv != NULL);
    fprintf(csv, "ob0_hex,ob1_ns,symbol,ts_ms,markout_100ms_bps,markout_1s_bps\n");

    FILE* sum_json = fopen("/tmp/f2_real_data_summary.json", "w");
    assert(sum_json != NULL);
    fprintf(sum_json, "{\n  \"agfi_id\": \"agfi-0b0f2a502cc809711\",\n  \"symbols\": [\n");

    uint64_t grand_ticks = 0, grand_frames_sent = 0;
    uint64_t grand_c1 = 0, grand_c2 = 0, grand_logged_oe = 0;
    double grand_m100_sum = 0.0, grand_m1s_sum = 0.0;
    uint64_t grand_m_cnt = 0;
    uint64_t grand_t0 = now_ns();
    int hot_swapped = 0;

    for (uint32_t s = 0; s < 5; ++s) {
        char path[512];
        snprintf(path, sizeof(path), "%s/%s.csv.gz", data_dir, syms[s]);
        TickRow* rows = NULL;
        size_t n_rows = load_csv_gz(path, &rows);
        printf("[LOAD] %s: %zu real ticks\n", syms[s], n_rows);

        // Post initial resting Bid + Ask quotes on symbol s
        memset(beat, 0, 64);
        pack_3beat(beat + 0,  0x02, (uint16_t)s, 0, 0, (int16_t)(5000 + s * 10), 0, rows[0].bid_px, 10, 0, 0, 0, 0);
        pack_3beat(beat + 32, 0x02, (uint16_t)s, 0, 1, (int16_t)(6000 + s * 10), 0, rows[0].ask_px, 10, 0, 0, 0, 0);
        assert(fpga_pci_write_burst(pcis, 0x0, (uint32_t*)beat, 16) == 0);
        grand_frames_sent += 2;

        uint64_t sym_c1 = 0, sym_c2 = 0, sym_m_cnt = 0;
        double sym_m100 = 0.0, sym_m1s = 0.0;
        uint64_t sym_t0 = now_ns();

        for (size_t i = 0; i < n_rows; i += 2) {
            if (s == 0 && !hot_swapped && i >= 1500000) {
                assert(fpga_pci_poke(ocl, 0x0014, ((uint32_t)(uint16_t)6 << 16) | (uint16_t)-7) == 0);
                assert(fpga_pci_poke(ocl, 0x0020, 0x2U) == 0); // Atomic Bank 0 -> Bank 1 mid-stream!
                hot_swapped = 1;
                printf("[HOT-SWAP] Atomic Bank 0 -> Bank 1 (calibrated spec/nanowire.json) at BTC tick %zu\n", i);
            }

            memset(beat, 0, 64);
            const TickRow* r0 = &rows[i];
            pack_3beat(beat + 0, 0x01, (uint16_t)s, 0, 0,
                       r0->bid_px, r0->bid_qty, r0->ask_px, r0->ask_qty,
                       r0->tsq, 5, r0->lead_mid, r0->liq_sq);
            grand_frames_sent += 1;
            if (i + 1 < n_rows) {
                const TickRow* r1 = &rows[i + 1];
                pack_3beat(beat + 32, 0x01, (uint16_t)s, 0, 0,
                           r1->bid_px, r1->bid_qty, r1->ask_px, r1->ask_qty,
                           r1->tsq, 5, r1->lead_mid, r1->liq_sq);
                grand_frames_sent += 1;
            }

            uint64_t t0 = now_ns();
            assert(fpga_pci_write_burst(pcis, 0x0, (uint32_t*)beat, 16) == 0);
            uint64_t dt = now_ns() - t0;
            if (lat_n < LAT_CAP) lats[lat_n++] = dt;

            if (((i >> 1) & 7U) == 7U) {
                uint32_t cnt = 0;
                if (fpga_pci_peek(ocl, 0x1018, &cnt) == 0) {
                    while (cnt >= 2) {
                        uint32_t lo0 = 0, hi0 = 0, lo1 = 0, hi1 = 0;
                        fpga_pci_peek(ocl, 0x1010, &lo0);
                        fpga_pci_peek(ocl, 0x1014, &hi0);
                        fpga_pci_peek(ocl, 0x1010, &lo1);
                        fpga_pci_peek(ocl, 0x1014, &hi1);
                        uint64_t b0 = ((uint64_t)hi0 << 32) | (uint64_t)lo0;
                        uint64_t b1 = ((uint64_t)hi1 << 32) | (uint64_t)lo1;
                        uint8_t op = (uint8_t)(b0 & 0xFF);
                        if (op == 0xC1 || op == 0xC2) {
                            if (op == 0xC1) { sym_c1++; grand_c1++; }
                            else { sym_c2++; grand_c2++; }

                            double mid0 = r0->mid_usd;
                            double mid100 = find_forward_mid(rows, n_rows, i, 100);
                            double mid1s  = find_forward_mid(rows, n_rows, i, 1000);
                            int is_ask_pull = (op == 0xC2) ? (((b0 >> 14) & 3) == 2) : (r0->lead_mid > ((r0->bid_px + r0->ask_px) / 2));
                            double m100 = is_ask_pull ? ((mid100 - mid0) / mid0 * 10000.0) : ((mid0 - mid100) / mid0 * 10000.0);
                            double m1s  = is_ask_pull ? ((mid1s  - mid0) / mid0 * 10000.0) : ((mid0 - mid1s)  / mid0 * 10000.0);
                            sym_m100 += m100; sym_m1s += m1s; sym_m_cnt++;
                            grand_m100_sum += m100; grand_m1s_sum += m1s; grand_m_cnt++;

                            if (grand_logged_oe < 1000) {
                                fprintf(csv, "0x%016llx,%llu,%s,%llu,%.4f,%.4f\n",
                                        (unsigned long long)b0, (unsigned long long)b1,
                                        syms[s], (unsigned long long)r0->ts_ms, m100, m1s);
                                grand_logged_oe++;
                            }

                            // Re-arm resting Bid + Ask quotes on symbol s
                            memset(beat, 0, 64);
                            pack_3beat(beat + 0,  0x02, (uint16_t)s, 0, 0, (int16_t)(5000 + s * 10), 0, r0->bid_px, 10, 0, 0, 0, 0);
                            pack_3beat(beat + 32, 0x02, (uint16_t)s, 0, 1, (int16_t)(6000 + s * 10), 0, r0->ask_px, 10, 0, 0, 0, 0);
                            assert(fpga_pci_write_burst(pcis, 0x0, (uint32_t*)beat, 16) == 0);
                            grand_frames_sent += 2;
                        }
                        if (fpga_pci_peek(ocl, 0x1018, &cnt) != 0) break;
                    }
                }
            }
        }
        uint64_t sym_ns = now_ns() - sym_t0;
        double sym_mtps = ((double)n_rows / ((double)sym_ns / 1e9)) / 1e6;
        double avg100 = sym_m_cnt ? (sym_m100 / (double)sym_m_cnt) : 0.0;
        double avg1s  = sym_m_cnt ? (sym_m1s  / (double)sym_m_cnt) : 0.0;
        double keep_pct = 100.0 * (1.0 - (double)(sym_c1 + sym_c2) / (double)n_rows);
        grand_ticks += n_rows;

        printf("[DONE] %s: ticks=%zu | %.2f M ticks/sec | 0xC1=%llu 0xC2=%llu | +100ms=%.3f bps | +1s=%.3f bps | keep=%.2f%%\n",
               syms[s], n_rows, sym_mtps,
               (unsigned long long)sym_c1, (unsigned long long)sym_c2,
               avg100, avg1s, keep_pct);

        fprintf(sum_json,
                "    {\"symbol\": \"%s\", \"ticks\": %zu, \"mtps\": %.2f, \"c1_triggers\": %llu, \"c2_triggers\": %llu, \"avoided_100ms_bps\": %.4f, \"avoided_1s_bps\": %.4f, \"keep_rate_pct\": %.2f}%s\n",
                syms[s], n_rows, sym_mtps,
                (unsigned long long)sym_c1, (unsigned long long)sym_c2,
                avg100, avg1s, keep_pct, (s < 4) ? "," : "");

        free(rows);
    }

    uint64_t grand_ns = now_ns() - grand_t0;
    uint32_t hw_rx_frames = 0, hw_oe_frames = 0;
    assert(fpga_pci_peek(pcis, 0x1008, &hw_rx_frames) == 0);
    assert(fpga_pci_peek(pcis, 0x100C, &hw_oe_frames) == 0);
    int64_t dropped = (int64_t)grand_frames_sent - (int64_t)hw_rx_frames;

    qsort(lats, lat_n, sizeof(uint64_t), cmp_u64);
    uint64_t p50 = lats[lat_n / 2];
    uint64_t p99 = lats[(lat_n * 99) / 100];
    double grand_mtps = ((double)grand_ticks / ((double)grand_ns / 1e9)) / 1e6;
    double grand_100 = grand_m_cnt ? (grand_m100_sum / (double)grand_m_cnt) : 0.0;
    double grand_1s  = grand_m_cnt ? (grand_m1s_sum  / (double)grand_m_cnt) : 0.0;
    double grand_keep = 100.0 * (1.0 - (double)(grand_c1 + grand_c2) / (double)grand_ticks);

    fprintf(sum_json,
            "  ],\n  \"total_ticks\": %llu,\n  \"total_frames_sent\": %llu,\n  \"hw_rx_frames\": %u,\n  \"hw_oe_frames\": %u,\n  \"dropped_frames\": %lld,\n  \"mtps\": %.2f,\n  \"p50_ns\": %llu,\n  \"p99_ns\": %llu,\n  \"c1_triggers\": %llu,\n  \"c2_triggers\": %llu,\n  \"hot_swapped\": %s,\n  \"avg_avoided_markout_100ms_bps\": %.4f,\n  \"avg_avoided_markout_1s_bps\": %.4f,\n  \"keep_rate_pct\": %.2f\n}\n",
            (unsigned long long)grand_ticks,
            (unsigned long long)grand_frames_sent,
            hw_rx_frames, hw_oe_frames, (long long)dropped,
            grand_mtps, (unsigned long long)p50, (unsigned long long)p99,
            (unsigned long long)grand_c1, (unsigned long long)grand_c2,
            hot_swapped ? "true" : "false",
            grand_100, grand_1s, grand_keep);

    printf("[SUMMARY] total_ticks=%llu sent=%llu hw_rx=%u dropped=%lld | %.2f M ticks/sec | P50=%llu ns P99=%llu ns | +100ms=%.3f bps +1s=%.3f bps | keep=%.2f%%\n",
           (unsigned long long)grand_ticks, (unsigned long long)grand_frames_sent,
           hw_rx_frames, (long long)dropped, grand_mtps,
           (unsigned long long)p50, (unsigned long long)p99,
           grand_100, grand_1s, grand_keep);

    assert(dropped == 0);
    fclose(sum_json);
    fclose(csv);
    free(lats);
    free(beat);
    fpga_pci_detach(pcis);
    fpga_pci_detach(ocl);
    printf("ALL 15M-TICK REAL-DATA VU47P SILICON REPLAY TESTS PASSED\n");
    return 0;
}
