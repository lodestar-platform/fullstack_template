# Documentation site

The curated reading path in front of the wiki: the architecture, the CI/CD pipeline, the design and the practices
adopted, plus the contributing guide and the platform setup guides. Astro + Starlight, with Pagefind search built in (static, offline, no service).
Why it exists and why Starlight: [ADR-0041](../wiki/adr/0041-documentation-site.md).

## What lives where

| Where | What |
|---|---|
| [`wiki/`](../wiki/README.md) | The complete technical reference. A site page links into it rather than restating it. |
| `docs-site/src/content/docs/` | The site's own pages, written for the site. |
| [`CONTRIBUTING.md`](../CONTRIBUTING.md), [`wiki/platform-setup.md`](../wiki/platform-setup.md), [`wiki/cloudflare-setup.md`](../wiki/cloudflare-setup.md), [`wiki/gke-cluster-setup.md`](../wiki/gke-cluster-setup.md), [`wiki/github-pages-setup.md`](../wiki/github-pages-setup.md), [`wiki/pr-agent-setup.md`](../wiki/pr-agent-setup.md) | The walkthroughs. The site **loads** them from these files (`LOADED` in [`src/lib/repo.mjs`](src/lib/repo.mjs)); edit them there, never copy them. |
| [`site.json`](site.json) | The one repository value (owner/name and branch) every repository link and the Pages address come from. `infra/adapt` writes it; CI passes the real repository in `SITE_REPOSITORY`, and the deploy passes the published Pages URL in `SITE_URL`. |

## The look

The site has the look of the platform's documentation site.

| Where | What |
|---|---|
| [`src/look/`](src/look/) | The shared folder: a local Starlight plugin with the styles, fonts, replaced components and link preview cards. It is byte for byte the platform site's folder. Change it there first, then copy it here. |
| [`src/look.sha256`](src/look.sha256) | The checksum of each file of that folder; `pnpm test` compares them. After a change: `(cd src/look && find . -type f \| LC_ALL=C sort \| sed 's\|^\./\|\|' \| xargs sha256sum) > src/look.sha256` |
| [`src/styles/custom.css`](src/styles/custom.css) | Rules for this site only. |

- **Under your own name.** In a copy of the template, the header, the titles and the cards carry the repository's name
  from `site.json`, without the star and without the menu of the platform's sites. Only the template's own repository
  (`<owner>-platform/fullstack_template`) has them; its brand name is the owner's, without `-platform`.
- **Start page and 404 page.** Their `Opening` and `Tasks` blocks take addresses that start with `root` (the site's
  base), never a written path. The start page's map is a list of steps: gold dots on solid lines.
- **The site's own logo** stands over the start page's title, on the template's own repository only
  ([`OwnLogo.astro`](src/components/OwnLogo.astro)). The host that serves the site also serves the picture, at
  `/brand/<repository, with _ as ->.svg`. A copy asks for nothing. Where the picture is missing, as in a local
  preview, its space stays empty.
- **Descriptions and cards.** Each page needs its own description. A loaded file's is the first sentence of its first
  paragraph. The build draws one card per page from the title and the description, with Playwright's Chromium and no
  network.
- **Guides.** A paragraph that starts with `**Check:**` is shown as one block with the command under it. A guide of
  six or more numbered chapters gets a "done" mark per chapter, kept in the reader's browser only.
- **Search** covers this site only.

## Local preview

Use the pinned Node and pnpm (`make tools`, then `.tools/bin` on `PATH`), from this directory:

```bash
pnpm install --frozen-lockfile          # the repository's install-scripts policy (wiki/frontend-deployment.md#install-scripts)
pnpm exec playwright install chromium   # once: the diagrams render at build time in Playwright's Chromium
pnpm run dev                            # live preview
pnpm test                               # the unit tests (node:test): links, alerts, the shared folder
pnpm run build && pnpm run test:a11y    # what CI runs: the strict build, then the browser tests of e2e/ (axe, layout, search)
```

`DOCS_SITE_PORT` moves the browser tests' preview server off its default port. One of them adopts a copy of the
repository in a temporary folder and builds its site.

## Adding a page

1. Create `src/content/docs/<name>.md` with a `title` and a `description` in its front matter, and end it with
   "Full guides on GitHub", links into the wiki: a test fails a page without a description or a wiki link. Use `.mdx` only when
   the page needs one of Starlight's components (Steps, Tabs, Cards); in MDX, `<placeholder>` text needs a code
   span. Asides need no MDX: `:::note`, `:::tip`, `:::caution`, `:::danger`.
2. Add `{ label: '<title>', slug: '<name>' }` to a group of the `sidebar` in [`astro.config.mjs`](astro.config.mjs).
3. To show a repository file as a page instead, add it to `LOADED` in [`src/lib/repo.mjs`](src/lib/repo.mjs) and to
   the sidebar. It needs no front matter: the title is the file's H1. Keep it plain GitHub Markdown, so it reads
   the same on GitHub: its raw HTML renders as text, and a GitHub alert (`> [!NOTE]`, `> [!WARNING]` and the rest)
   becomes the matching aside ([`src/lib/github-alerts.mjs`](src/lib/github-alerts.mjs)).

A diagram is a fenced `mermaid` block. It is rendered at build time to inline SVG, once for the light and once for
the dark theme; the page ships no diagram JavaScript. GitHub draws the same block, so keep it plain Mermaid. The
site draws a `flowchart LR` top-down, and never shrinks a drawing below 76 % of its size (80 % from 480 px wide)
([`src/lib/diagram-size.mjs`](src/lib/diagram-size.mjs)): on a narrower screen it scrolls sideways and says so.

The reasons in the tables of the [Design page](src/content/docs/design.md) come from the decision records in
[`wiki/adr/`](../wiki/adr/): when a record changes, change its row.

The site's pages give a short view and link the wiki for the rest: never restate a pinned version, a timeout, a
count or a command that lives elsewhere ([`tests/test_adr_index.py`](../tests/test_adr_index.py) checks the versions).

## Link rules

- Link any repository file with a **relative path** from the page's own file, as on GitHub (a page in
  `src/content/docs/` reaches the wiki four directories up; the pages show it). A file with a site page links to
  that page; any other file links to it on GitHub.
- The build fails on a link to a file Git does not track (a new file counts once Git sees it), on a `#anchor` that no
  heading of the target Markdown file has, and, through `starlight-links-validator`, on a broken internal link or
  anchor. Invalid front matter and a diagram that does not render fail it too.
- Never hard-code the site's base path or the repository URL: both follow `site.json`.

## Hosting

[`docs-site.yml`](../.github/workflows/docs-site.yml) publishes `dist/` to GitHub Pages from `main`
([CI/CD](../wiki/ci-cd.md#documentation-site)). The build is plain static files, so **Cloudflare Pages** can host the
same output instead: build command `pnpm install --frozen-lockfile && pnpm exec playwright install chromium && pnpm run build`, root
directory `docs-site`, output directory `dist`, the Node version from `mise.toml`, the pnpm version from
`packageManager` (another pnpm is not refused by pnpm itself: `pmOnFail: ignore`, so set it exactly), and `SITE_URL` set to the
address it is served at.

The build's `site` and `base` follow `SITE_URL`: the deploy passes the published URL (`html_url`) from the Pages
API, so a custom domain needs no change here. Without it (a pull request, or Pages off) they are
`https://<owner>.github.io/<repo>/`. Turning Pages on, the first deploy and a custom domain:
[GitHub Pages setup](../wiki/github-pages-setup.md).
