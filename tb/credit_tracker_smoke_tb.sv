`timescale 1ns/1ps
`default_nettype none

import tlp_pkg::*;

// credit_tracker_smoke_tb.sv
// Smoke test for the credit_tracker class. Manually drives a handful
// of Posted (write) and Non-Posted (read) transactions against known
// initial credit values and checks the resulting counts by hand.
// This is a sanity check that the class behaves correctly in
// simulation before anything more elaborate (random generator,
// scoreboard, SVA) is built on top of it.

module credit_tracker_smoke_tb;

    credit_tracker ct;
    int unsigned pass_count;
    int unsigned fail_count;

    task automatic check_eq(string name, int unsigned actual, int unsigned expected);
        if (actual == expected) begin
            $display("PASS [%s] = %0d", name, actual);
            pass_count++;
        end else begin
            $display("FAIL [%s] = %0d (expected %0d)", name, actual, expected);
            fail_count++;
        end
    endtask

    initial begin
        pass_count = 0;
        fail_count = 0;

        // Initial credits: 4 header credits and 16 data credits per pool,
        // for all three pools (Posted, Non-Posted, Completion).
        ct = new(4, 16, 4, 16, 4, 16);

        $display("=== Test 1: Initial state ===");
        check_eq("init_hdr_posted",    ct.header_credits[CREDIT_POSTED],     4);
        check_eq("init_data_posted",   ct.data_credits[CREDIT_POSTED],      16);
        check_eq("init_hdr_nonposted", ct.header_credits[CREDIT_NONPOSTED],  4);
        check_eq("init_data_nonposted",ct.data_credits[CREDIT_NONPOSTED],   16);

        $display("\n=== Test 2: Single MWr consumes Posted header + data ===");
        // A write with a 4 DWord payload: 1 header credit, 4 data credits
        if (ct.has_credits(CREDIT_POSTED, 1, 4))
            ct.decrement_credits(CREDIT_POSTED, 1, 4);
        check_eq("hdr_posted_after_1_mwr",  ct.header_credits[CREDIT_POSTED], 3);
        check_eq("data_posted_after_1_mwr", ct.data_credits[CREDIT_POSTED],  12);

        $display("\n=== Test 3: MRd consumes only Non-Posted header, no data ===");
        // A read request carries no payload, only a header credit is used
        if (ct.has_credits(CREDIT_NONPOSTED, 1, 0))
            ct.decrement_credits(CREDIT_NONPOSTED, 1, 0);
        check_eq("hdr_nonposted_after_1_mrd",  ct.header_credits[CREDIT_NONPOSTED], 3);
        check_eq("data_nonposted_after_1_mrd", ct.data_credits[CREDIT_NONPOSTED],  16);

        $display("\n=== Test 4: Posted pool is untouched by Non-Posted traffic ===");
        check_eq("hdr_posted_unaffected",  ct.header_credits[CREDIT_POSTED], 3);
        check_eq("data_posted_unaffected", ct.data_credits[CREDIT_POSTED],  12);

        $display("\n=== Test 5: Exhaust remaining Posted header credits ===");
        // 3 header credits remain. Issue 3 more zero-data-payload writes
        // (e.g. a posted config-style write) to drain header credits to 0.
        for (int i = 0; i < 3; i++) begin
            if (ct.has_credits(CREDIT_POSTED, 1, 0))
                ct.decrement_credits(CREDIT_POSTED, 1, 0);
        end
        check_eq("hdr_posted_exhausted", ct.header_credits[CREDIT_POSTED], 0);

        $display("\n=== Test 6: Attempt to send with insufficient header credits ===");
        // No header credits left. has_credits() must correctly report 0,
        // and decrement_credits() must NOT go negative or flag a false
        // violation, it should simply refuse and increment violations
        // only because we are deliberately calling decrement_credits()
        // without checking has_credits() first, to test the guard.
        ct.decrement_credits(CREDIT_POSTED, 1, 0);
        check_eq("violation_flagged", ct.violations, 1);
        check_eq("hdr_posted_did_not_go_negative", ct.header_credits[CREDIT_POSTED], 0);

        $display("\n=== Test 7: Credit Update DLLP replenishes Posted header ===");
        ct.replenish(CREDIT_POSTED, 4, 0);
        check_eq("hdr_posted_after_replenish", ct.header_credits[CREDIT_POSTED], 4);

        $display("\n=====================================");
        $display("Results: %0d PASS, %0d FAIL", pass_count, fail_count);
        $display("=====================================");
        if (fail_count == 0)
            $display("ALL TESTS PASSED");
        else
            $display("TESTS FAILED");

        $finish;
    end

endmodule
`default_nettype wire
