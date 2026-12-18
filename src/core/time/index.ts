// Exact seconds, rates and positions. Convert to discrete ticks only at a boundary.
export class Ratio {
  readonly n: bigint
  readonly d: bigint

  constructor(n: bigint, d = 1n) {
    if (d <= 0n) throw new RangeError('Denominator must be positive')
    let a = n < 0n ? -n : n
    let b = d
    while (b) [a, b] = [b, a % b]
    this.n = n / a
    this.d = d / a
  }

  static decimal(value: string | number) {
    const match = /^(-?)(\d+)(?:\.(\d+))?$/.exec(String(value))
    if (!match) throw new TypeError('Invalid decimal')
    const fraction = match[3] ?? ''
    return new Ratio(BigInt(match[1]! + match[2]! + fraction), 10n ** BigInt(fraction.length))
  }

  add(x: Ratio) { return new Ratio(this.n * x.d + x.n * this.d, this.d * x.d) }
  sub(x: Ratio) { return this.add(new Ratio(-x.n, x.d)) }
  mul(x: Ratio) { return new Ratio(this.n * x.n, this.d * x.d) }
  div(x: Ratio) { return this.mul(new Ratio(x.d, x.n)) }

  ticks(rate: Ratio) {
    if (rate.n <= 0n) throw new RangeError('Invalid tick rate')
    const { n, d } = this.mul(rate)
    // BigInt truncates toward zero. Ties go toward the later tick.
    const remainder = (n % d + d) % d
    return (n - remainder) / d + (2n * remainder >= d ? 1n : 0n)
  }
}

export function ptsTime(pts: bigint, timebase: Ratio) {
  if (timebase.n <= 0n) throw new RangeError('Invalid timebase')
  return new Ratio(pts).mul(timebase)
}
