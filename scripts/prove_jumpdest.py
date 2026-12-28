"""Check the local JUMPDEST decoder's arithmetic model with python3-z3.

These are step lemmas. The Swift tests exercise their composition with the
64-step fallback and the actual cached bitmap.
"""
from z3 import And, If, Ints, Or, Solver, sat, unsat


def check(label, domain, counterexample, expected=unsat):
    solver = Solver()
    solver.set(timeout=10000)
    solver.add(domain, counterexample)
    result = solver.check()
    if result != expected:
        raise SystemExit(f"{label}: {result}, expected {expected}")
    print(f"{label}: {result}")


op, distance, pc, count, other = Ints("op distance pc count other")
window = And(0 <= op, op <= 255, 1 <= distance, distance <= pc)
width = If(And(0x60 <= op, op <= 0x7f), op - 0x5f, 0)
# An earlier instruction can cross pc only if its payload covers this byte.
candidate = And(distance <= 32, op >= 0x5f + distance, op <= 0x7f)
check("backstep iff possible overlap", window, candidate != (distance <= width))
check("backstep strictly descends", And(window, candidate),
      Or(pc - distance < 0, pc - distance >= pc))
check("control: shortening window misses PUSH32", window,
      And(distance <= width, distance > 31), sat)
check("control: strict threshold misses last byte", window,
      And(distance <= width, op == 0x5f + distance), sat)
# Each byte has a unique (word, bit) inside the allocated bitmap.
indices = And(0 <= pc, pc < count, 0 <= other, other < count)
check("bitmap extent and distinctness", indices,
      Or(pc / 64 >= (count + 63) / 64 + 1,
         And(pc != other, pc / 64 == other / 64, pc % 64 == other % 64)))
