import { greet } from "greeting";
import isOdd from "is-odd";

const count = 3;
console.log(`console.log(${JSON.stringify(`${greet("pnpm")} ${count} is ${isOdd(count) ? "odd" : "even"}.`)});`);
