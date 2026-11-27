import { expect, test } from 'vitest'
import { fromX32, fromX128, priceAtTick, trimDecimals } from '../src/index.ts'

test('fromX32 / fromX128 decode fixed point', () => {
  expect(fromX32(1n << 32n)).toBe('1')
  expect(fromX32(3n << 31n)).toBe('1.5')
  expect(fromX128(1n << 126n)).toBe('0.25')
  expect(fromX128(-(5n << 127n))).toBe('-2.5')
  expect(fromX128(0n)).toBe('0')
})

test('trimDecimals', () => {
  expect(trimDecimals('1.234567891')).toBe('1.234567')
  expect(trimDecimals('1.500000')).toBe('1.5')
  expect(trimDecimals('42')).toBe('42')
  expect(trimDecimals('0.0000001')).toBe('0')
})

test('priceAtTick', () => {
  expect(priceAtTick(0)).toBe('1.0000000')
})
