# KIRK ROM analysis: TRNG host path

Input:
- filename: `kirk.bin` (provided in the conversation)
- size: 16,384 bytes
- SHA-256: `f928da1c5d06bc023db71d63927c44982b02cd78f294f40d452bdfecad9b91c8`

Repository definitions used:
- `ProximaV/kirk/cfg/kirk.cfg`
- `zecoxao/startrekdec/startrekdec/isa.py` and decoder/lifter design

No PSPDev Wiki material was used.

## TRNG register definitions from `cfg/kirk.cfg`

- `TRNG_CTRL` = `0xE0001100`; 0 initializes, 1 starts a sample.
- `TRNG_STATUS` = `0xE0001104`; ready status bit 0.
- `TRNG_MODE` = `0xE0001108`; `0x100` selects 256-bit output.
- `TRNG_OUT0` = `0xE000110C`; 16 bytes.
- `TRNG_OUT1` = `0xE000111C`; 16 bytes.
- WFE event mask = `0x100000`.

## Host command dispatcher

At ROM `0x00D8` onward, the dispatcher compares `PSP_KIRK_CMD` against supported command values. The `0x0F` branch reaches `0x20CC`.

Relevant dispatcher branch:
- `0x00E4`: compare host command against `0x0F`.
- `0x00EC`: branch to `0x01B0` when equal.
- `0x01B0`: call `0x20CC`.

## Command 0x0F handler at ROM 0x20CC

The following is a hand-decoded instruction listing for the TRNG-sensitive portion:

```asm
20CC  call   0x1A94          ; check host interface status
20D0  bnz    0x2194          ; reject if status check fails
20D4  bitset [0xE0003FFC],0  ; mark service busy
20D8  mov32  [0xE0003808],[0xE00038C4] ; host source -> DMA addr
20DC  store  [0xE000380C],0x1C ; 28-byte request
20E4  call   0x1AFC          ; DMA host -> KIRK DMA_BUF
20E8  addi   [0xE0003844],1  ; increment counter word
20F0  addc   [0xE0003840],0  ; propagate carry
2108  mov32  [0xE0003FE8],[0xE0003840]
210C  mov32  [0xE0003FEC],[0xE0003844]
2110  mov32  [0xE000108C],[0xE0003848] ; load seed into PRNG XKEY
2114  mov128 [0xE0001090],[0xE000384C]
2118  store  [0xE0001108],0x100 ; 256-bit TRNG sample
2120  setmode[0xE0001100],1    ; start TRNG
2124  intr   0x100,0           ; wait for TRNG event
2128  store  [0xE0000CCC],0x20 ; SHA1 input = 32 bytes
2130  mov32  [0xE0000CD0],[0xE000110C]
2134  mov32  [0xE0000CD0],[0xE0001110]
2138  mov32  [0xE0000CD0],[0xE0001114]
213C  mov32  [0xE0000CD0],[0xE0001118]
2140  mov32  [0xE0000CD0],[0xE000111C]
2144  mov32  [0xE0000CD0],[0xE0001120]
2148  mov32  [0xE0000CD0],[0xE0001124]
214C  mov32  [0xE0000CD0],[0xE0001128]
2150  intr   0x004,0          ; wait for SHA1
2154  xora   [0xE000108C],[0xE0000CD4] ; mix digest into XKEY
2158  xora   [0xE0001090],[0xE0000CD8]
215C  xora   [0xE0001094],[0xE0000CDC]
2160  xora   [0xE0001098],[0xE0000CE0]
2164  xora   [0xE000109C],[0xE0000CE4]
2168  store  [0xE0001088],3   ; PRNG engine update mode
2170  call   0x21A0           ; AES/PRNG state update
2174  mov32  [0xE0003848],[0xE000108C]
2178  mov128 [0xE000384C],[0xE0001090]
217C  mov32  [0xE0003808],[0xE00038C8] ; host destination
2180  call   0x1AEC           ; DMA KIRK -> host, 28 bytes
2184  store  [0xE00038CC],0    ; result success
218C  store  [0xE0003888],1   ; host phase complete
2194  ret
```

This establishes that the host command's output is TRNG-conditioned state, not the raw 32-byte TRNG register sample.

## Raw sample routine

ROM `0x26C4`:

```asm
26C4  store  [0xE0001108],0x100
26CC  setmode[0xE0001100],1
26D0  intr   0x100,0
26D4  mov128 [0xE0003F00],[0xE000110C]
26D8  mov128 [0xE0003F10],[0xE000111C]
26DC  ret
```

A control-flow cross-reference of the supplied ROM found one call site for this raw sample routine: ROM `0x224C`, within the power-on FIPS self-test routine beginning at `0x2228`. The raw 32 bytes are copied into KIRK-private workspace (`R0..R7`), not DMA'd to PSP host memory.

## Conclusion

For an unmodified retail KIRK ROM, host command `0x0F` is the normal host-visible operation that actually samples the physical TRNG. It returns a 20-byte updated seed/state, after KIRK has conditioned the 256-bit sample. The ROM's raw 32-byte register sample helper is used by the FIPS self-test and has no discovered host command that returns those raw bytes.

The EBOOT therefore uses command `0x0F`, and records only the 20-byte result from each successful operation.
