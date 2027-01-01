/* Parity corpus: public, static, and private class fields. */
export class Counter {
  static base = 10;
  #n = 0;
  step = 1;

  inc() {
    this.#n += this.step;
    return this.#n;
  }
}
