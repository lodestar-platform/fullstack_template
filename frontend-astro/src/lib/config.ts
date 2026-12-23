// lib/config.ts

import { API_PATH } from '../static-paths';

/**
 * The API base the browser calls.
 *
 * Same-origin and versioned: the browser fetches `API_PATH` (static-paths.ts) from its own
 * origin, and the edge sends those calls to the backend.
 * Because the URL is relative, one built bundle works in every environment —
 * the backend location is a deploy-time env var, not a build-time constant.
 *
 * `PUBLIC_API_URL` is only consulted for an explicit override; leave it
 * unset to use the same-origin default.
 */
export const API_BASE = import.meta.env.PUBLIC_API_URL ?? API_PATH;
