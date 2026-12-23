export const LEAF_ONLY: string[];
export function pruneLockfile(text: string, leafOnly: string[]): { text: string; kept: string[] };
