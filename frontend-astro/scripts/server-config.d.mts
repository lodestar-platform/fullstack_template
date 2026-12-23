export type AllowedBlock = {
  name: string;
  kind: 'script' | 'style';
  contains: string;
  reason: string;
};
export type Contract = {
  headers: Record<string, string>;
  csp: Record<string, string>;
  cache: { hashed: string; html: string; not_found: string };
};
export type ServerOptions = { root?: string };
export type ServerConfigs = { plain: Record<string, unknown>; reporting: Record<string, unknown> };

export const CSP_REPORT_PATH: string;
export function parseContract(text: string): Contract;
export function buildServerConfig(
  distDir: string,
  allowed: AllowedBlock[],
  contract: Contract,
  options?: ServerOptions,
): ServerConfigs;
