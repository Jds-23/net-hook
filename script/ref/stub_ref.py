"""Oracle for NetMath.stubPerL (fixes/net-v2-spec.md §2.4, §4 item 4).
Usage: stub_ref.py <lastTick> <lastMeanQ8> <tau> <W> <rateX32> <sMeanX96> <sTickUpX96>
Prints ABI-encoded uint256: floor of the exact stub (X128 per unit L) at 80 digits, given the same
integer sqrt prices (sTickUp = sqrtPriceAtTick(lastTick + 1))."""
import sys
from decimal import Decimal as D, getcontext, ROUND_FLOOR

getcontext().prec = 80
lt, mq8, tau, W, rate, sm, su = (int(a, 0) for a in sys.argv[1:8])
d = D(lt * 256 - mq8) / 256
span = D(tau) + D(W) / 2
partial = d * d * span / (D(tau) + D(W) / 3)
rate_span = D(rate) / D(2**32) * span
k = D("1.0001").ln() ** 2 / 4
s_avg = D(sm + su) / 2 / D(2**96)
exact = max(partial, rate_span) * k * s_avg * D(2**128)
sys.stdout.write("0x" + int(exact.to_integral_value(rounding=ROUND_FLOOR)).to_bytes(32, "big").hex())
