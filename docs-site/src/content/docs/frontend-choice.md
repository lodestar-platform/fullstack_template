---
title: Choosing a frontend
description: Next.js, the static Astro site or no frontend, what each costs, and how to switch.
---

The template ships two frontends with the same items page. The chart's `frontend.kind` picks the one a release
runs.

| You are building | Use |
|---|---|
| Content, landing or documentation pages with little interaction | `astro`: prebuilt HTML, about 13 MiB at rest |
| A per-user application: sessions, server-side data, pages that differ per request | `nextjs`, the default: a Node.js server |
| An API with no user interface | `none` |

A switch is a rolling update: the Deployment keeps its name and selector. To go back, set the old kind and deploy
again, or roll the release back.

Astro can be removed with a few commands. Removing Next.js is not supported yet.

## Go deeper

- [Choosing a frontend](../../../../wiki/frontend-choice.md): [the costs](../../../../wiki/frontend-choice.md#running-cost),
  [switching a release](../../../../wiki/frontend-choice.md#switching-a-running-release) and
  [removing Astro](../../../../wiki/frontend-choice.md#removing-astro).
