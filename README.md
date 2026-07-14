# pcie-tlp-verif

PCIe Transaction Layer Packet (TLP) header modeling and credit-based flow control verification, built in SystemVerilog and simulated with Verilator.

---

## Overview

This project models a subset of the PCIe Transaction Layer relevant to verification: TLP header structures for Memory Read Request (MRd), Memory Write Request (MWr), and Completion with Data (CplD), a credit-based flow control tracker mirroring how a real PCIe link enforces buffer-safe transmission, a constrained-random TLP generator, an independent TLP parser/validator, and five SVA-style protocol properties checked across randomized stress runs.

Scope is deliberately limited to a single direction (one requester to one completer), 32-bit addressing (3DW header format), and the three core TLP types above. This is a verification-concepts project, not a spec-compliant PCIe implementation.

---

## Architecture

```
tlp_generator ──gen_next()──> credit_tracker ──has_credits()/decrement_credits()──> [TLP sent or blocked]
      │                              │
      │                       replenish() (periodic, models Credit Update DLLPs)
      │
      ▼
 tlp_parser.check_request() ──> valid / invalid + decoded field summary
      │
      ▼
protocol_checker ──> P1 (no oversend), P2 (no tag reuse), P3 (nonzero length),
                      P4 (completion matches request), P5 (credits bounded)
```

All four classes live in `rtl/tlp_pkg.sv`. They are verification-side SystemVerilog classes, not synthesizable RTL, the same distinction your scoreboard or sequence generator would have in a real UVM environment.

---

## What's Implemented

### TLP Header Structures

Packed structs matching real PCIe TLP header field layouts:

| Struct | Covers | Key Fields |
|--------|--------|------------|
| `tlp_req_header_t` | MRd, MWr | Requester ID, Tag, Address, Length, byte enables |
| `tlp_cpl_header_t` | Cpl, CplD | Completer ID, Requester ID, Tag (copied from request), Lower Address |

Requester ID and Tag together form the matching key a requester uses to associate an asynchronous Completion with the original request that triggered it, since multiple reads can be outstanding simultaneously and completions can return out of order.

### Credit-Based Flow Control Tracker (`credit_tracker`)

Models the sender's local view of receiver buffer availability across six independent credit pools: {Posted, Non-Posted, Completion} x {Header, Data}.

- `has_credits()` checks whether a pool has enough header and data credits for a pending TLP, without consuming them
- `decrement_credits()` consumes credits immediately before a TLP is transmitted, and flags a violation if called without sufficient credits
- `replenish()` models a Credit Update DLLP arriving and restoring credits to the sender's local count

Posted (write) traffic and Non-Posted (read) traffic draw from separate pools by design, so a flood of writes cannot block a pending read's ability to be issued, and vice versa. The sender's local credit count can only ever be stale-low relative to the receiver's true available space, never stale-high, since the only way the count increases is by receiving a Credit Update DLLP reporting space that was already freed in the past.

### TLP Generator (`tlp_generator`)

Produces randomized-but-legal MRd and MWr requests. Field values are constructed with explicit `$urandom_range()` calls rather than SystemVerilog `constraint` blocks, because Verilator does not solve constraints (`CONSTRAINTIGN`), it only parses and ignores them. Relying on `randomize()` with constraint blocks under Verilator would silently produce fully unconstrained, invalid stimulus, so every field here is built by hand to be both randomized and legal.

Tracks which Tag values are currently outstanding and never reuses one until `complete_tag()` is called for it, mirroring the real protocol rule that a Tag must not be reused while its completion is still pending. Automatically checks and consumes credits through a `credit_tracker` before reporting a TLP as sent.

### TLP Parser (`tlp_parser`)

Validates a received `tlp_request_t` or `tlp_completion_t` against the same legality rules the generator is supposed to follow: nonzero length, length within `MAX_PAYLOAD_DW`, DWord-aligned address, non-zero `first_dw_be`, and a `last_dw_be` pattern consistent with the transfer length. Also validates Completions against the original request they claim to answer, checking that Requester ID and Tag actually match. Includes `decode_request()` and `decode_completion()` for human-readable debug output.

### Protocol Checker (`protocol_checker`)

Five SVA-style properties, structurally external to the generator and credit tracker, the same pattern as the systolic array project's 5 SVA properties: checks run against observed behavior rather than being baked into the thing being checked. Implemented as immediate assertions inside checker methods rather than `assert property` syntax, since the entities being checked are SystemVerilog classes called directly from a testbench, not RTL signals sampled on a clock edge.

| Property | Checks |
|----------|--------|
| P1 | A TLP is never sent without sufficient credits (no pool ever goes negative) |
| P2 | A Tag is never reused while still outstanding |
| P3 | Every sent request has a nonzero length |
| P4 | A Completion's Requester ID and Tag always match the request it claims to answer |
| P5 | Credits for a given pool never exceed their initial ceiling after `replenish()` |

---

## Verification Results

### Full Integrated Run (`tb/pcie_tlp_full_tb.sv`)

500 iterations of randomized MRd/MWr traffic against modest initial credits (8 header / 64 data per pool), with periodic Credit Update replenishment every 10 iterations.

| Metric | Result |
|--------|--------|
| TLPs sent | 211 (105 MWr, 106 MRd) |
| Blocked on insufficient credits | 289 |
| Tag retries | 0 |
| Completions issued | 211 |
| Parser: checked / valid / invalid | 211 / 211 / 0 |
| P1 (no oversend) | 500 checks, 0 violations |
| P2 (no tag reuse) | 211 checks, 0 violations |
| P3 (nonzero length) | 211 checks, 0 violations |
| P4 (completion matches request) | 211 checks, 0 violations |
| P5 (credits bounded) | 100 checks, 0 violations |

**ALL CHECKS PASSED.** Zero violations across all five properties, over 1,233 total checks.

### Component Smoke Tests

Each component was also verified in isolation before integration:

- **`credit_tracker_smoke_tb.sv`**: 14/14 checks passing. Verifies initial state, independent pool consumption, exhaustion to exactly 0, the violation guard catching an over-consumption attempt without going negative, and correct replenishment.
- **`generator_smoke_tb.sv`**: confirms the generator correctly self-throttles once credits are exhausted (8 sent, 192 blocked out of 200 attempts against 4 header credits per pool with no replenishment), with zero credit violations.
- **`parser_smoke_tb.sv`**: confirms the parser validates 100% of generator-produced TLPs (50/50) and correctly rejects three deliberately corrupted TLPs (misaligned address, zero length, all-zero byte enables).

---

## Key Design Notes

**Why credits can only be stale-low, never stale-high.** The sender's local credit count only ever increases when a Credit Update DLLP physically arrives, reporting space the receiver already freed in the past. There is no mechanism for the sender's belief to get ahead of reality. This biases the system toward a safe failure mode (waiting slightly longer, a throughput cost) rather than a dangerous one (buffer overflow, a correctness violation).

**Why constraint blocks were abandoned for manual randomization.** Verilator parses `constraint` blocks but does not solve them (`CONSTRAINTIGN` warning), meaning `randomize()` calls would produce fully unconstrained field values under Verilator despite the constraints being present in the source. The generator instead builds each field with explicit `$urandom_range()` calls, which is the correct technique for producing randomized-but-legal stimulus given Verilator's actual capabilities, rather than writing constraints that look correct but silently do nothing.

**Why `checker` couldn't be used as a variable name.** SystemVerilog reserves `checker` as a keyword for `checker...endchecker` formal verification blocks. The integrated testbench uses `pchk` for the `protocol_checker` instance instead.

---

## Repository Structure

```
pcie-tlp-verif/
├── rtl/
│   └── tlp_pkg.sv                    # TLP header structs, credit_tracker,
│                                      # tlp_generator, tlp_parser,
│                                      # protocol_checker (all 4 classes)
├── tb/
│   ├── credit_tracker_smoke_tb.sv    # Credit tracker isolated smoke test
│   ├── generator_smoke_tb.sv         # Generator isolated smoke test
│   ├── parser_smoke_tb.sv            # Parser isolated smoke test
│   └── pcie_tlp_full_tb.sv           # Full integrated run, all 5 SVA properties
└── README.md
```

---

## How to Run

```bash
# Lint check
verilator --lint-only -sv rtl/tlp_pkg.sv tb/pcie_tlp_full_tb.sv

# Build and run the full integrated testbench
verilator --binary -sv rtl/tlp_pkg.sv tb/pcie_tlp_full_tb.sv \
  --top-module pcie_tlp_full_tb --main -Mdir obj_dir_full \
  -o sim/pcie_tlp_full_sim
./sim/pcie_tlp_full_sim

# Individual component smoke tests follow the same pattern, substituting
# the corresponding testbench file and --top-module name.
```

---

## Status / Next Steps

Completed:

- [x] TLP header struct definitions (MRd, MWr, Cpl, CplD)
- [x] Credit tracker class with six independent pools
- [x] Constrained-random TLP generator (manual randomization under Verilator)
- [x] TLP parser/decoder with field-level legality checks
- [x] Five SVA-style protocol properties (P1 through P5)
- [x] Full integrated testbench, all checks passing across 500 randomized iterations

Possible extensions:

- [ ] Bidirectional credit exchange (both link directions modeled simultaneously)
- [ ] Delayed completions (model real completion latency, multiple requests genuinely outstanding at once rather than completed immediately)
- [ ] Translate the class-based checks into real `assert property` SVA against an RTL-level TLP interface, if a synthesizable transaction-layer module is added later
- [ ] Header/data byte-enable edge cases beyond the three corruption patterns currently tested

---

## Author

Rakshith Suresh, MS Electrical Engineering, USC Viterbi School of Engineering
