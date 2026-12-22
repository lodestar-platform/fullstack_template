/// <reference types="astro/client" />

// eslint-disable-next-line @typescript-eslint/consistent-type-definitions -- merging into Vite's interface needs an interface.
interface ImportMetaEnv {
  /** An explicit API origin; leave it unset to call the page's own origin. */
  readonly PUBLIC_API_URL?: string;
}
