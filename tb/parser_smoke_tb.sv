`timescale 1ns/1ps
`default_nettype none

import tlp_pkg::*;

// parser_smoke_tb.sv
// Smoke test for tlp_parser. Generates randomized TLPs through
// tlp_generator (which only ever produces legal stimulus), confirms
// the parser correctly validates every one of them, then deliberately
// corrupts a TLP to confirm the parser correctly rejects bad fields.

module parser_smoke_tb;

    credit_tracker ct;
    tlp_generator  gen;
    tlp_parser     parser;
    tlp_request_t  req;
    bit            sent;
    bit            valid;
    string         err_msg;

    int unsigned checked_legal;
    int unsigned passed_legal;

    initial begin
        ct     = new(100, 1600, 100, 1600, 100, 1600);  // generous credits
        gen    = new();
        parser = new();
        checked_legal = 0;
        passed_legal  = 0;

        $display("=== Part 1: Parser validates generator output ===");
        for (int i = 0; i < 50; i++) begin
            sent = gen.gen_next(ct, req);
            if (sent) begin
                checked_legal++;
                valid = parser.check_request(req, err_msg);
                if (valid) begin
                    passed_legal++;
                end else begin
                    $display("UNEXPECTED FAIL on generator output: %s", err_msg);
                    $display("  %s", parser.decode_request(req));
                end
            end
        end
        $display("Checked %0d generator-produced TLPs, %0d passed validation",
                  checked_legal, passed_legal);

        if (checked_legal == passed_legal && checked_legal > 0) begin
            $display("PASS: all generator output is valid per the parser");
        end else begin
            $display("FAIL: generator produced invalid TLPs, or none were sent");
        end

        $display("\n=== Part 2: Parser rejects deliberately corrupted TLPs ===");

        // Corruption 1: misaligned address
        req = '0;
        req.hdr.tlp_type     = TLP_MWR;
        req.hdr.length       = 4;
        req.hdr.address      = 32'h0000_0003;  // not DWord-aligned
        req.hdr.first_dw_be  = 4'b1111;
        req.hdr.last_dw_be   = 4'b1111;
        valid = parser.check_request(req, err_msg);
        if (!valid) $display("PASS: misaligned address correctly rejected (%s)", err_msg);
        else        $display("FAIL: misaligned address was NOT rejected");

        // Corruption 2: zero length
        req = '0;
        req.hdr.tlp_type     = TLP_MRD;
        req.hdr.length       = 0;
        req.hdr.address      = 32'h0000_1000;
        req.hdr.first_dw_be  = 4'b1111;
        valid = parser.check_request(req, err_msg);
        if (!valid) $display("PASS: zero length correctly rejected (%s)", err_msg);
        else        $display("FAIL: zero length was NOT rejected");

        // Corruption 3: all-zero first_dw_be
        req = '0;
        req.hdr.tlp_type     = TLP_MWR;
        req.hdr.length       = 1;
        req.hdr.address      = 32'h0000_2000;
        req.hdr.first_dw_be  = 4'b0000;
        req.hdr.last_dw_be   = 4'b0000;
        valid = parser.check_request(req, err_msg);
        if (!valid) $display("PASS: all-zero first_dw_be correctly rejected (%s)", err_msg);
        else        $display("FAIL: all-zero first_dw_be was NOT rejected");

        $display("\n=== Summary ===");
        $display("tlp_checked=%0d  tlp_valid=%0d  tlp_invalid=%0d",
                  parser.tlp_checked, parser.tlp_valid, parser.tlp_invalid);

        $finish;
    end

endmodule
`default_nettype wire
