"""Oracle for LvrMath.windowIncrement (fixes/net-v2-spec.md §4 item 1).
Usage: lvr_ref.py <prevQ8> <newQ8> <sPrevX96> <sNewX96>
Prints ABI-encoded (uint256 intFormula, uint256 exactFloor): the integer formula done with Python big
ints, and floor of the exact value at 80 digits."""
import sys
from decimal import Decimal as D, getcontext, ROUND_CEILING, ROUND_FLOOR

getcontext().prec = 80
K15 = int((D("1.0001").ln() ** 2 / 4 * 2**128 * D("1.5")).to_integral_value(rounding=ROUND_CEILING))
assert K15 == 1275931281762066963687815068216

p, n, sp, sn = (int(a, 0) for a in sys.argv[1:5])
d = n - p
dm = d * d
s_avg = (sp + sn + 1) >> 1
num = dm * K15 * s_avg
den = 1 << 112
int_formula = -(-num // den)
exact = (D(d) / 256 * D("1.0001").ln()) ** 2 / 4 * D("1.5") * (D(sp + sn) / 2) / D(2**96) * D(2**128)
exact_floor = int(exact.to_integral_value(rounding=ROUND_FLOOR))
sys.stdout.write("0x" + int_formula.to_bytes(32, "big").hex() + exact_floor.to_bytes(32, "big").hex())
