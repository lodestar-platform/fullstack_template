---
title: Choosing a frontend
description: Next.js, the static Astro site or no frontend, what each costs, and how to switch.
---

Choose by what a page needs from the server. The template ships two frontends with the same items page, and an API can run without one.

| | Next.js | Astro | None |
|---|---|---|---|
| Good for | an application with sessions, or pages that differ per request | content, landing and documentation pages | an API alone |
| Server | a Node.js process | a small file server | no frontend Pods |
| Memory asked for, per Pod | 1 GiB | 64 MiB | none |
| Pages are built | on each request, or ahead | ahead, as plain HTML | |
| Who calls the API | the server or the browser | the browser only | your clients |
| Can be removed | not yet | [with a few commands](../../../../wiki/frontend-choice.md#removing-astro) | |

Not sure? Take Next.js, the default, when users sign in. Take Astro for everything that is the same for every visitor.

## Set it

One value per environment picks it, in `charts/app/values.dev.yaml` and its siblings:

```yaml
frontend:
  kind: astro   # nextjs (the default), astro or none
```

Merge, and deploy as usual. The switch is a rolling update. To go back, set the old kind and deploy again, or roll the release back.

## Full guides on GitHub

- [Choosing a frontend](../../../../wiki/frontend-choice.md): [the costs](../../../../wiki/frontend-choice.md#running-cost),
  [switching a release](../../../../wiki/frontend-choice.md#switching-a-running-release) and
  [removing Astro](../../../../wiki/frontend-choice.md#removing-astro).
