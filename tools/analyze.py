#!/usr/bin/env python3
"""
Offline analysis of kirk-trng-runNN.bin files collected by the PSP app.

File format: 32-byte header ("KIRKTRN1", u32 run, u32 record size (28),
u32 planned draws, 12 reserved), then N records of 28 bytes:
8-byte counter field + 20 random bytes, exactly as returned by KIRK cmd 0x0F.

Usage:
  analyze.py run01.bin [run02.bin ...]
  analyze.py --make-synthetic KIND OUT.bin [--draws N]   (self-test data)
      KIND: urandom | biased | lcg | repeat

What this can and cannot show: statistical tests can REJECT randomness (bias,
structure, repetition, shared state across boots); they cannot prove a source
is physically random, because output of a good cryptographic PRNG is
statistically indistinguishable from true randomness.  The cross-run checks
(do two launches/boots ever produce the same data?) are the part that speaks
to seeding/entropy rather than just statistics.
"""
import sys, math, zlib, bz2, lzma, struct, collections, argparse, os
import numpy as np
from scipy import stats, special

HDR = 32
REC = 28
RND_OFF, RND_LEN = 8, 20

def load(path):
    raw = open(path, 'rb').read()
    if raw[:8] != b'KIRKTRN1':
        raise SystemExit(f"{path}: bad magic")
    run, recsz, planned = struct.unpack_from('<III', raw, 8)
    if recsz != REC:
        raise SystemExit(f"{path}: unexpected record size {recsz}")
    body = raw[HDR:]
    n = len(body) // REC
    extra = len(body) - n * REC
    arr = np.frombuffer(body[:n * REC], dtype=np.uint8).reshape(n, REC)
    return dict(path=path, run=run, planned=planned, n=n, trailing=extra, arr=arr)

class Report:
    def __init__(self):
        self.p = []          # (name, p-value) for the global verdict
        self.flags = []
    def line(self, s=''):
        print(s)
    def test(self, name, pval, detail=''):
        pval = float(pval)
        self.p.append((name, pval))
        mark = ''
        if pval < 1e-4:
            mark = '  <-- FAIL'
            self.flags.append(name)
        elif pval < 1e-2:
            mark = '  <-- suspicious'
        print(f"  {name:<44s} p={pval:<10.4g}{detail}{mark}")

def bits_of(b):
    return np.unpackbits(b.reshape(-1))

# ---- NIST SP 800-22 style tests on a bit array --------------------------
def t_monobit(bits):
    n = bits.size
    s = abs(int(bits.sum()) * 2 - n) / math.sqrt(n)
    return math.erfc(s / math.sqrt(2))

def t_block_freq(bits, M=128):
    N = bits.size // M
    if N < 2: return float('nan')
    pi = bits[:N * M].reshape(N, M).mean(axis=1)
    chi = 4.0 * M * float(((pi - 0.5) ** 2).sum())
    return special.gammaincc(N / 2.0, chi / 2.0)

def t_runs(bits):
    n = bits.size
    pi = bits.mean()
    if abs(pi - 0.5) >= 2.0 / math.sqrt(n):
        return 0.0
    vobs = 1 + int(np.count_nonzero(bits[1:] != bits[:-1]))
    return math.erfc(abs(vobs - 2 * n * pi * (1 - pi)) /
                     (2 * math.sqrt(2 * n) * pi * (1 - pi)))

def t_longest_run(bits, M=128):
    # NIST M=128: classes <=4,5,6,7,8,>=9
    pis = np.array([0.1174, 0.2430, 0.2493, 0.1752, 0.1027, 0.1124])
    N = bits.size // M
    if N < 50: return float('nan')
    blk = bits[:N * M].reshape(N, M).astype(np.int8)
    # longest run of ones per block
    longest = np.zeros(N, dtype=np.int32)
    cur = np.zeros(N, dtype=np.int32)
    for j in range(M):
        cur = (cur + 1) * blk[:, j]
        longest = np.maximum(longest, cur)
    cls = np.clip(longest, 4, 9) - 4
    obs = np.bincount(cls, minlength=6)
    chi = float((((obs - N * pis) ** 2) / (N * pis)).sum())
    return special.gammaincc(5 / 2.0, chi / 2.0)

def t_dft(bits):
    n = bits.size
    x = 2 * bits.astype(np.float64) - 1
    mag = np.abs(np.fft.rfft(x))[:n // 2]
    T = math.sqrt(math.log(1 / 0.05) * n)
    N0 = 0.95 * n / 2
    N1 = int(np.count_nonzero(mag < T))
    d = (N1 - N0) / math.sqrt(n * 0.95 * 0.05 / 4)
    return math.erfc(abs(d) / math.sqrt(2))

def t_apen(bits, m=4):
    n = bits.size
    def phi(mm):
        ext = np.concatenate([bits, bits[:mm - 1]]) if mm > 1 else bits
        idx = np.zeros(n, dtype=np.int64)
        for k in range(mm):
            idx = (idx << 1) | ext[k:k + n]
        c = np.bincount(idx, minlength=1 << mm) / n
        c = c[c > 0]
        return float((c * np.log(c)).sum())
    ap = phi(m) - phi(m + 1)
    chi = 2.0 * n * (math.log(2) - ap)
    return special.gammaincc(2 ** (m - 1), chi / 2.0)

def t_serial_corr(bits, lag=1):
    x = bits.astype(np.float64) - bits.mean()
    c = float((x[:-lag] * x[lag:]).sum() / (x * x).sum())
    z = c * math.sqrt(bits.size)
    return math.erfc(abs(z) / math.sqrt(2)), c

# ---- byte-level tests -----------------------------------------------------
def t_byte_chi2(b):
    h = np.bincount(b, minlength=256)
    e = b.size / 256.0
    chi = float(((h - e) ** 2 / e).sum())
    return stats.chi2.sf(chi, 255), chi

def t_pair_chi2(b):
    if b.size < 400000: return None
    pairs = (b[:-1].astype(np.int64) << 8) | b[1:]
    h = np.bincount(pairs, minlength=65536)
    e = pairs.size / 65536.0
    chi = float(((h - e) ** 2 / e).sum())
    return stats.chi2.sf(chi, 65535)

def mcv_min_entropy(b):
    # NIST SP 800-90B most-common-value estimate (99% upper bound on pmax)
    n = b.size
    pmax = np.bincount(b, minlength=256).max() / n
    pu = min(1.0, pmax + 2.576 * math.sqrt(pmax * (1 - pmax) / (n - 1)))
    return -math.log2(pu)

def shannon(b):
    p = np.bincount(b, minlength=256) / b.size
    p = p[p > 0]
    return float(-(p * np.log2(p)).sum())

def segment_battery(rep, name, fn, bits, seg_bits=100_000):
    """NIST-style: run fn on many segments, check pass proportion + p uniformity."""
    m = bits.size // seg_bits
    if m < 10:
        return
    ps = np.array([fn(bits[i * seg_bits:(i + 1) * seg_bits]) for i in range(m)])
    ps = ps[~np.isnan(ps)]
    prop = float(np.mean(ps >= 0.01))
    lo = 0.99 - 3 * math.sqrt(0.99 * 0.01 / len(ps))
    ks = stats.kstest(ps, 'uniform').pvalue
    ok = prop >= lo
    mark = '' if ok else '  <-- proportion too low'
    print(f"  {name:<44s} segs={len(ps):<4d} pass={prop:.3f} (min {lo:.3f}) "
          f"p-uniformity={ks:.4g}{mark}")
    rep.p.append((name + ' [p-uniformity]', float(ks)))
    if not ok:
        rep.flags.append(name + ' [proportion]')
    if ks < 1e-4:
        rep.flags.append(name + ' [p-uniformity]')

# ---- main analysis ---------------------------------------------------------
def analyze_stream(rep, label, rnd, counters):
    rep.line(f"\n=== {label}: {rnd.shape[0]} records, {rnd.size} random bytes ===")
    b = rnd.reshape(-1)
    bits = bits_of(b)
    rep.line(f"[byte level]  Shannon entropy {shannon(b):.5f} bits/byte (ideal 8), "
             f"MCV min-entropy lower bound {mcv_min_entropy(b):.4f} bits/byte")
    p, chi = t_byte_chi2(b)
    rep.test(f"{label}: byte chi-square", p, f" chi2={chi:.1f} (expect ~255)")
    pp = t_pair_chi2(b)
    if pp is not None:
        rep.test(f"{label}: adjacent byte-pair chi-square", pp)
    # per byte-position within the 20-byte block
    pos_p = []
    for j in range(RND_LEN):
        pos_p.append(t_byte_chi2(rnd[:, j].copy())[0])
    rep.test(f"{label}: per-position byte chi2 (min p x20)",
             min(1.0, min(pos_p) * RND_LEN), f" worst position={int(np.argmin(pos_p))}")
    # per-bit-position bias
    bp = np.unpackbits(rnd, axis=1)        # records x 160
    n = bp.shape[0]
    ones = bp.sum(axis=0)
    z = (ones - n / 2.0) / math.sqrt(n / 4.0)
    pb = 2 * stats.norm.sf(np.abs(z))
    rep.test(f"{label}: per-bit-position bias (min p x160)",
             min(1.0, float(pb.min()) * 160), f" worst bit={int(pb.argmin())} ones={ones[pb.argmin()]}/{n}")
    ks = stats.kstest(pb, 'uniform').pvalue
    rep.test(f"{label}: per-bit-position p-uniformity", ks)
    # global NIST-style
    rep.test(f"{label}: monobit", t_monobit(bits), f" ones={bits.mean():.6f}")
    rep.test(f"{label}: block frequency (M=128)", t_block_freq(bits))
    rep.test(f"{label}: runs", t_runs(bits))
    rep.test(f"{label}: longest run in block (M=128)", t_longest_run(bits))
    rep.test(f"{label}: approximate entropy (m=4)", t_apen(bits[:4_000_000]))
    rep.test(f"{label}: DFT spectral (first 4M bits)", t_dft(bits[:4_194_304]))
    for lag in (1, 2, 8, 160, 320):
        pv, c = t_serial_corr(bits, lag)
        rep.test(f"{label}: bit autocorrelation lag {lag}", pv, f" r={c:+.5f}")
    # record-to-record dependence
    for lag in (1, 2, 16):
        d = np.unpackbits(rnd[:-lag] ^ rnd[lag:], axis=1).sum(axis=1)
        mean, var = 80.0, 40.0
        z = (d.mean() - mean) / math.sqrt(var / d.size)
        pm = math.erfc(abs(z) / math.sqrt(2))
        pv = stats.chi2.sf(((d - mean) ** 2).sum() / var, d.size)
        rep.test(f"{label}: Hamming dist rec[i],rec[i+{lag}] mean", pm, f" mean={d.mean():.3f} (ideal 80)")
        rep.test(f"{label}: Hamming dist rec[i],rec[i+{lag}] variance", pv, f" var={d.var():.2f} (ideal 40)")
    # repetition
    words = rnd[:, :8].copy().view('<u8').reshape(-1) if rnd.shape[1] >= 8 else None
    uniq_rec = len({bytes(r) for r in rnd})
    rep.line(f"[repetition]  distinct 20-byte records: {uniq_rec}/{rnd.shape[0]}")
    w = np.unique(rnd[:, :8].copy().view('<u8').reshape(-1)).size
    rep.line(f"              distinct leading 64-bit words: {w}/{rnd.shape[0]}")
    if uniq_rec != rnd.shape[0]:
        rep.flags.append(f"{label}: duplicate 20-byte records")
    # compressibility
    sample = b[:1_000_000].tobytes()
    cr = [len(zlib.compress(sample, 9)) / len(sample),
          len(bz2.compress(sample, 9)) / len(sample),
          len(lzma.compress(sample)) / len(sample)]
    rep.line(f"[compress]    zlib/bz2/lzma ratio on 1 MB: {cr[0]:.4f} / {cr[1]:.4f} / {cr[2]:.4f} (random >= ~1.00)")
    if min(cr) < 0.995:
        rep.flags.append(f"{label}: compressible")
    # segmented NIST-style battery
    segment_battery(rep, f"{label}: monobit", t_monobit, bits)
    segment_battery(rep, f"{label}: runs", t_runs, bits)
    segment_battery(rep, f"{label}: block frequency", t_block_freq, bits)
    segment_battery(rep, f"{label}: longest run", t_longest_run, bits)
    segment_battery(rep, f"{label}: DFT", t_dft, bits)

def analyze_counters(rep, label, cnt):
    rep.line(f"\n--- {label}: 8-byte counter field ---")
    n = cnt.shape[0]
    le = cnt.copy().view('<u8').reshape(-1)
    be = cnt[:, ::-1].copy().view('<u8').reshape(-1)
    rep.line(f"  all-zero counters: {int((le == 0).sum())}/{n}")
    rep.line(f"  distinct values: {np.unique(le).size}/{n}")
    for name, v in (('LE u64', le), ('BE u64', be)):
        d = np.diff(v.astype(np.float64))
        steps = collections.Counter(np.diff(v.astype(np.int64)).tolist()[:200000])
        top = steps.most_common(3)
        inc = float(np.mean(np.diff(v.astype(np.int64)) == 1)) if n > 1 else 0
        rep.line(f"  {name}: first={int(v[0]):#x} last={int(v[-1]):#x} frac(delta==+1)={inc:.4f} common deltas={top}")
    per = [shannon(cnt[:, j].copy()) for j in range(8)]
    rep.line("  per-byte Shannon entropy of counter bytes: " + " ".join(f"{e:.2f}" for e in per))
    rep.line("  (constant/slowly-incrementing => it's a counter/status field; "
             "high entropy => it carries random data too)")

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('files', nargs='*')
    ap.add_argument('--make-synthetic', nargs=2, metavar=('KIND', 'OUT'))
    ap.add_argument('--draws', type=int, default=65536)
    a = ap.parse_args()
    if a.make_synthetic:
        return synth(a.make_synthetic[0], a.make_synthetic[1], a.draws)
    if not a.files:
        ap.error("give at least one .bin file")

    rep = Report()
    runs = [load(f) for f in a.files]
    for r in runs:
        print(f"{r['path']}: run {r['run']}, {r['n']} records "
              f"(planned {r['planned']}), trailing bytes {r['trailing']}")
        if r['n'] < r['planned']:
            print("  NOTE: run ended early (partial data)")

    for r in runs:
        analyze_counters(rep, f"run {r['run']:02d}", r['arr'][:, :RND_OFF].copy())
        analyze_stream(rep, f"run {r['run']:02d}", r['arr'][:, RND_OFF:].copy(), None)

    if len(runs) > 1:
        pooled = np.concatenate([r['arr'][:, RND_OFF:] for r in runs])
        analyze_stream(rep, "ALL RUNS POOLED", pooled.copy(), None)
        print("\n=== cross-run independence ===")
        sets = [{bytes(x) for x in r['arr'][:, RND_OFF:]} for r in runs]
        csets = [{bytes(x) for x in r['arr'][:, :RND_OFF]} for r in runs]
        for i in range(len(runs)):
            for j in range(i + 1, len(runs)):
                shared = len(sets[i] & sets[j])
                cshared = len(csets[i] & csets[j])
                print(f"  run {runs[i]['run']:02d} vs run {runs[j]['run']:02d}: shared 20-byte records={shared}, "
                      f"shared counter values={cshared}")
                if shared:
                    rep.flags.append(f"runs {runs[i]['run']}/{runs[j]['run']} share random records")
            first = bytes(runs[i]['arr'][0, RND_OFF:])
            hits = [runs[k]['run'] for k in range(len(runs)) if k != i and first in sets[k]]
            print(f"  run {runs[i]['run']:02d} first record found in other runs: {hits or 'no'}")
            if hits:
                rep.flags.append(f"run {runs[i]['run']} first record reappears (deterministic seed?)")
        print("  (a deterministic generator with a fixed seed would repeat the same sequence "
              "at every launch; any shared record above is a red flag)")

    # verdict
    pv = np.array([p for _, p in rep.p if not math.isnan(p)])
    n = len(pv)
    print("\n================ VERDICT ================")
    print(f"individual tests run: {n}; p<0.01: {int((pv < 0.01).sum())} (expect ~{n*0.01:.1f}); "
          f"p<0.001: {int((pv < 0.001).sum())} (expect ~{n*0.001:.2f}); "
          f"p<0.0001: {int((pv < 1e-4).sum())}")
    ksall = stats.kstest(pv, 'uniform').pvalue
    print(f"uniformity of all p-values (KS): {ksall:.4g}")
    if rep.flags:
        print("FLAGGED:")
        for f in sorted(set(rep.flags)):
            print("  -", f)
        print("=> NOT consistent with an ideal random source; inspect flagged items.")
    else:
        print("No test failed at p<1e-4 and no repetition/bias found.")
        print("=> consistent with a high-quality random source (statistics alone cannot tell "
              "hardware entropy from a good cryptographic PRNG).")

def synth(kind, out, draws):
    rng = np.random.default_rng()
    rec = np.zeros((draws, REC), dtype=np.uint8)
    # counter field: incrementing, like a PRNG block counter
    c = np.arange(1, draws + 1, dtype='<u8').view(np.uint8).reshape(draws, 8)
    rec[:, :8] = c
    if kind == 'urandom':
        rec[:, 8:] = np.frombuffer(os.urandom(draws * 20), np.uint8).reshape(draws, 20)
    elif kind == 'biased':       # 50.1% ones
        bits = (rng.random((draws, 160)) < 0.501).astype(np.uint8)
        rec[:, 8:] = np.packbits(bits, axis=1)
    elif kind == 'lcg':          # weak generator, high bytes of 32-bit LCG
        x = 12345; out_b = bytearray()
        for _ in range(draws * 20):
            x = (1103515245 * x + 12345) & 0x7fffffff
            out_b.append((x >> 16) & 0xff)
        rec[:, 8:] = np.frombuffer(bytes(out_b), np.uint8).reshape(draws, 20)
    elif kind == 'repeat':       # restarts the same 1000-record sequence
        base = np.frombuffer(os.urandom(1000 * 20), np.uint8).reshape(1000, 20)
        rec[:, 8:] = base[np.arange(draws) % 1000]
    else:
        raise SystemExit("unknown kind")
    hdr = bytearray(HDR); hdr[:8] = b'KIRKTRN1'
    struct.pack_into('<III', hdr, 8, 1, REC, draws)
    open(out, 'wb').write(bytes(hdr) + rec.tobytes())
    print(f"wrote {out}: {draws} synthetic '{kind}' records")

if __name__ == '__main__':
    main()
