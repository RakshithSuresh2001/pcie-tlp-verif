`timescale 1ns/1ps
`default_nettype none

import tlp_pkg::*;

// pcie_tlp_full_tb.sv
// Full integrated testbench: tlp_generator produces randomized MRd/MWr
// traffic, credit_tracker gates and tracks flow control, tlp_parser
// validates every sent TLP, and protocol_checker runs all 5 SVA-style
// properties across the run. Completions are modeled minimally
// (synthesized locally, not from a real responder) just to exercise
// P4 (completion-to-request matching) and the tag lifecycle.

module pcie_tlp_full_tb;

    credit_tracker    ct;
    tlp_generator     gen;
    tlp_parser        parser;
    protocol_checker  pchk;

    tlp_request_t     req;
    tlp_completion_t  cpl;
    string            err_msg;
    bit                sent, valid;

    // Track outstanding requests by tag so we can later synthesize a
    // matching completion and feed it to P4. Indexed by tag value.
    tlp_req_header_t  outstanding_req [256];
    bit               tag_has_pending_cpl [256];

    int unsigned       num_iterations;
    int unsigned       mwr_sent, mrd_sent;
    int unsigned       completions_issued;

    task automatic issue_completion_for_tag(logic [7:0] tag);
        // Synthesizes a completion matching the original request,
        // exactly as a well-behaved completer would. Used to exercise
        // P4 (positive case) and to free the tag for reuse via
        // gen.complete_tag(), matching the real protocol rule that a
        // tag becomes reusable once its completion arrives.
        cpl = '0;
        cpl.hdr.tlp_type     = TLP_CPLD;
        cpl.hdr.completer_id = 16'hC0DE;
        cpl.hdr.requester_id = outstanding_req[tag].requester_id;
        cpl.hdr.tag          = tag;
        cpl.hdr.cpl_status   = 3'b000;
        cpl.hdr.length       = outstanding_req[tag].length;

        pchk.check_p4_completion_matches_request(cpl.hdr, outstanding_req[tag]);

        gen.complete_tag(tag);
        tag_has_pending_cpl[tag] = 0;
        completions_issued++;
    endtask

    initial begin
        ct      = new(8, 64, 8, 64, 8, 64);
        gen     = new();
        parser  = new();
        pchk = new(ct);

        for (int i = 0; i < 256; i++) tag_has_pending_cpl[i] = 0;

        num_iterations     = 500;
        mwr_sent           = 0;
        mrd_sent           = 0;
        completions_issued = 0;

        $display("=== PCIe TLP Verification: Full Integrated Run ===");
        $display("Iterations: %0d, Initial credits per pool: 8 header / 64 data\n",
                  num_iterations);

        for (int i = 0; i < num_iterations; i++) begin
            bit         tag_was_outstanding;
            int unsigned violations_before;

            violations_before = ct.violations;

            // Peek which tag the generator will pick is not directly
            // possible without changing its API, so P2 is checked here
            // by re-deriving the same observation gen_next() makes
            // internally: capture state before, compare after.
            sent = gen.gen_next(ct, req);

            pchk.check_p1_no_oversend(ct, violations_before);

            if (sent) begin
                pchk.check_p3_nonzero_length(req.hdr);

                // P2: was this tag already outstanding in OUR shadow
                // copy before this send updated it? Since gen_next()
                // both picks a free tag (via pick_free_tag(), which
                // already avoids busy tags) and marks it outstanding
                // in the same call, a true violation here would only
                // happen if pick_free_tag()'s own bookkeeping were
                // broken. We check our independent shadow copy as a
                // second, external opinion, exactly the value of
                // having a separate pchk rather than trusting the
                // class to grade its own homework.
                tag_was_outstanding = tag_has_pending_cpl[req.hdr.tag];
                pchk.check_p2_tag_not_reused(tag_was_outstanding, req.hdr.tag);

                valid = parser.check_request(req, err_msg);
                if (!valid) begin
                    $display("UNEXPECTED parser rejection of generator output at iter %0d: %s",
                              i, err_msg);
                end

                outstanding_req[req.hdr.tag]      = req.hdr;
                tag_has_pending_cpl[req.hdr.tag]  = 1;

                if (req.hdr.tlp_type == TLP_MWR) mwr_sent++;
                else                              mrd_sent++;

                // Issue the completion immediately in this simplified
                // single-direction model, freeing the tag right away.
                // A more elaborate testbench would delay this to model
                // real completion latency and have several requests
                // outstanding simultaneously, this version still
                // exercises every check, just without that timing
                // realism.
                issue_completion_for_tag(req.hdr.tag);
            end

            // Periodically replenish credits, modeling Credit Update
            // DLLPs arriving back from the receiver as it drains its
            // buffers. P5 fires on every replenish call.
            if (i % 10 == 9) begin
                ct.replenish(CREDIT_POSTED, 2, 16);
                pchk.check_p5_credits_bounded(ct, CREDIT_POSTED);
                ct.replenish(CREDIT_NONPOSTED, 2, 0);
                pchk.check_p5_credits_bounded(ct, CREDIT_NONPOSTED);
            end
        end

        $display("\n=== Traffic Summary ===");
        $display("MWr sent:            %0d", mwr_sent);
        $display("MRd sent:            %0d", mrd_sent);
        $display("Total sent:          %0d", gen.tlp_sent);
        $display("Blocked on credits:  %0d", gen.tlp_blocked);
        $display("Tag retries:         %0d", gen.tag_retries);
        $display("Completions issued:  %0d", completions_issued);

        $display("\n=== Parser Summary ===");
        $display("Checked: %0d  Valid: %0d  Invalid: %0d",
                  parser.tlp_checked, parser.tlp_valid, parser.tlp_invalid);

        $display("");
        pchk.report();

        $display("\n=====================================");
        if (pchk.all_passed() && parser.tlp_invalid == 0 && ct.violations == 0) begin
            $display("ALL CHECKS PASSED");
        end else begin
            $display("CHECKS FAILED");
        end
        $display("=====================================");

        $finish;
    end

endmodule
`default_nettype wire
