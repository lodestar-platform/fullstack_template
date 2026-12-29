# Choosing a frontend

In this page `<release>` is the project's release name, `name` in [`project.yaml`](../project.yaml): put yours in its place.

The template ships two frontends with the same items page. The chart's `frontend.kind` picks the one a release
runs: `nextjs` (the default), `astro`, or `none` (the API alone).

## By purpose

| You are building | Use | Why |
|---|---|---|
| Content, landing or documentation pages with little interaction | Astro (`frontend-astro/`) | Prebuilt HTML; `/` ships no JavaScript |
| A per-user application: sessions, server-side data, pages that differ per request | Next.js (`frontend-nextjs/`) | Server rendering, and a server that passes the identity on to the API |
| An API with no user interface | `none` | No frontend Pods at all |

The static site never calls the backend from the server. The browser calls `/api` through the edge.

To try an API alone on your machine: `make kind-up kind-deploy KIND_FRONTEND=none`
([Infrastructure, local cluster](./infrastructure.md#local-cluster-kind)).

## Running cost

| | Next.js | Astro |
|---|---|---|
| Pod requests (`resources.frontend`, `resources.frontendAstro`) | 100m CPU, 1Gi | 50m CPU, 64Mi |
| Two replicas (the default) | 200m CPU, 2Gi | 100m CPU, 128Mi |
| Server at rest | a Node.js process | about 13 MiB ([ADR-0049](./adr/0049-small-caddy-build-for-the-static-frontend.md)) |

The Astro requests are the bootstrap LimitRange's floor, not a measured need.

## Switching a running release

The Deployment keeps its name and selector, so a switch is a rolling update. The release builds the image of
each kind, and the deploy workflows list them all in `DEPLOY_IMAGES`.

1. Set `frontend.kind: astro` in `charts/app/values.<environment>.yaml`, and merge it.
2. Deploy as usual. The deploy stops before it changes anything when `DEPLOY_IMAGES` lacks the image the kind needs.
3. Check: `kubectl -n <release>-<environment> rollout status deployment/<release>-frontend`, then open `/`.

**To go back**, set `frontend.kind: nextjs` and deploy again. In a hurry, roll the release back to the previous
revision ([Rolling back](./operations-runbook.md#rolling-back-a-deployment)), then fix the values file, or the next
deploy switches again.

A page already open in a browser may ask a new Pod for an old asset. It gets a 404 that is not cached, and a
reload shows the new page.

## Removing Astro

Run this from the repository root, on a clean working tree, then review the diff and commit. It also works on macOS.

The commands delete the folder and its Dockerfile, then take the static frontend out of:

- the release matrix, the deploy image lists, the scan services, the unsigned base list, Dependabot and the git hooks;
- what the shared CI reads: its suites in `project.yaml`, its filter in `.github/changes.yml` and its targets `ci-live-astro` and `kind-rolling-update-test` (its kind test) in the Makefile.

The workflows need no change: the shared CI sees that the folder is gone and leaves its jobs out.

<!-- remove-astro -->
```bash
git rm -r -q frontend-astro Dockerfile.frontend-astro
rm -rf frontend-astro
sed -i.bak '/^  - id: frontend-astro$/,/^  - id: waf$/{/^  - id: waf$/!d;}' .github/container-images.yml
sed -i.bak 's/,frontend-astro,/,/' .github/workflows/deploy.yml .github/workflows/preview.yml
sed -i.bak \
  -e '/# The name has an underscore where the image id/,/# The build workflow renames/d' \
  -e '/- name: frontend_astro$/,/match: frontend-astro$/d' \
  infra/security/config.yaml
sed -i.bak '/^golang[[:space:]]/d' infra/security/local/unsigned-base-images.tsv
sed -i.bak 's#/frontend-astro, ##' .github/dependabot.yml
sed -i.bak '/- id: prettier-astro$/,/- id: shellcheck$/{/- id: shellcheck$/!d;}' .pre-commit-config.yaml
sed -i.bak -e '/^frontends:/s/, frontend-astro//' -e '/^dockerfiles:/s/, Dockerfile\.frontend-astro//' -e '/^  - .*frontend: astro/d' project.yaml
rm project.yaml.bak
sed -i.bak '/^frontend_astro:$/,/^    - /d' .github/changes.yml
sed -i.bak -e '/^ci-live-astro:/,/live-suite\.sh astro$/d' -e '/@echo "  ci-live-astro /d' -e 's/ ci-live-astro//' Makefile
sed -i.bak -e '/^# After kind-deploy KIND_FRONTEND=astro:/,/test_rolling_update\.py/d' -e '/@echo "  kind-rolling-update-test /d' -e 's/ kind-rolling-update-test//' Makefile
rm Makefile.bak
find .github infra scripts .pre-commit-config.yaml* -name '*.bak' -type f -delete
git add -u
```

The chart keeps `frontend.kind: astro` and `images.frontend-astro`: they render nothing until you set that kind, and
the deploy then stops because the release has no such image.

## Removing Next.js

Removing Next.js is not supported yet, because the chart's default, the API snapshot and the CI legs use it: set
`frontend.kind: astro` and leave the folder.
