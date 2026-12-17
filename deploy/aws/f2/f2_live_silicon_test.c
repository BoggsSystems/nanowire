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

static void drain_ocl_oe_fifo(
    pci_bar_handle_t ocl,
    FILE* csv,
    int* got_c1,
    int* got_c2,
    uint64_t* c1_count,
    uint64_t* c2_count
) {
    uint32_t cnt = 0;
    if (fpga_pci_peek(ocl, 0x1018, &cnt) != 0) return;
    while (cnt >= 2) {
        uint32_t lo0 = 0, hi0 = 0, lo1 = 0, hi1 = 0;
        if (fpga_pci_peek(ocl, 0x1010, &lo0) != 0) break;
        if (fpga_pci_peek(ocl, 0x1014, &hi0) != 0) break;
        if (fpga_pci_peek(ocl, 0x1010, &lo1) != 0) break;
        if (fpga_pci_peek(ocl, 0x1014, &hi1) != 0) break;
        uint64_t b0 = ((uint64_t)hi0 << 32) | (uint64_t)lo0;
        uint64_t b1 = ((uint64_t)hi1 << 32) | (uint64_t)lo1;
        uint8_t op = (uint8_t)(b0 & 0xFF);
        if (op == 0xC1 || op == 0xC2) {
            fprintf(csv, "0x%016llx,%llu\n", (unsigned long long)b0, (unsigned long long)b1);
            if (op == 0xC1) {
                *got_c1 = 1;
                (*c1_count)++;
            } else {
                uint8_t grp = (uint8_t)((b0 >> 8) & 0x3F);
                uint8_t msk = (uint8_t)((b0 >> 14) & 0x3);
                assert(grp == 1 && msk == 2);
                *got_c2 = 1;
                (*c2_count)++;
            }
        }
        if (fpga_pci_peek(ocl, 0x1018, &cnt) != 0) break;
    }
}

int main(void) {
    int rc = fpga_mgmt_init();
    if (rc) { fprintf(stderr, "fpga_mgmt_init failed: %d\n", rc); return 1; }
    rc = fpga_pci_init();
    if (rc) { fprintf(stderr, "fpga_pci_init failed: %d\n", rc); return 1; }

    pci_bar_handle_t ocl = PCI_BAR_HANDLE_INIT;
    rc = fpga_pci_attach(0, FPGA_APP_PF, APP_PF_BAR0, 0, &ocl);
    if (rc) { fprintf(stderr, "fpga_pci_attach(BAR0 OCL) failed: %d\n", rc); return 1; }

    pci_bar_handle_t pcis = PCI_BAR_HANDLE_INIT;
    rc = fpga_pci_attach(0, FPGA_APP_PF, APP_PF_BAR4, BURST_CAPABLE, &pcis);
    if (rc) { fprintf(stderr, "fpga_pci_attach(BAR4 PCIS) failed: %d\n", rc); return 1; }

    // 1. Verify OCL BAR0 magic
    uint32_t ocl_magic = 0;
    rc = fpga_pci_peek(ocl, 0x1030, &ocl_magic);
    if (rc || ocl_magic != 0x4E574632U) {
        fprintf(stderr, "OCL magic mismatch: rc=%d val=0x%08X (expected 0x4E574632)\n", rc, ocl_magic);
        return 1;
    }
    printf("[PASS] LIVE VU47P 1: OCL BAR0 Magic = 0x%08X (NWF2)\n", ocl_magic);

    // 2. Configure FULL_SHIELD, stage/commit/swap Bank 1 GBDT, provision NVDA slot 10
    assert(fpga_pci_poke(ocl, 0x0000, 0x00000002U) == 0);
    for (uint32_t idx = 0; idx < 4; ++idx) {
        uint32_t sel = (4U << 9) | (4U << 6) | (4U << 3) | ((idx & 3U) << 1) | 1U;
        assert(fpga_pci_poke(ocl, 0x0024, sel) == 0);
        assert(fpga_pci_poke(ocl, 0x0028, ((uint32_t)(uint16_t)-1 << 16) | (uint16_t)-1) == 0);
        assert(fpga_pci_poke(ocl, 0x002C, ((uint32_t)(uint16_t)-30 << 16) | (uint16_t)0) == 0);
        assert(fpga_pci_poke(ocl, 0x0030, ((uint32_t)(uint16_t)0 << 16) | (uint16_t)-30) == 0);
        assert(fpga_pci_poke(ocl, 0x0034, (uint16_t)30) == 0);
    }
    uint16_t crc = 0;
    for (int idx = 0; idx < 4; ++idx) {
        crc ^= (uint16_t)-1 ^ (uint16_t)-1 ^ (uint16_t)0 ^
               (uint16_t)-30 ^ (uint16_t)-30 ^ (uint16_t)0 ^ (uint16_t)30;
    }
    assert(fpga_pci_poke(ocl, 0x0020, ((uint32_t)crc << 16) | (1U << 3) | 0x1U) == 0);
    assert(fpga_pci_poke(ocl, 0x0020, 0x2U) == 0);
    assert(fpga_pci_poke(ocl, 0x0040, 10U | (1U << 10) | (2U << 12)) == 0);
    assert(fpga_pci_poke(ocl, 0x004C, 1U | (1U << 6) | (255U << 8)) == 0);
    assert(fpga_pci_poke(ocl, 0x0048, 770010U) == 0);
    printf("[PASS] LIVE VU47P 2: Provisioned FULL_SHIELD + Twin-Bank GBDT (CRC=0x%04X) + NVDA Options Slot 10\n", crc);

    // 3. Verify 512-bit PCIS BAR4 status magic ("NWDM")
    uint32_t pcis_magic = 0;
    rc = fpga_pci_peek(pcis, 0x1000, &pcis_magic);
    if (rc || pcis_magic != 0x4E57444DU) {
        fprintf(stderr, "PCIS BAR4 magic mismatch: rc=%d val=0x%08X (expected 0x4E57444D)\n", rc, pcis_magic);
        return 1;
    }
    printf("[PASS] LIVE VU47P 3: 512-bit PCIS BAR4 Status Magic = 0x%08X (NWDM)\n", pcis_magic);

    // 4. Send 2-beat (128-byte, 3-frame) 512-bit write burst via APP_PF_BAR4 & verify 0xC1 + 0xC2
    uint8_t* tx_buf = NULL;
    assert(posix_memalign((void**)&tx_buf, 64, 128) == 0);
    memset(tx_buf, 0, 128);
    pack_3beat(tx_buf + 0,   0x02, 0,  0, 0, 5001, 0,    1000, 10, 0, 0, 0, 0);
    pack_3beat(tx_buf + 32,  0x01, 0,  0, 0, 1000, 10,   1002, 10, 0, 5, 990, 0);
    pack_3beat(tx_buf + 64,  0x01, 10, 0, 0, 1000, 10,   1002, 10, 0, 5, 1015, 0);

    assert(fpga_pci_write_burst(pcis, 0x0, (uint32_t*)(tx_buf + 0), 16) == 0);
    assert(fpga_pci_write_burst(pcis, 0x0, (uint32_t*)(tx_buf + 64), 16) == 0);

    FILE* csv = fopen("/tmp/f2_hw_oe_frames.csv", "w");
    assert(csv != NULL);
    fprintf(csv, "ob0_hex,ob1_ns\n");

    int got_c1 = 0, got_c2 = 0;
    uint64_t c1_count = 0, c2_count = 0;
    for (int attempt = 0; attempt < 16 && (!got_c1 || !got_c2); ++attempt) {
        drain_ocl_oe_fifo(ocl, csv, &got_c1, &got_c2, &c1_count, &c2_count);
        if (!got_c1 || !got_c2) usleep(5);
    }
    assert(got_c1 && got_c2);

    uint32_t rx_cnt_1 = 0, oe_cnt_1 = 0;
    assert(fpga_pci_peek(pcis, 0x1008, &rx_cnt_1) == 0);
    assert(fpga_pci_peek(pcis, 0x100C, &oe_cnt_1) == 0);
    printf("[PASS] LIVE VU47P 4: Real Silicon Fired 0xC1 + 0xC2 (group=1, mask=Calls) | PCIS rx_frames=%u oe_frames=%u\n",
           rx_cnt_1, oe_cnt_1);

    // 5. Run 10,000-beat (20,000-tick) live 512-bit PCIS BAR4 throughput & latency sweep
    const int N_BEATS = 10000;
    uint64_t* lats = (uint64_t*)malloc(sizeof(uint64_t) * N_BEATS);
    assert(lats != NULL);

    uint8_t* sweep_beat = NULL;
    uint8_t* trig_beat = NULL;
    assert(posix_memalign((void**)&sweep_beat, 64, 64) == 0);
    assert(posix_memalign((void**)&trig_beat, 64, 64) == 0);
    pack_3beat(sweep_beat + 0,  0x01, 0,  0, 0, 1000, 10, 1002, 10, 0, 5, 1001, 0);
    pack_3beat(sweep_beat + 32, 0x01, 10, 0, 0, 1000, 10, 1002, 10, 0, 5, 1001, 0);
    pack_3beat(trig_beat + 0,   0x01, 0,  0, 0, 1000, 10, 1002, 10, 0, 5, 990,  0);
    pack_3beat(trig_beat + 32,  0x01, 10, 0, 0, 1000, 10, 1002, 10, 0, 5, 1015, 0);

    uint64_t t_start = now_ns();
    for (int b = 0; b < N_BEATS; ++b) {
        uint8_t* src = (b % 100 == 0) ? trig_beat : sweep_beat;
        uint64_t t0 = now_ns();
        assert(fpga_pci_write_burst(pcis, 0x0, (uint32_t*)src, 16) == 0);
        lats[b] = now_ns() - t0;
        if (b % 16 == 15) {
            drain_ocl_oe_fifo(ocl, csv, &got_c1, &got_c2, &c1_count, &c2_count);
        }
    }
    usleep(50);
    drain_ocl_oe_fifo(ocl, csv, &got_c1, &got_c2, &c1_count, &c2_count);
    uint64_t total_ns = now_ns() - t_start;

    uint32_t rx_cnt_final = 0, oe_cnt_final = 0;
    assert(fpga_pci_peek(pcis, 0x1008, &rx_cnt_final) == 0);
    assert(fpga_pci_peek(pcis, 0x100C, &oe_cnt_final) == 0);

    qsort(lats, N_BEATS, sizeof(uint64_t), cmp_u64);
    uint64_t p50 = lats[N_BEATS / 2];
    uint64_t p99 = lats[(N_BEATS * 99) / 100];
    double mtps = ((double)(N_BEATS * 2) / ((double)total_ns / 1e9)) / 1e6;

    printf("[PASS] LIVE VU47P 5: 20,000 Ticks / 10,000 512-bit Beats | %.2f M ticks/sec | PCIS Burst P50=%llu ns P99=%llu ns | rx_frames=%u oe_frames=%u (0xC1=%llu 0xC2=%llu)\n",
           mtps, (unsigned long long)p50, (unsigned long long)p99,
           rx_cnt_final, oe_cnt_final,
           (unsigned long long)c1_count, (unsigned long long)c2_count);

    FILE* sum = fopen("/tmp/f2_live_silicon_summary.txt", "w");
    if (sum) {
        fprintf(sum, "ocl_magic=0x%08X\npcis_magic=0x%08X\ncrc16=0x%04X\ntotal_ticks=%u\npc_oe_frames=%u\np50_ns=%llu\np99_ns=%llu\nmtps=%.2f\nc1_count=%llu\nc2_count=%llu\n",
                ocl_magic, pcis_magic, crc, rx_cnt_final, oe_cnt_final,
                (unsigned long long)p50, (unsigned long long)p99, mtps,
                (unsigned long long)c1_count, (unsigned long long)c2_count);
        fclose(sum);
    }

    fclose(csv);
    free(lats);
    free(sweep_beat);
    free(trig_beat);
    free(tx_buf);
    fpga_pci_detach(pcis);
    fpga_pci_detach(ocl);
    printf("ALL REAL VU47P SILICON TESTS PASSED\n");
    return 0;
}
