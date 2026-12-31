# Frontend Architecture

Detailed breakdown of the Next.js 16 frontend: App Router, components, hooks, API client, and testing.

---

## Table of Contents

- [Overview](#overview)
- [Project Layout](#project-layout)
- [App Router Structure](#app-router-structure)
- [Component Architecture](#component-architecture)
- [State Management](#state-management)
- [API Client](#api-client)
- [Form Handling](#form-handling)
- [Styling](#styling)
- [Testing Architecture](#testing-architecture)

---

## Overview

The frontend is a **Next.js 16** application using the App Router, built with:

| Technology | Purpose |
|-----------|---------|
| **Next.js 16** | Framework, App Router, SSR/SSG, standalone output |
| **React 19** | UI library, hooks, concurrent features |
| **TypeScript 6.0** | Type safety, strict mode |
| **Tailwind CSS 4** | Utility-first styling with CSS variable theming |
| **React Query v5** | Server state management, caching, refetching |
| **React Hook Form** | Form handling with zero re-renders |
| **Zod** | Runtime schema validation |
| **MSW** | API mocking for tests |
| **Playwright** | E2E browser testing |

```mermaid
flowchart TB
    subgraph App["Next.js 16 App Router"]
        Layout["Root Layout<br/>Providers, Header"]
        Pages["Pages<br/>Home, Items, Error, Loading"]
    end

    subgraph Features["Feature Modules"]
        Items["items/<br/>ItemList, ItemForm, schemas"]
    end

    subgraph Lib["Shared Libraries"]
        API["API Client<br/>Typed endpoints"]
        Hooks["Custom Hooks<br/>useItems, useToast"]
        Query["React Query<br/>QueryClient, Provider"]
        UI["UI Components<br/>ConfirmModal"]
    end

    Layout --> Pages --> Features
    Features --> Hooks --> API
    Features --> UI
    Layout --> Query
    Layout --> UI
```

---

## Project Layout

```
frontend-nextjs/
├── app/                        # Next.js App Router
│   ├── (ui)/                   # Route group (not in URL)
│   │   ├── global-header.tsx   # Navigation header
│   │   ├── global-providers.tsx # Root providers (Query, Toast, Feedback)
│   │   ├── theme-provider.tsx  # Dark/light theme toggle
│   │   ├── feedback-provider.tsx # ARIA live region for accessibility
│   │   └── error-boundary-content.tsx # Error boundary UI
│   ├── api/healthz/route.ts    # API route for health checks (used by K8s probes)
│   ├── items/page.tsx          # Items CRUD page
│   ├── layout.tsx              # Root layout
│   ├── page.tsx                # Home page
│   ├── loading.tsx             # Loading spinner
│   ├── error.tsx               # Error boundary
│   └── not-found.tsx           # 404 page
│
├── components/                 # Shared UI components
│   └── ConfirmModal.tsx        # Reusable confirmation dialog
│
├── features/                   # Feature modules
│   └── items/
│       ├── components/
│       │   ├── ItemList.tsx    # Item list with search and pagination
│       │   └── ItemForm.tsx    # Create/edit form with Zod validation
│       └── lib/
│           └── schemas.ts      # Zod schemas for item forms
│
├── lib/                        # Shared libraries
│   ├── api/
│   │   ├── client.ts           # HTTP client (fetch wrapper)
│   │   ├── endpoints.ts        # Typed API endpoint functions
│   │   ├── error-map.ts        # API error response mapper
│   │   ├── items.ts            # Item-specific API functions
│   │   ├── index.ts            # Public API barrel export
│   │   └── openapi.json        # Backend OpenAPI spec (for type generation)
│   ├── hooks/
│   │   └── use-items.ts         # React Query hooks for items CRUD
│   ├── config.ts               # App configuration (env vars)
│   ├── query.tsx               # React Query provider
│   └── toast.tsx               # Toast notification system
│
├── e2e/                        # Playwright E2E tests
│   ├── smoke.spec.ts           # Smoke tests
│   └── items-workflow.spec.ts  # Full items CRUD workflow
│
├── src/test/                   # Test infrastructure
│   ├── mocks/
│   │   ├── handlers.ts         # MSW request handlers
│   │   └── server.ts           # MSW server setup
│   ├── setup.tsx               # Vitest global setup
│   └── test-utils.tsx          # renderWithProviders helper
│
├── styles/
│   └── globals.css             # Tailwind import, @theme tokens, CSS variables, component classes
│
├── package.json
├── next.config.ts              # Next.js configuration
├── tsconfig.json               # TypeScript strict config
├── eslint.config.mjs           # ESLint 9 flat config
├── vitest.config.ts            # Whole-suite Vitest config (coverage)
├── vitest.unit.config.ts       # Unit test config (no DOM)
├── vitest.integration.config.ts # Integration test config (happy-dom + MSW)
└── playwright.config.ts        # Playwright E2E config
```

---

## App Router Structure

Next.js 16 App Router with route groups and layouts:

```mermaid
flowchart TB
    subgraph Root["app/"]
        Layout["layout.tsx<br/>Root layout + providers"]
    end

    subgraph UIGroup["app/(ui)/"]
        Providers["global-providers.tsx<br/>QueryClient, Toast, Feedback"]
        Header["global-header.tsx<br/>Navigation + theme toggle"]
        Theme["theme-provider.tsx<br/>Dark/light mode"]
        Feedback["feedback-provider.tsx<br/>ARIA live region"]
        ErrorBoundary["error-boundary-content.tsx<br/>Error boundary UI"]
    end

    subgraph Pages["Pages"]
        Home["page.tsx<br/>Home"]
        Items["items/page.tsx<br/>Items CRUD"]
        Error["error.tsx<br/>Global error"]
        Loading["loading.tsx<br/>Loading spinner"]
        NotFound["not-found.tsx<br/>404"]
    end

    Layout --> UIGroup
    Layout --> Pages
    Providers --> Header
    Providers --> Theme
    Providers --> Feedback
```

### Route Groups

`(ui)` is a **route group** — it organizes files without affecting the URL path. All pages inside `(ui)` are accessible at their normal routes (`/`, `/items`).

### Key Pages

| Page | Route | Purpose |
|------|-------|---------|
| `page.tsx` | `/` | Home page with service info |
| `items/page.tsx` | `/items` | Full CRUD interface for items |
| `error.tsx` | All routes | Global error boundary |
| `loading.tsx` | All routes | Loading state during navigation |
| `not-found.tsx` | All routes | 404 for unmatched routes |

---

## Component Architecture

### Component Hierarchy

```mermaid
flowchart TB
    subgraph ItemsPage["items/page.tsx"]
        Header["Page Header<br/>'Items' title"]
        List["ItemList<br/>Search, table, pagination"]
        Form["ItemForm<br/>Create or edit form"]
    end

    subgraph ItemList["ItemList"]
        Search["Search input<br/>Debounced 300ms"]
        Table["Data table<br/>Name, description, status, created, actions"]
        Pagination["Pagination controls"]
        DeleteModal["ConfirmModal<br/>Delete confirmation"]
    end

    subgraph ItemForm["ItemForm"]
        NameField["Name input<br/>Required, 1-255 chars"]
        DescField["Description textarea"]
        ActiveCheck["Active checkbox"]
        SubmitBtn["Create/Update button"]
    end

    ItemsPage --> Header
    ItemsPage --> List
    ItemsPage --> Form
    ItemList --> Search
    ItemList --> Table
    ItemList --> Pagination
    ItemList --> DeleteModal
    ItemForm --> NameField
    ItemForm --> DescField
    ItemForm --> ActiveCheck
    ItemForm --> SubmitBtn
```

### Component Responsibilities

| Component | File | Responsibility |
|-----------|------|---------------|
| **ItemList** | `features/items/components/ItemList.tsx` | Display items in a table with search, pagination, and action buttons (Edit, Delete) |
| **ItemForm** | `features/items/components/ItemForm.tsx` | Create or edit an item with Zod validation; switches mode based on `editingItem` prop |
| **ConfirmModal** | `components/ConfirmModal.tsx` | Reusable confirmation dialog for destructive actions |
| **GlobalHeader** | `app/(ui)/global-header.tsx` | Navigation bar with links and theme toggle |
| **ErrorBoundaryContent** | `app/(ui)/error-boundary-content.tsx` | Error display with retry and navigation |

---

## State Management

### Server State — React Query v5

All API data is managed by **TanStack React Query**:

```mermaid
flowchart LR
    Component["React Component"] -->|"useQuery"| QueryHook["React Query Hook"]
    QueryHook -->|"calls"| Endpoint["API Endpoint Function"]
    Endpoint -->|"fetch"| Server["Backend API"]
    QueryHook -->|"caches"| Cache["Query Cache"]
    QueryHook -->|"invalidates"| Refetch["Auto Refetch"]
    Cache --> Component
```

**Key hooks** (`lib/hooks/use-items.ts`):

| Hook | Type | Query Key | Purpose |
|------|------|-----------|---------|
| `useItems` | query | `['items', search, page, pageSize]` | List items with search and pagination |
| `useItem` | query | `['item', id]` | Get single item (enabled only when `id` is truthy) |
| `useCreateItem` | mutation | — | Create item, invalidates `['items']` |
| `useUpdateItem` | mutation | — | Update item, invalidates `['items']` and `['item', id]` |
| `useDeleteItem` | mutation | — | Delete item, invalidates `['items']` |

### Client State — React `useState`

Local UI state (editing item, search input, modal visibility) uses React's `useState`:

```tsx
// Example: Items page manages editing state
const [editingItem, setEditingItem] = useState<ItemResponse | null>(null);
```

---

## API Client

### Typed API Client

The frontend generates TypeScript types from the backend's OpenAPI spec:

```mermaid
flowchart LR
    Backend["FastAPI Backend"] -->|"OpenAPI JSON"| Spec["openapi.json"]
    Spec -->|"openapi-typescript"| GenTypes["types.gen.d.ts"]
    GenTypes -->|"import"| Endpoints["endpoints.ts"]
    Endpoints -->|"import"| Hooks["useItems hooks"]
```

**Generation**:

```bash
pnpm run openapi-gen
# Reads: lib/api/openapi.json
# Writes: lib/api/types.gen.d.ts
```

The static Astro site (`frontend-astro/`) has its own copy of both files in `src/lib/api/`; `make openapi-gen` refreshes both frontends.

### API Client Structure

| File | Purpose |
|------|---------|
| `client.ts` | Low-level fetch wrapper with base URL, error handling, abort support |
| `endpoints.ts` | Typed functions for each API endpoint (getHealth, getItems, createItem, etc.) |
| `items.ts` | Item-specific convenience functions |
| `error-map.ts` | Maps API error responses to user-friendly messages |
| `index.ts` | Barrel export for public API |

### Error Handling

```mermaid
flowchart TB
    Fetch["fetch() call"] -->|"2xx"| Success["Return parsed JSON"]
    Fetch -->|"4xx/5xx"| HttpError["Throw HttpError"]
    HttpError --> Map["error-map.ts"]
    Map -->|"extract"| Message["User-friendly message"]
    Message --> Toast["Display via useToast"]
```

---

## Form Handling

### React Hook Form + Zod

Forms use **React Hook Form** for performance (zero re-renders on input change) with **Zod** for validation:

```mermaid
flowchart TB
    Form["ItemForm Component"] --> RHF["react-hook-form<br/>useForm()"]
    RHF --> Zod["Zod Schema<br/>itemCreateSchema / itemUpdateSchema"]
    Zod -->|"validates"| Fields["Form Fields"]
    Fields -->|"onSubmit"| Mutate["React Query Mutation"]
    Mutate -->|"success"| Toast["Success Toast"]
    Mutate -->|"error"| ErrorToast["Error Toast"]
```

**Schemas** (`features/items/lib/schemas.ts`):

| Schema | Mode | Constraints |
|--------|------|-------------|
| `itemCreateSchema` | Create | `name` required (1-255), `description` optional, `is_active` optional |
| `itemUpdateSchema` | Edit | All fields optional, same constraints |

### Create vs Edit Mode

The `ItemForm` component switches between create and edit modes via the `editingItem` prop:

- **Create mode**: Empty form, `Plus` icon, "Create Item" button
- **Edit mode**: Pre-populated form, `Pencil` icon, "Update Item" button, Cancel button

---

## Styling

### Tailwind CSS + CSS Variables

The frontend uses Tailwind CSS 4 (configured in CSS: `@theme` in `globals.css`, no `tailwind.config.ts`) with a **CSS variable-based theme** for light/dark mode:

```mermaid
flowchart LR
    Theme["Theme Provider"] -->|"html.dark or html.light"| CSSVars["CSS Variables<br/>--color-text-primary, etc."]
    CSSVars --> Tailwind["Tailwind Classes<br/>text-textPrimary, bg-surface"]
    Tailwind --> Components["Styled Components"]
```

**Key design tokens** (defined in `globals.css`):

| Token | Light Mode | Dark Mode |
|-------|-----------|-----------|
| `--color-text-primary` | `#111827` | `#f8fafc` |
| `--surface-base` | `#ffffff` | `#1e293b` |
| `--color-accent-blue` | `#2563eb` | `#3b82f6` |
| `--color-bg-main` | `#f0f2f5` | `#020617` |

**Dark mode** is the default. Toggle via the theme button in the header.

### pnpm overrides

`frontend-nextjs/pnpm-workspace.yaml` keeps only the overrides still needed; recheck them after a major bump (remove one, run `pnpm install`, read `pnpm why <name>` and `pnpm audit`):

| Override | Why it stays |
|----------|--------------|
| `postcss` `^8.5.32` | Next.js pins its own older `postcss` (8.5.23); the override moves that copy to the override floor and keeps one version in the tree. |
| `openapi-typescript>typescript` `catalog:` | TypeScript 6 is outside openapi-typescript's `^5.x` peer range; it gets the project's TypeScript from the catalog (`catalog.typescript`, which `devDependencies.typescript` names too), and the generated types are byte-identical. |

`frontend-astro/pnpm-workspace.yaml` has the same two and three more. `sentry` `'-'` leaves out the Sentry command line (licence FSL-1.1, not open source), which Lighthouse's error reporter brings and nothing here runs. `domutils` is `^4.1.0`: svgo (through Astro) still brings 3.2.2, which has two high-severity advisories (GHSA-67qx-9g9r-35qr, GHSA-42h4-gpjh-8xhf) fixed only in 4.1. `css-what` is `^8.1.0` for the same reason: svgo brings 7.0.0, which has three moderate ones (GHSA-9j36-46c5-8qff, GHSA-2xp8-p559-r942, GHSA-4x64-245j-54h4). Remove both once svgo brings fixed versions.

Vite 8 verified with the suites; the next lock refresh may move to it.

---

## The static Astro site's CSP and server configuration

`pnpm run build` in `frontend-astro/` runs `astro build`, then `frontend-astro/scripts/server-config.mjs`. The script reads every page in `dist/` with an HTML parser and writes the static server's configuration (Caddy's JSON) to `frontend-astro/server-config/`, outside `dist/`, so the site never serves it:

| File | Content |
|---|---|
| `frontend-astro/server-config/caddy.json` | the Content-Security-Policy and the other headers, the cache rules, the 404 page |
| `frontend-astro/server-config/caddy.reporting.json` | the same, and the policy ends with `report-uri /api/v1/csp-report` (the chart picks it when `CSP_REPORTING_ENABLED` is on) |

- **The values** come from `tests/contracts/frontend.yaml`: the headers, the shared CSP directives and the `Cache-Control` values. HTML, other unhashed files and every 404 get `cache.html` and `cache.not_found`; a file under `/_astro/` gets `cache.hashed`. HSTS stays at the edge.
- **Inline blocks are listed, not allowed by habit.** Astro inlines nothing on its own here (`build.inlineStylesheets: 'never'`, `assetsInlineLimit: 0`), except the island bootstrap. `frontend-astro/inline-allowed.json` names each such block (`name`, `kind`, `contains`, `reason`); the build computes the SHA-256 of the text and puts it into `script-src` or `style-src`. No `unsafe-inline`, no `unsafe-eval`.
- **The build fails** for an inline script or style that is not in the list (the message names the page), for a listed block no page uses, and for any `style` or `on...` attribute (CSP cannot hash those without `unsafe-hashes`, which is never used). After an Astro update, a changed bootstrap shows up here: change `contains` only after reading the new block.
- **The port** is not in the file: the server listens on `:{env.PORT}`, and the chart passes `PORT` from `FRONTEND_PORT`. **Settings:** `SERVER_ROOT` (the site's folder in the image, default `/site`) and `CONTRACT_FILE` (default `tests/contracts/frontend.yaml` in the repository).

## Testing Architecture

### Test Pyramid

```mermaid
flowchart TB
    subgraph Live["Live (Playwright + K8s)"]
        LiveTests["Full stack tests<br/>against running cluster"]
    end

    subgraph E2E["E2E (Playwright)"]
        E2ETests["7+ tests<br/>Browser automation"]
    end

    subgraph Integration["Integration (Vitest + MSW + RTL)"]
        CompTests["Component tests<br/>with MSW API mocking"]
        HookTests["Hook tests<br/>renderHook + QueryClient"]
    end

    subgraph Unit["Unit (Vitest)"]
        SchemaTests["Zod schema tests"]
        ConfigTests["Config tests"]
        ClientTests["API client tests"]
        ErrorTests["Error map tests"]
    end

    Live -->|"fewer, slower"| E2E
    E2E -->|"fewer, slower"| Integration
    Integration -->|"more, faster"| Unit
    Unit -->|"most, fastest"| Code["Source Code"]
```

### Test Configuration

| Config | Environment | Purpose |
|--------|------------|---------|
| `vitest.config.ts` | `happy-dom` | The whole suite, and the one place coverage is measured |
| `vitest.unit.config.ts` | none (no DOM) | Unit tests (pure logic, no DOM) |
| `vitest.integration.config.ts` | `happy-dom` | Component tests with MSW |
| `playwright.config.ts` | Chromium | E2E browser tests |

### MSW Mocking

Mock Service Worker intercepts API calls in tests:

```mermaid
flowchart LR
    Test["Test Code"] -->|"renders"| Component["React Component"]
    Component -->|"fetch"| MSW["MSW Interceptor"]
    MSW -->|"matches handler"| MockResponse["Mock Response"]
    MSW -->|"no match"| Fallback["Passthrough / Error"]
```
