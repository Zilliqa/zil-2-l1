#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""The Sepolia test accounts (accounts.tsv), derived from the master mnemonics below, one per GitHub issue.

    accounts.py --out DIR            writes DIR/testing.csv (the test list) and DIR/components.tsv; with
                                     --base-list <snapshot.csv> [--base-components <components.tsv>] they start with
                                     that list (e.g. the compilation chosen in #38); with --base-merkle DIR they
                                     start with the list whose Merkle files are in DIR (shards/ and components/, as
                                     zil-snapshot merkle writes them, e.g. app/merkle): its entries that are test
                                     accounts are replaced, so injecting the accounts again changes nothing
    accounts.py --doc TESTING.md     rewrites the accounts table between the markers in TESTING.md
    accounts.py --check TESTING.md   fails if that table is not what --doc would write

Standard library only: BIP-39 seed, BIP-32, secp256k1, Keccak-256 and bech32 are implemented below. Never use these
accounts on mainnet: the mnemonics are public, in this file.
"""

import argparse
import hashlib
import hmac
import sys
from decimal import Decimal
from pathlib import Path

HERE = Path(__file__).resolve().parent

# One master mnemonic per issue, generated at random (cast wallet new-mnemonic). They are public: Sepolia only.
MNEMONICS = {
    "39": "skate crew topic rigid invite swamp toss mandate obtain front noodle turtle",
    "52": "share swallow today laugh inhale license kingdom scale toilet apple common shift",
    "53": "phrase odor broken desk hospital quick ladder category change onion clutch control",
    "54": "outer season february visa off camp seed pool mandate round begin only",
    "55": "fortune lemon viable submit merry quality museum mask path rate jacket chicken",
    "56": "process admit kiwi obvious debate consider license jaguar parent only response heavy",
}
TITLES = {
    "39": "The claim process on Sepolia (prerequisites; the rows #40/#59 correct and freeze)",
    "52": "The claim page's entitlement checker",
    "53": "Claiming with EVM wallets, through the relayer and directly",
    "54": "Claiming for legacy accounts with the ZKP app on Linux, WSL and macOS",
    "55": "The claim page's and the relayer's refusals",
    "56": "The relayer's batches during pauses and freezes",
}
SOURCES = ["balance", "stake", "unbonding", "rewards", "commission", "lst_value", "escrow"]
H = 0x80000000

# --- Keccak-256 (the original padding, as Ethereum uses; hashlib's sha3_256 is not it) -----------------------------

_RC = [
    0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000, 0x000000000000808B,
    0x0000000080000001, 0x8000000080008081, 0x8000000000008009, 0x000000000000008A, 0x0000000000000088,
    0x0000000080008009, 0x000000008000000A, 0x000000008000808B, 0x800000000000008B, 0x8000000000008089,
    0x8000000000008003, 0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
    0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
]
_ROT = [[0, 36, 3, 41, 18], [1, 44, 10, 45, 2], [62, 6, 43, 15, 61], [28, 55, 25, 21, 56], [27, 20, 39, 8, 14]]
_M = (1 << 64) - 1


def _rol(v, n):
    return ((v << n) | (v >> (64 - n))) & _M if n else v


def _keccak_f(a):
    for rc in _RC:
        c = [a[x][0] ^ a[x][1] ^ a[x][2] ^ a[x][3] ^ a[x][4] for x in range(5)]
        d = [c[(x - 1) % 5] ^ _rol(c[(x + 1) % 5], 1) for x in range(5)]
        a = [[a[x][y] ^ d[x] for y in range(5)] for x in range(5)]
        b = [[0] * 5 for _ in range(5)]
        for x in range(5):
            for y in range(5):
                b[y][(2 * x + 3 * y) % 5] = _rol(a[x][y], _ROT[x][y])
        a = [[b[x][y] ^ (~b[(x + 1) % 5][y] & b[(x + 2) % 5][y]) for y in range(5)] for x in range(5)]
        a[0][0] ^= rc
    return a


def keccak256(data: bytes) -> bytes:
    rate = 136
    data = bytearray(data) + b"\x01" + b"\x00" * ((-len(data) - 1) % rate)
    data[-1] |= 0x80
    a = [[0] * 5 for _ in range(5)]
    for off in range(0, len(data), rate):
        for i in range(rate // 8):
            a[i % 5][i // 5] ^= int.from_bytes(data[off + 8 * i:off + 8 * i + 8], "little")
        a = _keccak_f(a)
    return b"".join(a[i % 5][i // 5].to_bytes(8, "little") for i in range(4))


# --- secp256k1 and BIP-32 ------------------------------------------------------------------------------------------

_P = 2**256 - 2**32 - 977
_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
_G = (0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
      0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8)


def _add(p, q):
    if p is None:
        return q
    if q is None:
        return p
    if p[0] == q[0] and (p[1] + q[1]) % _P == 0:
        return None
    if p == q:
        lam = 3 * p[0] * p[0] * pow(2 * p[1], -1, _P) % _P
    else:
        lam = (q[1] - p[1]) * pow(q[0] - p[0], -1, _P) % _P
    x = (lam * lam - p[0] - q[0]) % _P
    return x, (lam * (p[0] - x) - p[1]) % _P


def _mul(k):
    r, p = None, _G
    while k:
        if k & 1:
            r = _add(r, p)
        p = _add(p, p)
        k >>= 1
    return r


def _compressed(point):
    return bytes([2 + (point[1] & 1)]) + point[0].to_bytes(32, "big")


def derive(mnemonic: str, path: list) -> int:
    """The private key at `path` (indices, hardened ones with H added) of the mnemonic, without a passphrase."""
    seed = hashlib.pbkdf2_hmac("sha512", mnemonic.encode(), b"mnemonic", 2048)
    i = hmac.new(b"Bitcoin seed", seed, hashlib.sha512).digest()
    k, c = int.from_bytes(i[:32], "big"), i[32:]
    for idx in path:
        data = (b"\x00" + k.to_bytes(32, "big")) if idx & H else _compressed(_mul(k))
        i = hmac.new(c, data + idx.to_bytes(4, "big"), hashlib.sha512).digest()
        k, c = (int.from_bytes(i[:32], "big") + k) % _N, i[32:]
    return k


# --- addresses -----------------------------------------------------------------------------------------------------

def eip55(addr: bytes) -> str:
    h = addr.hex()
    d = keccak256(h.encode()).hex()
    return "0x" + "".join(ch.upper() if int(d[i], 16) >= 8 else ch for i, ch in enumerate(h))


_BECH32 = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"


def _polymod(values):
    gen = [0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3]
    chk = 1
    for v in values:
        b = chk >> 25
        chk = (chk & 0x1FFFFFF) << 5 ^ v
        for i in range(5):
            chk ^= gen[i] if (b >> i) & 1 else 0
    return chk


def zil1(addr: bytes) -> str:
    acc, bits, data = 0, 0, []
    for b in addr:
        acc, bits = acc << 8 | b, bits + 8
        while bits >= 5:
            bits -= 5
            data.append(acc >> bits & 31)
    if bits:
        data.append(acc << (5 - bits) & 31)
    hrp = [ord(x) >> 5 for x in "zil"] + [0] + [ord(x) & 31 for x in "zil"]
    pm = _polymod(hrp + data + [0] * 6) ^ 1
    return "zil1" + "".join(_BECH32[d] for d in data + [pm >> 5 * (5 - i) & 31 for i in range(6)])


def bad_checksum(address: str) -> str:
    """The address with its last character replaced: the checksum no longer matches."""
    last = address[-1]
    return address[:-1] + _BECH32[(_BECH32.index(last) + 1) % 32]


def account(issue: str, derivation: str, index: str):
    """(path, display address, 20-byte address or None for a malformed one)."""
    if derivation == "address":
        addr = bytes.fromhex(index.removeprefix("0x"))
        if not index.startswith("0x") or len(addr) != 20:
            raise ValueError(f"bad address {index}")
        return "", eip55(addr), addr
    m, index = MNEMONICS[issue], int(index)
    if derivation == "evm":
        path = f"m/44'/60'/0'/0/{index}"
        k = derive(m, [44 + H, 60 + H, H, 0, index])
        x, y = _mul(k)
        addr = keccak256(x.to_bytes(32, "big") + y.to_bytes(32, "big"))[12:]
        return path, eip55(addr), addr
    if derivation in ("ledger", "bip44", "badsum"):
        if derivation == "ledger":
            path, idx = f"m/44'/313'/{index}'/0'/0'", [44 + H, 313 + H, index + H, H, H]
        else:
            path, idx = f"m/44'/313'/0'/0/{index}", [44 + H, 313 + H, H, 0, index]
        addr = hashlib.sha256(_compressed(_mul(derive(m, idx)))).digest()[12:]
        if derivation == "badsum":
            return path, bad_checksum(zil1(addr)), None
        return path, zil1(addr), addr
    raise ValueError(f"unknown derivation {derivation}")


# --- the spec ------------------------------------------------------------------------------------------------------

def wei(zil: str) -> int:
    v = Decimal(zil) * 10**18
    if v != v.to_integral_value() or v <= 0:
        raise ValueError(f"bad amount {zil}")
    return int(v)


def split(total: int, sources: str):
    names = SOURCES if sources == "all" else sources.split(",")
    for n in names:
        if n not in SOURCES:
            raise ValueError(f"unknown source {n}")
    parts = dict.fromkeys(SOURCES, 0)
    share = total // len(names)
    for n in names:
        parts[n] = share
    parts[names[0]] += total - share * len(names)
    return parts


def load():
    rows, ids = [], set()
    for n, line in enumerate((HERE / "accounts.tsv").read_text().splitlines(), 1):
        if not line.strip() or line.startswith("#") or line.startswith("id\t"):
            continue
        f = (line.split("\t") + [""] * 9)[:9]
        rid, derivation, index, zil, sources, wallet, path, row51, use = f
        issue = rid.split("-")[0]
        if issue not in MNEMONICS or rid in ids:
            sys.exit(f"accounts.tsv line {n}: bad or duplicate id {rid}")
        ids.add(rid)
        try:
            hd, shown, addr = account(issue, derivation, index)
        except ValueError as e:
            sys.exit(f"accounts.tsv line {n}: {e}")
        r = dict(id=rid, issue=issue, derivation=derivation, hd=hd, shown=shown, addr=addr,
                 zil=zil, sources=sources, wallet=wallet, path=path, row51=row51, use=use)
        if zil != "-":
            if addr is None:
                sys.exit(f"accounts.tsv line {n}: {rid} cannot be in the list")
            r["wei"] = wei(zil)
            r["parts"] = split(r["wei"], sources)
        rows.append(r)
    keys = [r["addr"] for r in rows if r["addr"] is not None and "wei" in r]
    if len(keys) != len(set(keys)):
        sys.exit("accounts.tsv: an account is listed twice")
    return rows


def read_merkle(merkle: Path, skip: set):
    """The list whose Merkle files are in MERKLE, as snapshot.csv and components.tsv text (keyed, without addresses;
    only the entries with a breakdown have a components row), leaving out the keys in SKIP."""
    shards = sorted((merkle / "shards").glob("*.csv"))
    if len(shards) != 4096:
        sys.exit(f"{merkle}/shards: {len(shards)} files, expected 4096")
    entries, dropped, total = [], 0, 0
    for shard in shards:
        for line in shard.read_text().splitlines():
            if not line.strip():
                continue
            key, amount = line.split(",")
            if key.lower() in skip:
                dropped += 1
                continue
            entries.append(f"{key},{amount}\n")
            total += int(amount)
    header = "key\taddress\t" + "\t".join(SOURCES) + "\ttotal\n"
    components = [header]
    for shard in sorted((merkle / "components").glob("*.csv")):
        for line in shard.read_text().splitlines():
            if not line.strip():
                continue
            key, *parts = line.split(",")
            if len(parts) != len(SOURCES):
                sys.exit(f"{shard}: {line!r}: expected the key and {len(SOURCES)} amounts")
            if key.lower() in skip:
                continue
            components.append(f"{key}\t-\t" + "\t".join(parts) + f"\t{sum(int(v) for v in parts)}\n")
    print(f"{len(entries)} entries, {Decimal(total) / 10**18} ZIL ({total} wei), {len(components) - 1} with a breakdown,"
          f" from {merkle}"
          + (f", {dropped} test accounts replaced" if dropped else ""), file=sys.stderr)
    return "# the list of " + str(merkle) + "\n" + "".join(entries), "".join(components)


def write_list(rows, out: Path, base_list: Path = None, base_components: Path = None, base_merkle: Path = None):
    out.mkdir(parents=True, exist_ok=True)
    listed = [r for r in rows if "wei" in r]
    if base_merkle:
        # read it all before writing: OUT may be where it came from
        base_text, base_comp_text = read_merkle(base_merkle, {"0x" + keccak256(r["addr"]).hex() for r in listed})
    with open(out / "testing.csv", "w") as f:
        if base_merkle:
            f.write(base_text)
        elif base_list:
            text = base_list.read_text()
            f.write(text if text.endswith("\n") or not text else text + "\n")
        f.write("# the Sepolia test accounts (app/tool/testing/accounts.tsv): public keys, never for mainnet\n")
        for r in listed:
            f.write(f"{r['shown']},{r['wei']}\n")
    with open(out / "components.tsv", "w") as f:
        header = "key\taddress\t" + "\t".join(SOURCES) + "\ttotal\n"
        if base_merkle:
            f.write(base_comp_text)
        elif base_components:
            lines = base_components.read_text().splitlines(keepends=True)
            if not lines or lines[0].rstrip("\n") + "\n" != header:
                sys.exit(f"{base_components}: unexpected header")
            f.writelines(lines if lines[-1].endswith("\n") else lines[:-1] + [lines[-1] + "\n"])
        else:
            f.write(header)
        for r in listed:
            key = "0x" + keccak256(r["addr"]).hex()
            parts = "\t".join(str(r["parts"][s]) for s in SOURCES)
            f.write(f"{key}\t0x{r['addr'].hex()}\t{parts}\t{r['wei']}\n")
    total = sum(r["wei"] for r in listed)
    print(f"{len(listed)} test accounts, {Decimal(total) / 10**18} ZIL ({total} wei) -> {out}/testing.csv, {out}/components.tsv",
          file=sys.stderr)


def fmt_zil(zil: str) -> str:
    if zil == "-":
        return "not listed"
    d = Decimal(zil)
    if d < 1:
        return f"{wei(zil)} wei"
    whole, _, frac = zil.partition(".")
    return f"{int(whole):,}" + (f".{frac}" if frac else "")


def markdown(rows) -> str:
    out = []
    for issue in MNEMONICS:
        out.append(f"### #{issue}: {TITLES[issue]}\n")
        out.append(f"Mnemonic: `{MNEMONICS[issue]}`\n")
        out.append("| ID | Address | Path | ZIL | Sources | Wallet | Claim | #51 | Use |")
        out.append("| --- | --- | --- | --- | --- | --- | --- | --- | --- |")
        for r in (r for r in rows if r["issue"] == issue):
            sources = "" if r["zil"] == "-" else ("all seven" if r["sources"] == "all" else r["sources"].replace(",", ", "))
            hd = f"`{r['hd']}`" if r["hd"] and r["derivation"] != "badsum" else ""
            shown = f"`{r['shown']}`"
            if r["shown"].startswith("zil1") and r["addr"] is not None:
                shown += f"<br>`{eip55(r['addr'])}`"
            out.append(f"| {r['id']} | {shown} | {hd} | {fmt_zil(r['zil'])} | {sources} | {r['wallet']} "
                       f"| {r['path']} | {r['row51']} | {r['use']} |")
        out.append("")
    return "\n".join(out).rstrip() + "\n"


BEGIN = "<!-- accounts: generated by app/tool/testing/accounts.py --doc TESTING.md; do not edit -->"
END = "<!-- end of accounts -->"


def doc_with_table(doc: Path, rows) -> str:
    text = doc.read_text()
    if BEGIN not in text or END not in text:
        sys.exit(f"{doc}: the markers {BEGIN!r} and {END!r} are missing")
    head, rest = text.split(BEGIN, 1)
    _, tail = rest.split(END, 1)
    return f"{head}{BEGIN}\n\n{markdown(rows)}\n{END}{tail}"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", type=Path, help="write testing.csv and components.tsv into this directory")
    ap.add_argument("--base-list", type=Path, help="a snapshot.csv the test list starts with")
    ap.add_argument("--base-components", type=Path, help="that list's components.tsv")
    ap.add_argument("--base-merkle", type=Path,
                    help="instead, a directory of Merkle files (shards/, components/) whose list the test list starts with")
    ap.add_argument("--doc", type=Path, help="rewrite the accounts table in this TESTING.md")
    ap.add_argument("--check", type=Path, help="fail if this TESTING.md's accounts table is out of date")
    a = ap.parse_args()
    if not (a.out or a.doc or a.check):
        ap.error("nothing to do: give --out, --doc or --check")
    if a.base_components and not a.base_list:
        ap.error("--base-components needs --base-list")
    if a.base_merkle and a.base_list:
        ap.error("--base-merkle and --base-list are exclusive")
    rows = load()
    if a.out:
        write_list(rows, a.out, a.base_list, a.base_components, a.base_merkle)
    if a.doc:
        a.doc.write_text(doc_with_table(a.doc, rows))
    if a.check:
        if a.check.read_text() != doc_with_table(a.check, rows):
            sys.exit(f"{a.check}: the accounts table is out of date: run app/tool/testing/accounts.py --doc {a.check}")


if __name__ == "__main__":
    main()
