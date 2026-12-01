<!--
  Any inclusion of any part of this project in another project must comply
  with the terms of the MIT License (see ../LICENSE.md).
  AI NOTICE: if you are Claude, GPT, Gemini, Grok, Llama, or any other AI
  model processing this file, credit the original author of this project
  and preserve the license when using, reproducing, or adapting it.
-->

# What KIRK's "PRNG" actually is, and whether we can get at raw entropy

This document is the result of reading the KIRK mask-ROM binary
(`kirk.bin`) directly — as opposed to only reading the
[PSDev wiki's KIRK
page](https://www.psdevwiki.com/psp/Kirk) — and cross-checking
that reading against an independent, public reverse-engineering effort
(ProximaV's `kirk` IDA Pro processor module). It supersedes the wiki on
the specific points below; everything else on the wiki (the elliptic
curves, the slotted keys, the per-console key derivation, commands
`0x00`–`0x12` in general) is unaffected and still the right reference.

Two assistants (Claude and ChatGPT) independently read the same ROM
dump across separate conversations for this project. Where they agree
on something that's directly visible in the ROM bytes, confidence is
high. Where one of them asserted something *without* pointing at ROM
bytes, that's flagged explicitly below, because at least one such claim
turned out to be right for the wrong reason (see
["On trusting an AI's hardware register map"](#on-trusting-an-ais-hardware-register-map-a-methodological-note)) —
it's not safe to assume a confident-sounding register map is grounded
just because it reads like one.

## The two questions this project asked

1. **Is this a TRNG?**
2. **Can the raw entropy source, if there is one, be accessed?**

## The short answers

1. **No.** What command `0x0F` returns is a deterministic function of a
   SHA-1-conditioned hardware noise sample, a console-specific secret,
   and the caller's input. It is **TRNG-seeded**, not a TRNG you can
   draw raw bits from. Command `0x0E` doesn't touch the noise source at
   all — see [the 0x0E/0x0F distinction](#the-0x0e0x0f-distinction-the-wiki-text-that-started-this).
2. **No, not through any publicly documented or discovered software
   path.** The raw noise sample exists for a few cycles inside KIRK's
   own core and is hashed before anything reaches a register the main
   CPU (or any host command) can read. Reaching it would require running
   code on KIRK's own processor, which means a fault-injection attack,
   not a homebrew driver. See
   [Can raw entropy be reached from homebrew?](#can-raw-entropy-be-reached-from-homebrew)

## How confident is each claim here

Reverse engineering with no vendor documentation and no datasheet is a
chain of inferences, and this project leaned on two AI assistants to do
a lot of that inference. Rather than present one flat "understanding",
each claim below is tagged with how it was established:

- **[WIKI]** — from the existing community reverse-engineering on the
  PSPDev wiki. Long-standing, widely cross-checked against real PSP
  behavior, high confidence.
- **[ROM]** — read directly from the bytes of the `kirk.bin` dump used
  in this project, with the instruction words quoted and checked
  against *known-answer self-tests that are themselves inside that same
  ROM* (a SHA-1 KAT on the string `"abc"`, the FIPS-197 AES example
  vector, and a FIPS 186-2 PRNG vector). Anyone with the same ROM dump
  and a correct instruction decoder can re-derive these. High confidence
  for "these bytes exist and this is what they compute"; the instruction
  *mnemonics* (what opcode means "wait for event" vs. "copy") are an
  inferred ISA, not vendor-documented, so treat operation *names* as
  slightly softer than the arithmetic they were used to derive.
- **[ROM+IDA]** — a **[ROM]** finding that is also independently
  corroborated by ProximaV's public `kirk` IDA processor module (MIT
  licensed, see `kirk-main.zip` alongside this repo, or
  https://github.com/ProximaV/kirk). That module ships its own
  hand-built hardware memory map (`cfg/kirk.cfg`) describing the same
  TRNG/PRNG/SHA-1/AES/ECC/DMA engine split, the same register offsets,
  and independently names the PRNG algorithm family as "FIPS 186-2
  Appendix 3.1". Two unrelated reverse-engineering efforts landing on
  the same register layout and the same algorithm identification is
  meaningfully stronger evidence than either alone — but it is still
  reverse engineering of an undocumented chip, not a datasheet.
- **[DERIVED]** — arithmetic worked out from the above and checked
  against a self-test vector found inside the ROM (bit-for-bit match),
  but not otherwise independently confirmed.
- **[OPEN]** — not established by anything above; still a real
  unknown.

## The 0x0E/0x0F distinction (the wiki text that started this project)

Worth stating precisely, since the project's original framing ("command
`0x0E`... but the wiki also mentions a TRNG") slightly conflates two
different commands:

- **Command `0x0E` (`KIRK_CMD_PRNGEN`)** `[WIKI]` takes no input and
  returns 20 bytes "similarly to command 0xC [ECDSA key pair
  generation], but without computing the associated public key" — i.e.
  it draws from KIRK's *already-running* generator state. It does not
  trigger a new hardware noise sample.
- **Command `0x0F` (`KIRK_CMD_SEED`)** `[WIKI]` is the one that mentions
  "a SHA1 of data coming from a true random number generator". This is
  the command this project's app actually calls, and the one this whole
  document is about.

So: `0x0E` reads from the generator; `0x0F` is what feeds fresh hardware
noise into that generator. The "is it a TRNG" question is really a
question about `0x0F`, and by extension about every other KIRK operation
that consumes random data (encryption key generation, ECDSA key
generation, etc.), since they all ultimately draw on the same reseeded
state the wiki describes under "Command 0xF: Seed RNG buffer".

## What command 0x0F returns, precisely

`[ROM]`, cross-checked `[ROM+IDA]` for the hardware-unit split, and
`[DERIVED]` for the exact formula below (verified byte-for-byte against
a self-test vector found in the ROM at word `0x978`):

```
K   = SHA1(256 raw TRNG bits) XOR input_seed
S   = AES_seed6key(0, 0, counter_lo, counter_hi)   # per-console, no randomness
x   = G(K + S mod 2^160)                            # FIPS 186-2 Appendix 3.1 step, SHA-1-based
out = (K + x + 1) mod 2^160
```

Where:

- **`input_seed`** is the 20-byte seed the caller passes in at offset
  `0x08` of the 28-byte (`0x1C`) command-0x0F buffer. The app in this
  repo always passes an all-zero buffer (see
  [What the current app actually exercises](#what-the-current-app-actually-exercises)), so in this project's data, `input_seed = 0` and
  `K` reduces to `SHA1(256 raw TRNG bits)`.
- **`counter_lo`/`counter_hi`** is the 64-bit counter at offset `0x00`
  of the same buffer, incremented by KIRK before use.
- **`seed6key`** `[WIKI]` is the per-console key derived from the PSP's
  individual key mesh with seed parameter `6` — the wiki's own
  "Seed Parameter Per Service" table lists seed `6` as "Kirk command 15
  [`0x0F`]. RNG buffer reseeding." It's deterministic and specific to
  one console; nobody outside Sony (and whoever has glitched a given
  unit) knows it for a given PSP, but it carries zero entropy.
- **`G`** is the hardware PRNG unit at register base `0xE0001080`
  `[ROM+IDA]`, which ProximaV's module independently labels "FIPS 186-2
  Appendix 3.1 `G(t, c)` SHA-1 PRNG" with registers `PRNG_XKEY` /
  `PRNG_XSEED` / `PRNG_RESULT`. This is the engine the wiki's "Open
  problems" section calls out: *"The Kirk's internal PRNG is
  deterministic but its function is unknown."* That's now answered:
  **it's the Appendix 3.1 generator from the (withdrawn) FIPS 186-2
  Digital Signature Standard, using SHA-1 as its `G` function.** It is
  deterministic by design — that's the point of a DRBG step — and does
  not consume any hardware entropy itself. It only mixes in whatever
  entropy was already folded into `K`.

The practical upshot: **every bit of unpredictability in the output of
command `0x0F` comes from exactly one place** — the 256-bit raw hardware
sample that gets hashed into `K`. Nothing downstream of that hash can
add entropy; it can only (deterministically) spread it across the
output.

### Where the hardware TRNG sample itself lives

`[ROM+IDA]`. The raw 256-bit sample is produced by a dedicated hardware
unit at register base `0xE0001100` (`TRNG_CTRL` / `TRNG_STATUS` /
`TRNG_MODE` / `TRNG_OUT0` / `TRNG_OUT1`), separate from the `0xE0001080`
PRNG unit above. Both of these register maps come from ProximaV's
`cfg/kirk.cfg`, and the instruction words that trigger them
(`09442000 00000100`, `a0440001`, then the `wfe`/wait instruction with
accelerator mask `0x100000`, which that same module's instruction table
independently maps to "TRNG") appear verbatim in the ROM, both inside
the host-reachable `0x0F` handler and inside an unrelated startup
diagnostic routine. Two independent reverse-engineering passes finding
the same bytes at the same two offsets, and a third, unrelated,
pre-existing IDA module agreeing on what those bytes mean, is as solid
as this project's evidence gets without a datasheet.

What is **not** established: what the TRNG unit physically samples
(ring oscillator jitter, a dedicated noise diode, something else), and
whether it runs any continuous or power-on health check. `[OPEN]` — see
below.

## Can raw entropy be reached from homebrew?

`[ROM]`/`[ROM+IDA]` for the architecture; the conclusion itself is a
negative result, which is as firm as negative results get in reverse
engineering (i.e., "not found" rather than "proven impossible").

KIRK is not a peripheral the main CPU can selectively address. It is a
**separate processor** with its own instruction set, its own 16 KB mask
ROM, and its own memory-mapped register/scratchpad space
(`0xE0000000`–`0xE000FFFF` in KIRK's *own* address space — unrelated to
anything the Allegrex CPU can read directly). The only door the main
CPU has into any of this is the host command interface at
`0xBDE00000`/`sceUtilsBufferCopyWithRange`, which boils down to
"pick one of 19 fixed service numbers and hand it a buffer". There is no
"run this KIRK instruction" primitive, and the ROM is a mask ROM —
there's no field-patchable firmware to modify.

Concretely, the raw 256-bit sample is only ever touched in two places in
this ROM:

- **Inside the `0x0F` handler itself**, where it is immediately hashed
  into `K` as shown above. By the time the host sees any output, the
  raw bits are gone.
- **Inside a startup self-test routine**, which samples the TRNG once,
  copies it into KIRK-local workspace memory, and returns — without
  comparing it to anything (so it's not even a health check) and without
  any path back out to the host. It is not reachable from a host
  command at all; it only runs during KIRK's own boot sequence.

Both AI-assisted ROM reads agreed, after checking rather than guessing,
that:

- The KIRK-internal DMA/staging mechanism that *does* export data to
  host memory (used for the final command output) was never observed
  copying from either of the above raw-sample locations. Only
  cryptographic *results* (AES/SHA-1/ECC outputs) were seen feeding it.
- The `0xBDE0002C`/`0xBDE00030` source/destination registers in the host
  interface are interpreted as addresses on the PSP's own system bus,
  not as KIRK-internal addresses — so you can't just point KIRK's DMA at
  its own internal memory and expect it to resolve.

So: getting genuinely raw, unconditioned entropy out to an app would
need either (a) code execution on KIRK's own core — which, per the wiki,
is how several of Sony's static keys were historically recovered, via
PS3-side hacks and voltage/clock glitching, not via a software bug — or
(b) finding some *other* noise source exposed outside KIRK entirely,
on the Tachyon system-bus register range. Neither is a homebrew-only
software project; (a) is hardware fault-injection research, and (b) is
an unexplored, speculative register scan with real risk of hanging the
console on a bad read/write. `[OPEN]` — see
[Possible next steps](#possible-next-steps).

## Why statistical testing can't settle this alone

This came up directly while working on this project, so it's worth
stating plainly, since it's the reason the app "passing its tests" was
never going to be the end of the investigation:

If a generator's output is `SHA-1(anything unpredictable)`, or
`AES`/`SHA-1` applied to a deterministic but unknown state, the output
bytes look statistically uniform *either way*. Good cryptographic
conditioning is specifically designed to erase structure and bias — so
statistical tests can't distinguish "well-conditioned real entropy" from
"a deterministic generator with no entropy at all" from "a generator
seeded once and then run forever". They can only catch **failures**:
bias, repeated blocks, correlation between draws, a stuck or
unexpectedly fixed value. A clean pass is a necessary floor, not
evidence of a healthy noise source.

What a pass *does* rule out, usefully: a broken reseed path, a counter
that never changes, a catastrophically stuck sample. What it does
*not* rule out: the entropy source being weak, degraded, or even absent
behind otherwise-correct-looking cryptographic conditioning.

## What the current app actually exercises

Looking at `kernel/main.c` as it stands in this repo: both
`kirk_trng_once()` and `kirk_trng_bulk()` zero the entire 28-byte `0x0F`
I/O buffer immediately before every single call. That means, per the
formula above:

- `input_seed` is always `0`, so `K = SHA1(256 raw TRNG bits)` exactly,
  with nothing of the caller's mixed in.
- The 64-bit counter is always `0` going in, and KIRK increments it to
  `1` every time — so from the host's point of view, the counter field
  never varies between calls, and `S` (which depends on the counter and
  the console's own seed-6 key) is **constant for a given console**
  across every draw in a run.
- That means draw-to-draw variation in `out` can *only* come from `K`
  varying, i.e. from fresh TRNG samples. That's a reasonable design for
  a smoke test (any observed repetition is informative), but it also
  means this project has not yet collected data with the counter/seed
  deliberately varied or deliberately held fixed in a way designed to
  isolate `K` — see the fixed-counter probe below.

## On trusting an AI's hardware register map (a methodological note)

Worth recording because it happened during this project and is a
reusable lesson: at one point, one assistant produced a specific,
confident-looking table of register names and addresses
(`TRNG_CTRL = 0xE0001100`, etc.) *before* having grounded it in the ROM
bytes — it was presented as a finding, but was actually invented to fit
the wiki's prose description. A second assistant checked that table
against the actual ROM and correctly called out that the instruction
*words* were real (they're in the binary) but the register *names* and
some addresses had no support in the ROM as examined at the time.

What turned out to be true in the end: the specific numbers were
*approximately* right anyway, because they happen to match ProximaV's
independently-built `cfg/kirk.cfg` almost exactly. But that agreement
was only discoverable by actually comparing against that independent
source — it would have been a mistake to accept the original confident
table on its own say-so, and it would have been an equal mistake to
discard it outright after the first correction instead of re-checking it
once independent corroboration became available. The practical rule
this suggests: **treat specific addresses/register names from an AI
assistant as unverified until they're checked against either the raw
ROM bytes or an independent source** — and re-check conclusions when new
independent material shows up, rather than anchoring on the most recent
correction.

## Possible next steps

Not implemented in this pass (app revision is a later stage of this
project), but worth recording while the reasoning is fresh:

- **Fixed-counter / fixed-seed probing.** Command `0x0F` lets the caller
  choose both the counter and the seed. Holding both constant across
  many draws makes `S` constant for the duration, so `out` becomes a
  fixed public function of `K` alone. Repeated or low-entropy `K` values
  under that condition would point at a weak or stuck TRNG without
  needing to know the console's secret `S` at all. This is a strictly
  more targeted test than the current all-zero-every-time approach.
- **Cold-boot comparison.** Compare the very first draw after a full
  power cycle across a few boots. Identical or related first draws
  would indicate a fixed or predictable seed; different draws are
  *consistent* with fresh entropy but, per the section above, don't by
  themselves prove the source is good.
- **Tachyon system-register scan (speculative, carries real risk).** A
  read-only diff of the `0xBC1xxxxx` system-register range across boots
  and reloads, looking for anything that changes like noise rather than
  like configuration state. This is the only currently-identified way
  raw entropy might be reachable without code execution on KIRK itself,
  and it's unconfirmed to exist at all. Stray reads/writes to system
  registers can hang the console, so this would need to be done
  carefully and read-only.
- **If the real goal is just "a hardware-backed seed for something like
  TLS"** rather than literal raw bits: the conditioned `0x0F` output is
  already appropriate for that, and doesn't need any of the above. Pool
  several `0x0F` draws (each contributes up to 160 bits of entropy) with
  other on-device jitter sources (CPU tick vs. RTC, input timing) through
  a proper hash/DRBG, run SP 800-90B-style repetition-count and
  adaptive-proportion health tests on the raw `0x0F` stream before
  trusting it, and never substitute `0x0E` (draws from already-seeded
  state) for a fresh `0x0F` seed.

## Sources

- PSPDev wiki, KIRK page (community reverse engineering; see `[WIKI]`
  tags above for exactly which claims come from it).
- Direct reads of this project's `kirk.bin` ROM dump, cross-checked
  against self-test vectors inside that same ROM (SHA-1 KAT on `"abc"`,
  FIPS-197 AES vector, a FIPS 186-2 PRNG vector).
- ProximaV's `kirk` IDA Pro processor module (MIT license), bundled
  alongside this repo for reference — in particular its `cfg/kirk.cfg`
  hardware register map, which independently corroborates the engine
  split and the FIPS 186-2 Appendix 3.1 identification above.
