#!/usr/bin/env python3
"""Writes json.cases (one escaped byte line per case) and numbers.cases (f64 bit patterns,
hex) for the cli oracle. Deterministic: a fixed xorshift64* seed."""
import struct
import sys

out_dir = sys.argv[1]
state = 0x9E3779B97F4A7C15


def rnd():
    global state
    state ^= (state >> 12)
    state ^= (state << 25) & 0xFFFFFFFFFFFFFFFF
    state ^= (state >> 27)
    return (state * 0x2545F4914F6CDD1D) & 0xFFFFFFFFFFFFFFFF


def esc(b: bytes) -> str:
    s = []
    for c in b:
        if c == 0x5C:
            s.append("\\\\")
        elif c == 0x0A:
            s.append("\\n")
        elif c == 0x0D:
            s.append("\\r")
        elif c == 0x09:
            s.append("\\t")
        elif 0x20 <= c < 0x7F:
            s.append(chr(c))
        else:
            s.append("\\x%02x" % c)
    return "".join(s)


hand = [
    "  null ", "-0.5e2", r'"aé😀\n"', '{"a":[1,true],"a":{}}',
    "", "01", "1.", "-", "1e", "+1", "1e999", "nul", "[1,]", '{"a" 1}', "{a:1}", r'"\x"',
    r'"\ud800"', r'"\u12g4"', r'"\u+123"', '"a\nb"', "1 2",
    "{}", "[]", r'"\u0000"', r'"\uD83D"', r'"\uDC00"', r'"\ud83dA"', r'"\ud83dx"',
    "1e16", "1e-5", "1e15", "1e-4", "1.5e-4", "-0", "-0.0", "0e0", "1E+2", "1e-2", "1.5e308",
    "2e308", "-2e308", "5e-324", "4e-324", "2.5e-324", "2e-324", "1e-400", "-1e-400",
    "123456789012345678901234567890", "0.1", "0.30000000000000004", "9007199254740993",
    "9007199254740992", "9007199254740991", "-9007199254740992", "1.7976931348623157e308",
    "1.7976931348623158e308", "1.7976931348623159e308", "-1e-7", "4503599627370496.5",
    "1e21", "1e22", "1e23", "123.456", "100", "1e2", "12345678901234567", "0.000001",
    r'"\/"', r'"\b\f"', " [1 , 2 ]", "\f1", "\t\r\n 1 \n", " 1", '"é"', '{"a":1,}',
    '{"a":1 "b":2}', "[1 2]", "tru", "nulll", "true", "false", "truex", r'"é"', "[",
    '{"a"', '{"a":', '"abc', '"\\', r'"\u12', "-a", "--1", ".5", "1.e5", "1e+", "0x10",
    "Infinity", "NaN", "-Infinity", "[]]", "{}}", '{"":0}', '{"a":{"b":{"c":[]}}}',
    '[null,true,false,0,-1,"s",[],{}]', '"\x7f"', '"\x1f"', '"tab\there"', '{"\\"":1}',
    '[1,,2]', '[,1]', '{,}', '{"a":1,"a":2}', '"\\u0041\\u0042"', '"\\uFFFF"', '"\\uFFFE"',
    '"\\ud83d\\ude00\\ud83d"', '"\\udbff\\udfff"', '"\\ud800\\udbff"', '1.0', '-1.5e-10',
    '0.0000000001', '1e+308', '1e-308', '2.2250738585072014e-308', '2.225073858507201e-308',
]
cases = [h.encode("utf-8") for h in hand]
cases += [
    b'"\xc0\x80"', b"\xff", b'"\xed\xa0\x80"', b'"\xe9"', b'["\xf0\x9f\x98"]', b"[1]\xff",
    b'"\xf4\x90\x80\x80"', b'"\xef\xbb\xbf"', b"\xef\xbb\xbf1",
]
for n in (63, 64, 65):
    cases.append(b"[" * n + b"]" * n)
cases.append(b"[" * 64)
cases.append(b"[" * 100000)
cases.append(b"{\"a\":" * 64 + b"1" + b"}" * 64)
cases.append(b"[{\"a\":" * 32 + b"1" + b"}]" * 32)
cases.append(b"[{\"a\":" * 33 + b"1" + b"}]" * 33)
cases.append(b"[" * 63 + b"{}" + b"]" * 63)
cases.append(b"[" * 63 + b"{\"a\":[]}" + b"]" * 63)
cases.append(b'"' + b"a" * 100000 + b'"')
cases.append(b"[" + b",".join(b"%d" % i for i in range(5000)) + b"]")
alpha = b'{}[]",:0123456789.eE+-tfnrul \\/abu'
for _ in range(400):
    n = rnd() % 40
    b = bytearray()
    for _ in range(n):
        r = rnd()
        b.append(alpha[r % len(alpha)] if r % 17 else (r >> 8) & 0xFF)
    cases.append(bytes(b))
seeds = [c for c in cases[:120] if 0 < len(c) < 200]
for _ in range(400):
    s = bytearray(seeds[rnd() % len(seeds)])
    i = rnd() % (len(s) + 1)
    op = rnd() % 3
    ch = alpha[rnd() % len(alpha)]
    if op == 0 and i < len(s):
        del s[i]
    elif op == 1:
        s.insert(i, ch)
    elif i < len(s):
        s[i] = ch
    cases.append(bytes(s))
# Requests for the wire decoder.
cases += [
    b'{"jsonrpc":"2.0","id":"x","method":"fmt","params":["a"]}',
    b'{"jsonrpc":"2.0","method":"edit.undo"}', b'{"id":3,"method":"x"}',
    b'{"jsonrpc":"2.0","id":[1],"method":"x"}', b'{"jsonrpc":"2.0","id":4,"method":7}',
    b'{"jsonrpc":"2.0","id":5,"method":"x","params":1}', b'{"jsonrpc":"2.0","id":null,"method":"m"}',
    b'{"jsonrpc":"2.0","id":1.5,"method":"m","params":{"a":1}}', b'{"jsonrpc":"1.0","id":1,"method":"m"}',
    b'{"jsonrpc":"2.0","id":{},"method":"m"}', b'{"jsonrpc":"2.0","id":true,"method":"m"}',
    b'{"jsonrpc":"2.0","id":1,"id":2,"method":"m","method":"n"}', b'[{"jsonrpc":"2.0","method":"m"}]',
    b'{"jsonrpc":"2.0","id":"\\u00e9","method":"\\n"}', b'{"jsonrpc":"2.0","id":7,"params":[]}',
    b'{"jsonrpc":"2.0","id":7,"method":"m","params":null}', b'"just a string"', b'42',
    b'{"jsonrpc":2.0,"id":1,"method":"m"}', b'{"jsonrpc":"2.0","id":-0,"method":"m"}',
    b'{"jsonrpc":"2.0","id":1e300,"method":"m"}',
]
with open(f"{out_dir}/json.cases", "w") as f:
    for c in cases:
        f.write(esc(c) + "\n")

bits = []
specials = [0.0, -0.0, 1.0, -3.0, 0.5, 0.1, 0.2, 0.1 + 0.2, 1e16, 1e15, 1e-4, 1e-5, 9.999e-5,
            2.0**53, 2.0**53 - 1, 2.0**53 + 2, -2.0**53, 2.0**63, 2.0**64, 1e21, 1e22, 1e23,
            -1e-7, 5e-324, 1.7976931348623157e308, -1.7976931348623157e308, 2.2250738585072014e-308,
            123.456, 1.5, 100.0, 1e300, 3.141592653589793, 2.718281828459045, 1/3, 2/3,
            9999999999999998.0, 9999999999999999.0, 1e16 + 2, 4503599627370496.5, 0.000123,
            1234567.0, 12345678.9, 1e-300, 1e-310, 4.9e-324, 0.3, 7e-5, 1.0000000000000002,
            0.9999999999999999, 65536.0, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14]
for x in specials:
    bits.append(struct.unpack("<Q", struct.pack("<d", x))[0])
for k in range(-330, 309):
    try:
        bits.append(struct.unpack("<Q", struct.pack("<d", float("1e%d" % k)))[0])
    except OverflowError:
        pass
for k in range(-1074, 1024, 7):
    bits.append(struct.unpack("<Q", struct.pack("<d", 2.0**k))[0])
while len(bits) < 4000:
    b = rnd()
    if (b >> 52) & 0x7FF == 0x7FF:
        continue
    bits.append(b)
for _ in range(500):
    x = float(rnd() % (10 ** (1 + rnd() % 18))) * (1 if rnd() % 2 else -1)
    bits.append(struct.unpack("<Q", struct.pack("<d", x))[0])
for _ in range(500):
    x = (rnd() % 10**6) / 10 ** (rnd() % 12)
    bits.append(struct.unpack("<Q", struct.pack("<d", x))[0])
with open(f"{out_dir}/numbers.cases", "w") as f:
    for b in bits:
        f.write("%016x\n" % b)
