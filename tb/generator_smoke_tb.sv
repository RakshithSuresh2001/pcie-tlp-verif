`timescale 1ns/1ps
`default_nettype none

import tlp_pkg::*;

// generator_smoke_tb.sv
// Smoke test for tlp_generator. Drives many randomized TLPs through a
// credit_tracker and checks that the generator correctly blocks once
// credits run out, and that sent/blocked counts add up.

module generator_smoke_tb;

    credit_tracker ct;
    tlp_generator  gen;
    tlp_request_t  req;
    bit            sent;

    int unsigned mwr_count;
    int unsigned mrd_count;
    int unsigned total_attempts;

    initial begin
        // Modest credits so we actually exercise the "blocked" path,
        // not just sail through unlimited traffic.
        ct  = new(4, 32, 4, 32, 4, 32);
        gen = new();

        mwr_count      = 0;
        mrd_count      = 0;
        total_attempts = 200;

        for (int i = 0; i < total_attempts; i++) begin
            sent = gen.gen_next(ct, req);
            if (sent) begin
                if (req.hdr.tlp_type == TLP_MWR) mwr_count++;
                else                              mrd_count++;
            end
        end

        $display("=== Generator Smoke Test ===");
        $display("Attempts:     %0d", total_attempts);
        $display("Sent:         %0d (MWr=%0d, MRd=%0d)", gen.tlp_sent, mwr_count, mrd_count);
        $display("Blocked:      %0d", gen.tlp_blocked);
        $display("Tag retries:  %0d", gen.tag_retries);
        $display("Violations:   %0d", ct.violations);

        if (gen.tlp_sent + gen.tlp_blocked != total_attempts) begin
            $display("FAIL: sent + blocked != attempts");
        end else begin
            $display("PASS: sent + blocked == attempts");
        end

        if (ct.violations != 0) begin
            $display("FAIL: credit_tracker recorded violations, generator over-sent");
        end else begin
            $display("PASS: zero credit violations, generator correctly gated on has_credits()");
        end

        $finish;
    end

endmodule
`default_nettype wire
