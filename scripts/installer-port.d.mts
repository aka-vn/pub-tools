/** Type surface for the untyped ESM installer port helper, resolved by NodeNext. */
export type SelectPortOptions = {
  start?: number;
  maxProbes?: number;
};

export function parsePort(value: unknown): number;
export function selectPort(options: SelectPortOptions & {
  isPortInUse: (port: number) => boolean;
}): number;
export function selectPort(options: SelectPortOptions & {
  isPortInUse: (port: number) => Promise<boolean>;
}): Promise<number>;
export function withPort(envText: string, port: number): string;
