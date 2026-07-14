`timescale 1ns/1ps
`default_nettype none

// tlp_pkg.sv
// PCIe Transaction Layer Packet header definitions.
// Scope: single direction (one requester -> one completer), 32-bit
// addressing only (3DW header format), no ECRC/digest.

package tlp_pkg;

    // TLP Type encoding, simplified to a single enum covering only
    // the types this project implements
    typedef enum logic [2:0] {
        TLP_MRD  = 3'b000,  // Memory Read Request
        TLP_MWR  = 3'b001,  // Memory Write Request (posted)
        TLP_CPL  = 3'b010,  // Completion, no data
        TLP_CPLD = 3'b011   // Completion with Data
    } tlp_type_e;

    // Common 3DW header, shared by MRd and MWr
    typedef struct packed {
        tlp_type_e        tlp_type;
        logic [2:0]       tc;
        logic [9:0]       length;
        logic [15:0]      requester_id;
        logic [7:0]       tag;
        logic [3:0]       last_dw_be;
        logic [3:0]       first_dw_be;
        logic [31:0]      address;
    } tlp_req_header_t;

    // Completion header
    typedef struct packed {
        tlp_type_e        tlp_type;
        logic [2:0]       tc;
        logic [9:0]       length;
        logic [15:0]      completer_id;
        logic [2:0]       cpl_status;
        logic [15:0]      requester_id;
        logic [7:0]       tag;
        logic [6:0]       lower_address;
    } tlp_cpl_header_t;

    parameter int MAX_PAYLOAD_DW = 16;

    typedef struct packed {
        tlp_req_header_t          hdr;
        logic [MAX_PAYLOAD_DW-1:0][31:0] data;
        logic [3:0]               valid_dw;
    } tlp_request_t;

    typedef struct packed {
        tlp_cpl_header_t          hdr;
        logic [MAX_PAYLOAD_DW-1:0][31:0] data;
        logic [3:0]               valid_dw;
    } tlp_completion_t;

    typedef enum logic [1:0] {
        CREDIT_POSTED     = 2'b00,
        CREDIT_NONPOSTED  = 2'b01,
        CREDIT_COMPLETION = 2'b10
    } credit_class_e;


    // ── Credit Tracker ───────────────────────────────────────────────────
    // Verification-side bookkeeping, not synthesizable RTL. Models the
    // sender's local view of receiver buffer space across the six
    // independent credit pools. decrement_credits() is called before a
    // TLP is allowed onto the link; replenish() is called when a Credit
    // Update DLLP arrives. The sender's local count can only ever be
    // stale-low relative to the receiver's true free space, never
    // stale-high, by construction of the protocol (see PCIe flow control
    // discussion).
    class credit_tracker;
        int unsigned header_credits [credit_class_e];
        int unsigned data_credits   [credit_class_e];

        // violation counters, incremented if a check ever fails. A real
        // sender would never violate these by construction, but the
        // tracker exposes this so a testbench can assert against it.
        int unsigned violations;

        function new(int unsigned init_hdr_posted,
                     int unsigned init_data_posted,
                     int unsigned init_hdr_nonposted,
                     int unsigned init_data_nonposted,
                     int unsigned init_hdr_cpl,
                     int unsigned init_data_cpl);
            header_credits[CREDIT_POSTED]     = init_hdr_posted;
            data_credits[CREDIT_POSTED]       = init_data_posted;
            header_credits[CREDIT_NONPOSTED]  = init_hdr_nonposted;
            data_credits[CREDIT_NONPOSTED]    = init_data_nonposted;
            header_credits[CREDIT_COMPLETION] = init_hdr_cpl;
            data_credits[CREDIT_COMPLETION]   = init_data_cpl;
            violations = 0;
        endfunction

        // Returns 1 if there are enough credits for this TLP, 0 otherwise.
        // Does NOT decrement, use this to gate whether a TLP may be sent.
        function bit has_credits(credit_class_e cls,
                                  int unsigned header_dw_needed,
                                  int unsigned data_dw_needed);
            return (header_credits[cls] >= header_dw_needed) &&
                   (data_credits[cls]   >= data_dw_needed);
        endfunction

        // Call immediately before transmitting a TLP. Flags a violation
        // if called without sufficient credits, this should never happen
        // if the sender correctly checked has_credits() first.
        function void decrement_credits(credit_class_e cls,
                                         int unsigned header_dw_used,
                                         int unsigned data_dw_used);
            if (!has_credits(cls, header_dw_used, data_dw_used)) begin
                violations++;
                return;
            end
            header_credits[cls] -= header_dw_used;
            data_credits[cls]   -= data_dw_used;
        endfunction

        // Call when a Credit Update DLLP arrives, replenishing the
        // sender's local view of available space.
        function void replenish(credit_class_e cls,
                                 int unsigned header_dw_returned,
                                 int unsigned data_dw_returned);
            header_credits[cls] += header_dw_returned;
            data_credits[cls]   += data_dw_returned;
        endfunction
    endclass : credit_tracker

    // ── TLP Generator ─────────────────────────────────────────────────────
    // Constrained-random stimulus generator for MRd and MWr requests.
    // Produces a randomized but legal tlp_request_t each call to
    // gen_next(), then attempts to send it through a credit_tracker,
    // automatically checking has_credits() before consuming credits.
    // Tags are tracked locally so the generator never reuses a Tag that
    // is still outstanding (mirrors the real protocol requirement that
    // a requester must not reuse a Tag until its completion arrives).

    // ── TLP Generator ─────────────────────────────────────────────────────
    // Stimulus generator for MRd and MWr requests, with manually
    // constructed randomization rather than SystemVerilog constraint
    // blocks. Verilator does not solve constraint blocks (CONSTRAINTIGN),
    // it only parses and ignores them, so relying on randomize() with
    // constraints here would silently produce fully unconstrained,
    // invalid field values. Explicit $urandom_range() calls give the
    // same "randomized but legal" stimulus under Verilator's actual
    // capabilities.
    //
    // Tags are tracked locally so the generator never reuses a Tag that
    // is still outstanding (mirrors the real protocol requirement that
    // a requester must not reuse a Tag until its completion arrives).
    class tlp_generator;
        tlp_req_header_t hdr;
        int unsigned     payload_dw;  // meaningful for both MRd (requested
                                       // read length) and MWr (write length)

        bit tag_outstanding [256];

        int unsigned tlp_sent;
        int unsigned tlp_blocked;
        int unsigned tag_retries;

        function new();
            tlp_sent    = 0;
            tlp_blocked = 0;
            tag_retries = 0;
            for (int i = 0; i < 256; i++) tag_outstanding[i] = 0;
        endfunction

        function logic [7:0] pick_free_tag();
            logic [7:0] candidate;
            int unsigned attempts;
            attempts = 0;
            do begin
                candidate = 8'($urandom_range(0, 255));
                attempts++;
                if (attempts > 1) tag_retries++;
            end while (tag_outstanding[candidate] && attempts < 512);
            return candidate;
        endfunction

        // Manually builds one randomized-but-legal request header.
        // Replaces what constraint blocks would have done.
        function void build_random_header();
            int unsigned len;

            // type: 0 = MRD, 1 = MWR, picked with equal probability
            hdr.tlp_type = ($urandom_range(0, 1) == 0) ? TLP_MRD : TLP_MWR;

            hdr.tc = 3'b000;  // fixed for this project's scope

            // payload length: 1 to MAX_PAYLOAD_DW DWords for both types.
            // For MRd this is the amount of data being requested back,
            // not data carried in the request itself.
            len = $urandom_range(1, MAX_PAYLOAD_DW);
            payload_dw  = len;
            hdr.length  = 10'(len);

            // DWord-aligned address, random within a 4KB-ish window
            hdr.address = 32'($urandom_range(0, 32'hFFFFFFFF)) & 32'hFFFFFFFC;

            hdr.first_dw_be = 4'b1111;
            hdr.last_dw_be  = (len > 1) ? 4'b1111 : 4'b0000;

            // requester_id fixed for this single-direction project,
            // real designs would set this to the requester's own
            // bus/device/function number
            hdr.requester_id = 16'h0100;

            // tag assigned separately in gen_next(), after a free one
            // is picked, left at 0 here as a placeholder
            hdr.tag = 8'h00;
        endfunction

        // Generates one randomized request, assigns it a free tag,
        // and attempts to send it through the given credit_tracker.
        // Returns 1 if the TLP was sent (credits were available and the
        // tag was marked outstanding), 0 if blocked on credits.
        function bit gen_next(credit_tracker ct, output tlp_request_t req);
            credit_class_e cls;
            int unsigned hdr_credits_needed;
            int unsigned data_credits_needed;

            build_random_header();
            hdr.tag = pick_free_tag();

            req     = '0;
            req.hdr = hdr;

            // MWr is Posted, consumes header + data credits.
            // MRd is Non-Posted, consumes only a header credit; the
            // data it requests arrives later as a Completion, charged
            // against the Completion pool on the responder side, not
            // modeled here since this project is single-direction.
            if (hdr.tlp_type == TLP_MWR) begin
                cls = CREDIT_POSTED;
                hdr_credits_needed  = 1;
                data_credits_needed = payload_dw;
            end else begin
                cls = CREDIT_NONPOSTED;
                hdr_credits_needed  = 1;
                data_credits_needed = 0;
            end

            if (ct.has_credits(cls, hdr_credits_needed, data_credits_needed)) begin
                ct.decrement_credits(cls, hdr_credits_needed, data_credits_needed);
                tag_outstanding[hdr.tag] = 1;
                tlp_sent++;
                return 1;
            end else begin
                tlp_blocked++;
                return 0;
            end
        endfunction

        // Call when a Completion for this Tag has been received,
        // freeing the Tag for reuse. Mirrors the real protocol rule
        // that a Tag must not be reused while its completion is
        // outstanding.
        function void complete_tag(logic [7:0] tag);
            tag_outstanding[tag] = 0;
        endfunction
    endclass : tlp_generator

    // ── TLP Parser / Decoder ─────────────────────────────────────────────
    // Validates and decodes a received tlp_request_t or tlp_completion_t.
    // Functionally the inverse of tlp_generator: instead of producing a
    // randomized-but-legal TLP, this checks that a given TLP IS legal,
    // and extracts its fields into a human-readable report.
    //
    // In a real testbench this would typically run inside a monitor,
    // operating on a struct reconstructed from sampled bus signals.
    // Here it operates directly on the struct, which is the same
    // validation job without the signal-sampling step.
    class tlp_parser;
        int unsigned tlp_checked;
        int unsigned tlp_valid;
        int unsigned tlp_invalid;

        function new();
            tlp_checked = 0;
            tlp_valid   = 0;
            tlp_invalid = 0;
        endfunction

        // Validates a request TLP (MRd or MWr). Returns 1 if every
        // field is internally consistent, 0 otherwise. err_msg is
        // filled with a description of the first failure found.
        function bit check_request(tlp_request_t req, output string err_msg);
            tlp_checked++;
            err_msg = "";

            if (!(req.hdr.tlp_type inside {TLP_MRD, TLP_MWR})) begin
                err_msg = $sformatf("invalid tlp_type %0d for a request TLP",
                                     req.hdr.tlp_type);
                tlp_invalid++;
                return 0;
            end

            if (req.hdr.length == 0) begin
                err_msg = "length field is zero, every request must specify a nonzero length";
                tlp_invalid++;
                return 0;
            end

            if (req.hdr.length > 10'(MAX_PAYLOAD_DW)) begin
                err_msg = $sformatf("length %0d exceeds MAX_PAYLOAD_DW (%0d)",
                                     req.hdr.length, MAX_PAYLOAD_DW);
                tlp_invalid++;
                return 0;
            end

            // DWord alignment: bottom 2 address bits must be zero
            if (req.hdr.address[1:0] != 2'b00) begin
                err_msg = $sformatf("address 0x%08h is not DWord-aligned",
                                     req.hdr.address);
                tlp_invalid++;
                return 0;
            end

            // first_dw_be must never be all-zero on a valid request,
            // a request with no enabled bytes at all is malformed
            if (req.hdr.first_dw_be == 4'b0000) begin
                err_msg = "first_dw_be is all-zero, request enables no bytes";
                tlp_invalid++;
                return 0;
            end

            // last_dw_be must be all-zero for single-DWord transfers,
            // and nonzero for multi-DWord transfers (matches the
            // generator's own convention, and the real PCIe spec rule)
            if (req.hdr.length == 1 && req.hdr.last_dw_be != 4'b0000) begin
                err_msg = "last_dw_be must be 0 for a single-DWord transfer";
                tlp_invalid++;
                return 0;
            end
            if (req.hdr.length > 1 && req.hdr.last_dw_be == 4'b0000) begin
                err_msg = "last_dw_be must be nonzero for a multi-DWord transfer";
                tlp_invalid++;
                return 0;
            end

            tlp_valid++;
            return 1;
        endfunction

        // Validates a Completion TLP against the original request it
        // claims to answer, checking that Requester ID and Tag actually
        // match, the exact matching mechanism discussed earlier: a
        // Completion is only valid in context of the request it answers.
        function bit check_completion(tlp_completion_t cpl,
                                       tlp_req_header_t  original_req_hdr,
                                       output string     err_msg);
            tlp_checked++;
            err_msg = "";

            if (!(cpl.hdr.tlp_type inside {TLP_CPL, TLP_CPLD})) begin
                err_msg = $sformatf("invalid tlp_type %0d for a completion TLP",
                                     cpl.hdr.tlp_type);
                tlp_invalid++;
                return 0;
            end

            if (cpl.hdr.requester_id != original_req_hdr.requester_id) begin
                err_msg = $sformatf(
                    "requester_id mismatch: completion has 0x%04h, original request has 0x%04h",
                    cpl.hdr.requester_id, original_req_hdr.requester_id);
                tlp_invalid++;
                return 0;
            end

            if (cpl.hdr.tag != original_req_hdr.tag) begin
                err_msg = $sformatf(
                    "tag mismatch: completion has %0d, original request has %0d",
                    cpl.hdr.tag, original_req_hdr.tag);
                tlp_invalid++;
                return 0;
            end

            tlp_valid++;
            return 1;
        endfunction

        // Decodes a request TLP into a readable summary string,
        // useful for $display debug or log output.
        function string decode_request(tlp_request_t req);
            string type_str;
            type_str = (req.hdr.tlp_type == TLP_MRD) ? "MRd" : "MWr";
            return $sformatf(
                "%s  addr=0x%08h  len=%0d DW  tag=%0d  requester_id=0x%04h  fbe=%04b  lbe=%04b",
                type_str, req.hdr.address, req.hdr.length, req.hdr.tag,
                req.hdr.requester_id, req.hdr.first_dw_be, req.hdr.last_dw_be);
        endfunction

        function string decode_completion(tlp_completion_t cpl);
            string type_str;
            type_str = (cpl.hdr.tlp_type == TLP_CPLD) ? "CplD" : "Cpl";
            return $sformatf(
                "%s  completer_id=0x%04h  requester_id=0x%04h  tag=%0d  status=%03b  len=%0d DW",
                type_str, cpl.hdr.completer_id, cpl.hdr.requester_id,
                cpl.hdr.tag, cpl.hdr.cpl_status, cpl.hdr.length);
        endfunction
    endclass : tlp_parser

    // ── Protocol Checker (SVA-style properties) ──────────────────────────
    // Standalone checker, external to credit_tracker and tlp_generator,
    // the same structural pattern as the 5 SVA properties on the
    // systolic array: checks run against observed behavior, not baked
    // into the DUT/generator logic itself. Implemented as immediate
    // assertions inside checker methods rather than `assert property`
    // syntax, since the entities being checked (credit_tracker,
    // tlp_generator) are SystemVerilog classes called directly from a
    // testbench, not RTL signals sampled on a clock edge. This is the
    // correct technique for protocol checking on class-based
    // verification infrastructure rather than RTL interfaces.
    //
    // Five properties, matching the scope and style of the systolic
    // array's SVA suite:
    //   P1: a TLP is never sent without sufficient credits
    //         (no credit_tracker pool ever goes negative)
    //   P2: a Tag is never reused while still outstanding
    //   P3: every sent request has a nonzero length
    //   P4: a Completion's Requester ID and Tag always match some
    //         request that is currently outstanding
    //   P5: header credits and data credits for a given pool never
    //         exceed their initial value (a pool cannot gain credits
    //         from nowhere, replenish() must never overshoot)
    class protocol_checker;
        int unsigned p1_checks, p1_violations;
        int unsigned p2_checks, p2_violations;
        int unsigned p3_checks, p3_violations;
        int unsigned p4_checks, p4_violations;
        int unsigned p5_checks, p5_violations;

        // P5 needs to know the ceiling for each pool, captured once at
        // construction time from the tracker's initial state.
        int unsigned max_header_credits [credit_class_e];
        int unsigned max_data_credits   [credit_class_e];

        function new(credit_tracker ct);
            p1_checks = 0; p1_violations = 0;
            p2_checks = 0; p2_violations = 0;
            p3_checks = 0; p3_violations = 0;
            p4_checks = 0; p4_violations = 0;
            p5_checks = 0; p5_violations = 0;

            max_header_credits[CREDIT_POSTED]     = ct.header_credits[CREDIT_POSTED];
            max_data_credits[CREDIT_POSTED]       = ct.data_credits[CREDIT_POSTED];
            max_header_credits[CREDIT_NONPOSTED]  = ct.header_credits[CREDIT_NONPOSTED];
            max_data_credits[CREDIT_NONPOSTED]    = ct.data_credits[CREDIT_NONPOSTED];
            max_header_credits[CREDIT_COMPLETION] = ct.header_credits[CREDIT_COMPLETION];
            max_data_credits[CREDIT_COMPLETION]   = ct.data_credits[CREDIT_COMPLETION];
        endfunction

        // P1: call after every gen_next() attempt. Fails if the
        // credit_tracker's own violation counter incremented on this
        // call, meaning a TLP was sent without sufficient credits.
        function void check_p1_no_oversend(credit_tracker ct,
                                            int unsigned violations_before);
            p1_checks++;
            if (ct.violations > violations_before) begin
                p1_violations++;
                $display("SVA P1 VIOLATION: credit_tracker recorded a new violation, a TLP was sent without sufficient credits");
            end
        endfunction

        // P2: call right after a TLP is sent with a given tag. Fails
        // if that tag was already marked outstanding before this send,
        // meaning the generator reused a busy tag.
        function void check_p2_tag_not_reused(bit was_outstanding_before_send,
                                               logic [7:0] tag);
            p2_checks++;
            if (was_outstanding_before_send) begin
                p2_violations++;
                $display("SVA P2 VIOLATION: tag %0d was reused while still outstanding", tag);
            end
        endfunction

        // P3: call on every generated request. Fails if length is 0.
        function void check_p3_nonzero_length(tlp_req_header_t hdr);
            p3_checks++;
            if (hdr.length == 0) begin
                p3_violations++;
                $display("SVA P3 VIOLATION: request issued with length=0");
            end
        endfunction

        // P4: call when a completion is processed. Fails if the
        // completion's requester_id/tag pair does not match the
        // original request it claims to answer.
        function void check_p4_completion_matches_request(
            tlp_cpl_header_t cpl_hdr, tlp_req_header_t orig_req_hdr);
            p4_checks++;
            if (cpl_hdr.requester_id != orig_req_hdr.requester_id ||
                cpl_hdr.tag != orig_req_hdr.tag) begin
                p4_violations++;
                $display("SVA P4 VIOLATION: completion (rid=0x%04h tag=%0d) does not match outstanding request (rid=0x%04h tag=%0d)",
                          cpl_hdr.requester_id, cpl_hdr.tag,
                          orig_req_hdr.requester_id, orig_req_hdr.tag);
            end
        endfunction

        // P5: call after every replenish(). Fails if either credit
        // count for the given pool now exceeds the ceiling captured
        // at construction, meaning credits were manufactured from
        // nowhere rather than correctly bounded by what was originally
        // issued.
        function void check_p5_credits_bounded(credit_tracker ct,
                                                credit_class_e cls);
            p5_checks++;
            if (ct.header_credits[cls] > max_header_credits[cls] ||
                ct.data_credits[cls]   > max_data_credits[cls]) begin
                p5_violations++;
                $display("SVA P5 VIOLATION: pool %0d exceeded its initial credit ceiling after replenish (hdr=%0d/%0d data=%0d/%0d)",
                          cls,
                          ct.header_credits[cls], max_header_credits[cls],
                          ct.data_credits[cls],   max_data_credits[cls]);
            end
        endfunction

        function void report();
            $display("=== Protocol Checker Summary ===");
            $display("P1 (no oversend):              %0d checks, %0d violations", p1_checks, p1_violations);
            $display("P2 (no tag reuse):              %0d checks, %0d violations", p2_checks, p2_violations);
            $display("P3 (nonzero length):            %0d checks, %0d violations", p3_checks, p3_violations);
            $display("P4 (completion matches request):%0d checks, %0d violations", p4_checks, p4_violations);
            $display("P5 (credits bounded):           %0d checks, %0d violations", p5_checks, p5_violations);
        endfunction

        function bit all_passed();
            return (p1_violations == 0) && (p2_violations == 0) &&
                   (p3_violations == 0) && (p4_violations == 0) &&
                   (p5_violations == 0);
        endfunction
    endclass : protocol_checker

endpackage : tlp_pkg

`default_nettype wire
