import { z } from "zod";

const Greeting = z.object({ name: z.string().min(1), excited: z.boolean() });
type Greeting = z.infer<typeof Greeting>;

export function greet(input: unknown): string {
  const { name, excited }: Greeting = Greeting.parse(input);
  return `Hello, ${name}${excited ? "!" : "."}`;
}

console.log(greet({ name: "TypeScript", excited: true }));
