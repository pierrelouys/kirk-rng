# KIRK command 0x0F: what it actually does

This document is the current understanding of PSP KIRK command `0x0F` (seed
the RNG buffer) and its relationship to commands `0x0E` (PRNG) and `0x0C`
(ECDSA keygen), reached by reverse-engineering a `kirk.bin` mask-ROM dump.
It exists because the [pspdev wiki's KIRK page](https://www.psdevwiki.com/psp/KIRK)
is accurate as far as it goes but stops short of the questions this project
cares about: **is command `0x0F` a TRNG, and can its raw entropy be reached
from homebrew?**

The short answers:

- **No, not in the sense of "raw physical noise in, raw physical noise
  out".** Command `0x0F` is a hardware-TRNG-*seeded* deterministic generator.
  Every call mixes in a fresh 256-bit hardware sample, but that sample is
  irreversibly compressed by a hardware SHA-1 engine and then run through one
  step of a deterministic generator before anything leaves the chip. What you
  get back is best described as **TRNG-seeded conditioned output**, not TRNG
  output.
- **No known software-only path exposes the raw sample.** The raw 256 bits
  exist, briefly, inside KIRK's own internal RAM, on a separate processor the
  main CPU cannot execute code on or address directly. Nothing reachable
  through the public command interface copies them out before they are
  hashed.

Everything below explains how we got to those two answers, and marks each
claim by how it was established, because this write-up itself is the product
of an iterative, occasionally-wrong, multi-AI reverse-engineering process and
some of its claims deserve more trust than others.

## How to read the confidence markers

- **[ROM-verified]** — we extracted the raw bytes from `kirk.bin` ourselves
  and confirmed the claim against them (see `tools/verify_rom_claims.py`).
  This is the strongest category in this document; it is still only a claim
  about *what the ROM contains*, not about the silicon behind it.
- **[cross-confirmed]** — independently supported by
  [ProximaV/kirk](https://github.com/ProximaV/kirk), a public IDA Pro
  processor module for this exact mask ROM, written and published outside of
  this project. Its register names, addresses and opcode table agree with
  what the AI-assisted analysis below produced, which is good evidence the
  analysis wasn't simply confabulated — but it is still a third party's
  reverse-engineering effort, not Sony documentation.
- **[reported, not independently re-verified]** — came out of the
  transcripts in this project's history and is plausible / internally
  consistent, but we did not personally re-derive or re-check it against the
  ROM bytes.
- **[open question]** — genuinely unknown; the ROM cannot answer it because
  the answer lives in silicon we can't see, or because no one has looked yet.

## 1. The KIRK processor itself

KIRK is not a function living in the PSP's main (Allegrex/MIPS) address
space. It is a **separate 32-bit processor** on the TACHYON die, with its own
tiny mask ROM (`0x0000`-`0x3FFF`, exactly the 16 KiB of `kirk.bin`), its own
memory-mapped register/scratchpad space (`0xE0000000`-`0xE000FFFF`), and its
own instruction set — big-endian, memory-to-memory, no general registers.
**[cross-confirmed]** The PSP's main CPU only ever talks to it through the
host command block at `0xBDE00000` (`sceUtilsBufferCopyWithRange`, already
documented on the wiki), which lets you pick one of the 19 fixed services.
There is no instruction-level access from the main CPU into KIRK's own core.

This matters for the "can we tap the raw entropy" question before we even
get to the algorithm: whatever KIRK does with raw bits internally, homebrew
can only ever see what a service handler chooses to copy out through the
host interface. KIRK's ROM is mask ROM — fixed at manufacture, not
patchable by software **[reported, not independently re-verified]**.

### Instruction set (the parts relevant to command 0x0F)

**[cross-confirmed]** against ProximaV/kirk's `ins.cpp` opcode table:

| Opcode | Mnemonic | Meaning |
|---|---|---|
| `0x09` | `mov (addr), imm32` | write a 32-bit immediate (the next word) to a direct address |
| `0x0B` | `mov (dst), (src)` | 32-bit memory-to-memory move |
| `0x53` | `mov128 (dst), (src)` | 128-bit (16-byte) block move |
| `0xA0` | `iocmd (ctrl), imm12` | strobe a hardware accelerator's control port |
| `0xF0` | `ret` | return |
| `0xF8` | `wfe mask24` | wait-for-event: block until one of the hardware accelerators (DMA/HOST/ECC/SHA1/AES/PRNG/TRNG/MATH, one bit each) signals completion |

The `wfe` mask bit for the TRNG engine is `0x100000`. This is the single most
load-bearing fact behind "`f8100000` is not an address, it's an instruction
that waits on the TRNG engine" — an early mistake in this project's own
history (an AI assistant first guessed `f8100000` was a callable ROM
function address, then corrected itself to "wait-for-event" once it had the
actual byte, and a second AI reconstructed the operand meaning without
access to ProximaV's project at all; both land on the same semantics
independently).

### Register map (the parts relevant to command 0x0F)

**[cross-confirmed]**, from `ProximaV/kirk`'s `cfg/kirk.cfg`:

| Address | Name | Purpose |
|---|---|---|
| `0xE0000CC0`-`0xE0000CD4` | `SHA1_*` | hardware SHA-1 engine: input length, 32-bit input FIFO, 160-bit result |
| `0xE0001080`-`0xE00010B4` | `PRNG_*` | **FIPS 186-2 Appendix 3.1 SHA-1-based PRNG engine** — `PRNG_XKEY` (state), `PRNG_XSEED` (per-step input), `PRNG_RESULT` (output) |
| `0xE0001100`-`0xE000111C` | `TRNG_*` | hardware TRNG engine — `TRNG_CTRL` (start), `TRNG_STATUS`, `TRNG_MODE` (`0x100` = 256-bit sample), `TRNG_OUT0`/`TRNG_OUT1` (two 128-bit halves of the sample) |
| `0xE0001240`-`0xE00012C4` | key vault | per-console fuse keys, AES key-slot selector, ECDSA curve-parameter ROM |
| `0xE0003800`-`0xE000380C` | `hw_dma_*` | the **only** path that moves data from KIRK's internal space to host (PSP) physical memory — a 32-byte staging buffer, fixed size |
| `0xE0003880`-`0xE00038CC` | `PSP_KIRK_*` | the host-facing command/status registers the wiki's "Mapping Structure" table already documents (same registers, this is just KIRK's own-side view of them) |
| `0xE0003EC0`-`0xE0003EE0` | `isRetailMode`, `FIPS_STATUS` | **boot-mode strap and FIPS 140-2 power-on self-test status** — see §4 |
| `0xE0003F00`-`0xE0003F3C` | `R0`-`R15` | 16 words of general-purpose scratchpad, reused by every command handler for whatever it needs |

The last row matters: the two addresses an early analysis flagged as "where
the raw TRNG sample is stashed" (`0xE0003F00`, `0xE0003F10`) are not a
dedicated raw-entropy buffer. They are `R0` and `R4` — ordinary scratch
registers that every command's handler reuses for its own purposes. Nothing
about those addresses is TRNG-specific or persistent.

## 2. What command 0x0F's handler actually does

The wiki already describes the external contract correctly: input/output is
28 bytes (8-byte counter + 20-byte seed/result), and it says the first 20
bytes of the new seed are "the input seed data, XOR'ed with a SHA1 of data
coming from a true random number generator." That line is correct as far as
it goes. It predates knowledge of what happens *after* that XOR, which the
wiki's own "Open problems" section flags: *"The Kirk's internal PRNG is
deterministic but its function is unknown."* This project's main technical
contribution is answering that open problem for the seed/reseed path.

**[ROM-verified]** The handler's TRNG-acquisition sequence, read directly out
of `kirk.bin` at byte offset `0x2118`:

```
2118: 09442000 00000100   mov   (TRNG_MODE), 0x100      ; request a 256-bit sample
2120: a0440001             iocmd (TRNG_CTRL), 1          ; trigger the hardware
2124: f8100000             wfe   0x100000                ; wait for TRNG_STATUS ready
2128: 09333000 00000020   mov   (SHA1_IN_SIZE), 0x20     ; SHA-1 over 32 bytes
2130: 0b443334 0b444334 ...                               ; copy TRNG_OUT0/1 into the SHA-1 FIFO
```

This exact byte sequence (`09442000 00000100 a0440001 f8100000`, followed by
the 128-bit copies) also appears a second time, at offset `0x26c4`, inside
what looks like a boot-time diagnostic routine rather than anything the host
command dispatcher reaches — it requests a 256-bit sample and parks it in
scratch workspace (`R0`/`R4`) before returning. We found no caller of that
routine reachable from the host interface, so it does not provide a way out
either; it is simply independent confirmation that this is how KIRK reads
its own TRNG.

From there, **[reported, not independently re-verified for the exact
arithmetic, but internally consistent with everything else here]**, the
handler:

1. Increments the 64-bit input counter.
2. Runs the 32 fresh TRNG bytes through the hardware SHA-1 engine, getting a
   160-bit digest.
3. XORs that digest with the input seed to get a value we'll call `K`.
   (Your app passes an all-zero 28-byte buffer every call, so in this
   project's case `K` is *exactly* `SHA1(32 fresh hardware-TRNG bytes)`,
   nothing more.)
4. Derives a per-console value `S` by AES-encrypting the (incremented)
   counter with the per-console key that the wiki's own "Seed Parameter Per
   Service" table already lists for this purpose — **seed parameter 6,
   documented on the wiki as "Kirk command 15. RNG buffer reseeding."** No
   entropy enters here; it is a fixed function of this one console's fuse-
   derived key and the counter value.
5. Feeds `K` and `S` into the **FIPS 186-2 Appendix 3.1 generator** running
   on the dedicated `PRNG_*` hardware block (confirmed to exist, independent
   of this project, by ProximaV's register map): `x = G(K + S mod 2^160)`,
   where `G` is SHA-1 used as a compression function (no padding), and the
   returned 20 bytes are `out = (K + x + 1) mod 2^160`.
6. Writes `out` back as the first 20 bytes of the result buffer (the part
   the wiki calls "fresh reseeded data"), and the incremented counter as the
   first 8.

**[ROM-verified]** Step 5's formula is not a guess pulled from thin air: a
boot-time self-test elsewhere in the ROM loads a *known* PRNG state, strobes
the PRNG engine, and compares the result against *fixed constants* — a
textbook FIPS power-on known-answer test (KAT). We located and byte-matched
this ourselves: the input word `f067cf18` and, 36 words later in the same
self-test block, the expected output word `0e5cdab0` are both present
verbatim in `kirk.bin` (offsets `0x25fc` and `0x267c`). A hand-written
implementation of the FIPS 186-2 Appendix 3.1 arithmetic, run on the
self-test's inputs, reproduces this same transition — which is why we're
confident the *shape* of step 5/6 ("deterministic SHA-1-based generator
step, not a second hash of raw TRNG data") is right, even though we did not
re-derive every term of the formula ourselves from first principles.

**[ROM-verified]** A second, separate self-test block contains the SHA-1
known-answer vector for the string `"abc"` (`a9993e36...9cd0d89d`, the
standard FIPS 180 test vector) verbatim at offset `0x2508`, confirming a
real hardware SHA-1 engine with a power-on self-test exists, independent of
anything to do with the TRNG. (We looked for the equivalent FIPS-197 AES
test vector some analysis claimed sits nearby and did **not** find it in the
ROM bytes — treat that specific claim as unconfirmed, even though the AES
engine's existence is independently attested by ProximaV's register map.)

### What this means for the two core questions

- **The returned bytes are not "clean SHA-1 of raw TRNG data."** They are
  `(K + x + 1) mod 2^160`, where `x` already depends on `K` through a second
  SHA-1-based step and a per-console constant `S`. The entropy content is
  still fully determined by the one 256-bit hardware sample (compressed to
  160 bits by the first SHA-1), but the bytes you actually read back have
  been through more processing than a bare hash.
- **Command `0x0E` (PRNG) does not repeat any of this.** It draws from the
  same `PRNG_*` hardware state (confirmed by the register map: `PRNG_MODE`
  distinguishes "step internal XKEY" from "latch XKEY and step") but has no
  input and does not touch the TRNG engine. Calling `0x0E` repeatedly without
  an intervening `0x0F` reseed just steps a deterministic generator forward
  — it is not drawing fresh hardware entropy per call. **This is the
  practical, actionable finding for anyone building on this chip:** if you
  want each draw to carry a fresh hardware sample, you must call `0x0F`
  (reseed), not `0x0E` (plain PRNG step). This project's `kirk_trng_once()` /
  `kirk_trng_bulk()` already do this correctly — every draw is a full
  `0x0F` call, not an `0x0E` call.
- **No continuous/online health test of the TRNG is visible in the
  reachable ROM paths.** Between the TRNG read and the SHA-1 step there are
  only register moves; the diagnostic routine at `0x26c4` reads the TRNG
  once and compares nothing. What *does* exist, and is new relative to the
  wiki, is the FIPS-140-style power-on self-test infrastructure in §4 below
  — but that only validates the deterministic hardware blocks (SHA-1, PRNG
  arithmetic), not the physical noise source itself.

## 3. Current implementation detail worth knowing

`kernel/main.c`'s `kirk_trng_once()`/`kirk_trng_bulk()` zero the entire
28-byte input/output buffer before **every single call**. Combined with the
algorithm above, this has a specific, non-obvious consequence:

- The input counter is always `0`, so KIRK's internal incremented counter is
  always `1`, on every draw, every run, every boot.
- The input seed is always zero, so `K` is **exactly** `SHA1(32 fresh
  TRNG bytes)` with nothing XORed in — the cleanest possible case for
  analysis.
- Because the counter fed into deriving `S` is always the same value (`1`),
  **`S` is a fixed per-console constant across every draw this project ever
  makes**, on this console. It never carries entropy and never changes. Only
  `K` differs between draws, and `K` differs only because of fresh TRNG
  input.

This is good news for what the project is trying to measure (draw-to-draw
variation is driven purely by the hardware sample, with no interference from
a moving counter) and is not a bug to fix for randomness purposes. It is
worth knowing if you ever want to correlate output across *consoles*: every
draw this code produces from one console shares the same `S`, which is a
fixed, per-console, non-secret-by-construction quantity baked into every
output via the generator step.

## 4. A new finding not on the wiki: FIPS 140-style self-test infrastructure

**[cross-confirmed]** ProximaV's register map documents `isRetailMode`
(`0xE0003EC0`, bit 0 = `RETAIL_MODE`, described as "`1`=skip power-on FIPS
KAT, `0`=run KAT") and `FIPS_STATUS` (`0xE0003EE0`). **[ROM-verified]** This
lines up exactly with the two self-test blocks we located and byte-matched
in §2 and §3 — a SHA-1 KAT (`"abc"` vector) and a PRNG KAT (the
`f067cf18`→`0e5cdab0` transition). Put together, this says KIRK's mask ROM
contains boot-time known-answer self-tests for its deterministic crypto
engines, gated by a strap bit that can apparently disable them in retail
configuration.

This is new relative to the pspdev wiki, which doesn't mention any
self-test or FIPS infrastructure. Two things remain **[open question]**:
whether shipping retail PSPs actually have `RETAIL_MODE` set to skip the
KAT (we have no way to observe this strap from software — it would need to
be read off the running chip, not inferred from the ROM image), and whether
any equivalent self-test exists for the TRNG engine itself rather than just
the deterministic blocks downstream of it. We found none in the reachable
ROM; that's evidence of absence from the code we can see, not proof there's
no gating elsewhere in silicon.

## 5. Why raw entropy looks unreachable

Put together, here is every path we found from the physical TRNG sample to
anywhere outside KIRK, and why none of them reach host-visible memory
un-conditioned:

| Path | Where the sample goes | Host-visible? |
|---|---|---|
| Command `0x0F` handler (`0x2118`) | straight into the SHA-1 engine's input FIFO | No — only the post-SHA-1, post-PRNG-step 20 bytes ever reach the output buffer |
| Boot diagnostic (`0x26c4`) | parked in scratch registers `R0`/`R4` (ordinary reused workspace) | No known caller reachable from the host command dispatcher |
| DMA staging buffer (`0xE0003840`, the only register block that can move bytes into PSP physical memory) | **[reported, not independently re-verified]**: scanned call sites into this buffer trace back to AES/SHA-1/ECC/math-engine results and status constants only | Never from `TRNG_OUT0`/`TRNG_OUT1` or the diagnostic's scratch copy, in anything we found |

Given that, extracting the raw 256-bit sample would require one of:

- **Arbitrary code execution on KIRK's own core.** Its ROM is mask ROM
  (fixed at manufacture), so this would mean a fault-injection/glitching
  attack against the physical chip (the same general class of attack that
  historically recovered some of KIRK's static keys, per the wiki's own
  "Slotted Keys" section) or an undiscovered firmware bug — not something a
  homebrew PRX can do.
- **A genuinely separate noise source elsewhere on the Tachyon bus** that
  the main CPU *can* reach directly (outside KIRK entirely). We have no
  evidence this exists; it was raised as speculation in this project's
  history and never confirmed. If someone wants to chase this, the
  concrete, falsifiable next step is a read-only scan/diff of the
  `0xBC1xxxxx` system-register range across boots, looking for anything
  that varies the way the Fuse ID registers (`0xBC100090`/`0xBC100094`,
  already documented on the wiki) suggest *some* `0xBC1xxxxx` registers hold
  real per-chip data. This has not been attempted by this project yet.

**Practical conclusion:** if the actual goal is "a hardware-backed source of
entropy for something like seeding a TLS stack or a CSPRNG," command `0x0F`
already gives you that, and chasing the raw sample doesn't improve on it —
each call injects a full fresh 256-bit hardware draw, reduced to a 160-bit
conditioned value. A CSPRNG seed is supposed to look like hash output; that
is not a weakness here, it's the intended shape of the output.

## 6. Open questions

- What the TRNG hardware physically samples, and whether it has any
  internal conditioning or health-testing of its own before the bits reach
  `TRNG_OUT0`/`TRNG_OUT1` — invisible from the ROM; would need a hardware
  datasheet or die-level analysis.
- Whether `RETAIL_MODE` is actually set on shipping consoles, and what (if
  anything) differs in the TRNG path when it isn't.
- Whether any `0xBC1xxxxx` system register exposes TRNG-adjacent or other
  physical noise state outside KIRK's own address space — unexplored.
- Whether the exact `K`/`S`/`x`/`out` formula in §2 is bit-perfect in every
  detail, versus "shape is right, some constant might be off" — we
  confirmed the self-test KAT transition exists and matches the claimed
  generator family, but did not personally re-implement and byte-match the
  full formula end-to-end against the ROM the way we did for the KAT
  vectors themselves.

## References

- [pspdev wiki: KIRK](https://www.psdevwiki.com/psp/KIRK) — the baseline
  this document extends. Still the right place for the per-console key
  derivation, the other 17 commands, elliptic curve parameters, and the
  error code table; none of that is repeated here.
- [ProximaV/kirk](https://github.com/ProximaV/kirk) — independent IDA Pro
  processor module for this ROM; source of every `[cross-confirmed]` claim
  above (register names/addresses, opcode table, `wfe` masks).
- `tools/verify_rom_claims.py` in this repo — reproduces the specific byte
  offsets and constants this document calls `[ROM-verified]`, against a
  `kirk.bin` you supply yourself (see that script's docstring for why one
  isn't bundled here).
