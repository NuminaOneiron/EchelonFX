class Counter {
  static base = 10;
  #count = 0;
  static #hidden = "s";
  #bump() {
    this.#count += 1;
    return this.#count;
  }
  inc() {
    return this.#bump();
  }
  get scaled() {
    return Counter.base + this.#count;
  }
}
const c = new Counter();
const total = c?.inc() ?? Counter.base;
export { total };
