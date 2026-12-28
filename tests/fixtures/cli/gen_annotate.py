import sys, glob, os
d = sys.argv[1]
state = 0x1234567
def rnd():
    global state
    state ^= state >> 12; state ^= (state << 25) & 0xFFFFFFFFFFFFFFFF; state ^= state >> 27
    return (state * 0x2545F4914F6CDD1D) & 0xFFFFFFFFFFFFFFFF
def esc(b):
    out = []
    for c in b:
        if c == 0x5c: out.append('\\\\')
        elif c == 10: out.append('\\n')
        elif c == 13: out.append('\\r')
        elif c == 9: out.append('\\t')
        elif 0x20 <= c < 0x7f: out.append(chr(c))
        else: out.append('\\x%02x' % c)
    return ''.join(out)
cases = [open(f, 'rb').read() for f in sorted(glob.glob(d + '/annotate/*.spice'))]
cases += [s.encode() for s in [
    "* header\n.subckt inner a b\nR1 a b 1k\n.ends\n\n.SUBCKT Top x\n+ y\nX0 x y inner\nX1 x y sky130_fd_pr__nfet_01v8 w=1 l=0.15\nM2 x y 0 0 nch w=1\nC1 x 0 1f $ **FLOATING\n.ends Top\n",
    "R1 a b 1k\n", ".subckt a x\n.ends\n.end\n", ".subckt a x\nR1 x 0 1\n", ".ends\n", "\n.subckt\n",
    "+ x\n", ".subckt a\n+\n.ends\n", ".subckt a b ; c\nX1 a ; b\nXq a b w=1\nM1 a b c d\nM2 a b c d e=1\nM3 a b c d m f\n.ends\n",
    "", "\n\n", "*only\n", ".subckt a\r\nX1 b c\r\n.ends\r\n", "  .Subckt  sp  a\t b\n.MODEL nch nmos\nX1 a b NCH\n.ends", 
    ".subckt a\n.subckt b\n.ends\n", ".subckt a\n.param x=1\n.ends\n.include foo\n",
    ".subckt a x\n.ends\n.subckt A x\n.ends\n", ".subckt dp_layout a\n.ends\n.subckt core a\n.ends\n",
]]
words = [".subckt", ".ends", ".end", ".model", "X1", "x2", "M1", "m", "R1", "a", "b", "nch", "w=1", "+", "*", ";", "$", ".lib", "\n", "\n", "\n", " ", " ", "\t", "Top", "cell", "=", "\r"]
for _ in range(300):
    n = rnd() % 30
    cases.append(''.join(words[rnd() % len(words)] + (' ' if rnd() % 3 else '') for _ in range(n)).encode())
with open(d + '/annotate.cases', 'w') as f:
    for c in cases: f.write(esc(c) + '\n')
