# Documentation and Docstring Convention

This page defines the docstring convention for **the Fullstack template** (the `app` package). It is deliberately lightweight: document **public API** (re-exported symbols, HTTP route modules, services, schemas) thoroughly, keep internal helpers short, and describe **behavior and contracts** rather than implementation. The section style below (reST-style underlined headings, as used across the backend) is the house format; include the sections that materially help a consumer of the symbol, skip the rest.

> **Scope & Intent**
>
> * Prioritize **public API**: re-exports, `__init__.py` indexes, HTTP route modules, services, schemas.
> * Internal helpers may use **reduced docstrings** (summary-only or summary + brief Notes).
> * Prefer **type hints** in signatures; repeat types in docstrings only when it improves clarity.

***

## 0) General Principles

* **Summary line**: first line is one concise sentence in **imperative mood** (“Return…”, “Create…”).
* **Consistency**: use the reST-style underlined section headings shown here for richer docs; plain prose summaries are fine everywhere.
* **Section order** (when applicable):  
    **Summary → Extended Summary → Parameters → Returns/Yields → Raises →**  
    **(Optional: Examples / Notes / Side Effects / Concurrency / Security / Performance / See Also).**
* **Doctest-friendly** examples: prefer runnable snippets users can copy/paste.
* **Avoid redundancy**:
  * Don't restate defaults shown in the signature unless it clarifies behavior.
  * Don't duplicate per-function details in the module docstring.
* **Document behavior & contracts**, *not* implementation details likely to change.
* **Public vs internal**:
  * Public API (re-exports and endpoint handlers): full templates.
  * Private helpers (`_name`): one-liner summary + concise Notes is fine.

***

## 1) Module Docstrings

**Where**: very top of each `.py` file.  
**Goal**: explain responsibilities, list public entry points, and note operational concerns. For **route modules** (FastAPI), summarize HTTP contracts and response models.

```python
"""
Manage item endpoints.

Responsibilities
----------------
- Wire HTTP schemas to the item service.

Public API
----------
- `router`: the `/items` endpoints.

Operational
-----------
- Concurrency: stateless; the session comes from a dependency.
- I/O: database, through the service.

Usage
-----
    from app.backend.api.routers.v1 import items
    app.include_router(items.router)
"""
```

Under *Operational*, say what applies: concurrency (threading, async, background tasks), module-wide timeouts, logging (levels, structure, PII redaction) and network or disk I/O.

**When to include optional module sections:**

* **API Contract** & **Response Models** → only for HTTP route modules.
* **Security** → modules handling secrets/tokens/untrusted input.
* **Performance** → modules doing heavy I/O, parsing, or concurrency.

***

## 2) Package-Level `__init__.py` (Public API Index)

Use this to explain what the **package** exposes and to maintain explicit re-exports.

```python
"""
Expose the item use cases.

Public API
----------
Re-exported for convenience (import from this package instead of submodules):
- ``ItemService``: list, get, create, update and delete items.
"""

from __future__ import annotations

from app.backend.services.item_service import ItemService

__all__: list[str] = ["ItemService"]
```

Keep ``__all__`` aligned with *Public API*; avoid re-exporting unstable internals.

***

## 3) Class Docstrings

**Where**: public classes (models, services, managers, exceptions).  
**Goal**: purpose, usage, key attributes; document `__init__` parameters if meaningful.

```python
class ItemService:
    """
    Coordinate the item use cases.

    Parameters
    ----------
    repo : ItemRepository
        Data access interface.

    Attributes
    ----------
    repo : ItemRepository
        The repository every method uses.
    """
```

***

## 4) Function / Method Docstrings (reST)

**Where**: public functions/methods. Internal helpers may be shorter.  
**Goal**: behavior, inputs/outputs, failure modes, important side effects/contracts.

```python
def parse_port(value: str, default: int = 8000) -> int:
    """
    Return the port number in ``value``.

    Parameters
    ----------
    value : str
        Text from the environment; may be empty.
    default : int, optional
        Returned for empty text.

    Returns
    -------
    int
        A port from 1 to 65535.

    Raises
    ------
    ValueError
        If the text is not a port number.

    Examples
    --------
    >>> parse_port("80")
    80
    """
```

**When to add optional sections:**

* **Side Effects** → I/O, logging, mutations, spawning tasks.
* **Concurrency** → async-only usage, locking, non-thread-safe code.
* **Security** → user input, URLs/HTML, credentials.
* **Performance** → hot paths, N×M loops, heavy calls.

***

## 5) Async Functions

Highlight **cancellation** and **timeout** behavior.

```python
async def fetch_keys(url: str) -> dict[str, str]:
    """
    Fetch the signing keys.

    Cancellation & Timeouts
    -----------------------
    - Cancellation-aware; propagates `asyncio.CancelledError`.
    - Wrapped by `asyncio.wait_for` with a fixed timeout.

    Raises
    ------
    TimeoutError
        If the internal `wait_for` times out.
    """
```

***

## 6) Generators

Use `Yields` instead of `Returns`.

```python
def pages(total: int, size: int) -> Iterator[range]:
    """
    Split ``total`` rows into pages.

    Yields
    ------
    range
        The row numbers of one page.
    """
```

***

## 7) Context Managers

Document **enter/exit semantics** and resource ownership.

```python
class Lease:
    """
    Hold a lock for the length of a block.

    Enter/Exit Semantics
    --------------------
    - `__enter__`: takes the lock and returns the lease.
    - `__exit__`: releases it, also after an exception.
    """
```

***

## 8) Properties

Keep it crisp; clarify cached vs computed and any invalidation rules.

```python
@property
def url(self) -> str:
    """
    The database URL built from its parts.

    Notes
    -----
    - Computed on each read.
    """
```

***

## 9) Exceptions

Explain **intent** and fields; show how callers can use attributes.

```python
class QuotaError(Exception):
    """
    Raised when a client is over its quota.

    Parameters
    ----------
    message : str
        Error description.

    Attributes
    ----------
    message : str
        Accessible after construction.
    """
```

***

## 10) Deprecation

Be explicit and actionable; include removal plan and migration hint.

```python
def old_function() -> None:
    """
    [DEPRECATED] Use `new_function` instead.

    Raises
    ------
    DeprecationWarning
        Always emitted.

    Notes
    -----
    - Removal planned in <version/date>.
    - Migration: <one-liner or link>.
    """
```

***

## 11) Optional Sections — Quick Reference

> Include **only** when they materially help comprehension. Aim for clarity, not verbosity.

* **API Contract** *(route modules only)*: shared HTTP semantics, status codes, headers.
* **Response Models** *(route modules only)*: envelope types and when they're returned.
* **Side Effects** *(functions/classes)*: I/O, logging, background tasks, mutations.
* **Concurrency** *(modules/classes/functions)*: thread safety, async expectations, locks.
* **Cancellation & Timeouts** *(async functions)*: how cancellation/timeout is handled.
* **Security Considerations**: input validation, escaping, secrets handling, PII.
* **Performance Notes**: complexity, hot paths, caching/batching, memory/latency.
* **Enter/Exit Semantics** *(context managers)*: lifecycle & error handling.
* **See Also**: nearby or alternative APIs worth considering.
* **Warnings**: footguns users must notice.
* **Contracts**: preconditions/postconditions invariant to implementation.
* **Complexity**: time/space complexity when it matters for API users.

***

## 12) Practical Guidance for This Codebase

* **Route modules** (`api/routers/v*/...`):  
    Include *Responsibilities*, *Public API*, *API Contract* (recommended), *Response Models* (recommended), and *Operational*.
* **Helper modules**:  
    Lighter docstrings—*Responsibilities*, *Public API* (if any), *Operational*. Add *Security*/*Performance* if relevant.
* **Data/DTO modules** (schemas, light models):  
    Short module docstring + thorough **class** docstrings with **Attributes**/**Examples**.
* **Async workflows**:  
    Always include **Cancellation & Timeouts**, consider **Side Effects**/**Concurrency**.

***

## 13) Style Notes & Conventions

* **Grammar**: present tense; imperative mood for summaries (“Return…”, “Validate…”).
* **Pronouns**: avoid “we/you”; focus on the code's behavior.
* **Formatting**:
  * Use **double backticks** `like this` for inline code in reST docstrings.
  * Use **fenced code blocks** in Markdown files; in docstrings, prefer reST code blocks when needed.
* **Cross-references**:
  * Use backticks for symbols in docstrings (e.g., `ClassName.method`).
  * In Markdown docs, link to the relevant `wiki/` page; do not restate it.
* **Line length**: keep within the project's linter limit (e.g., 100 chars).
* **Minimalism for internals**: private helpers can be summary-only + brief Notes.

***

## 14) Maintainer Checklist

* Update the **module/package docstring** when public entry points change.
* Keep **`__all__`** aligned with **Public API**; avoid re-exporting internals.
* Prefer **absolute imports** inside packages; avoid heavy side effects at import time.
* Consider **lazy imports** for heavy/rare APIs to reduce cold-start time.
* Ensure examples are **runnable** (doctest-friendly when practical).
* Capture **contracts** (pre/postconditions), **security**, and **performance** where it helps consumers.

***
