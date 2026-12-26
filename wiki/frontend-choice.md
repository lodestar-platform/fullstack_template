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

The commands delete the folder, its Dockerfile and its workflow, then take the static frontend out of:

- `ci.yml`: the job, and its name in the live job's and `CI OK`'s lists;
- the other workflows: its live suites, its kind job and its step of the OpenAPI drift check;
- the release matrix, the deploy image lists, the scan services, the unsigned base list, Dependabot and the git hooks;
- `scripts/ci-replay.sh`: the two jobs a local replay cannot run;
- what the shared CI reads: its suites in `project.yaml`, its filter in `.github/changes.yml` and its target `ci-live-astro` in the Makefile.

<!-- remove-astro -->
```bash
git rm -r -q frontend-astro Dockerfile.frontend-astro .github/workflows/reusable-frontend-astro.yml
rm -rf frontend-astro
sed -i.bak \
  -e '/^  # The static Astro site\./,/uses: .*reusable-frontend-astro\.yml$/d' \
  -e 's/, frontend-astro\([],]\)/\1/' \
  -e "s/ || needs\.changes\.outputs\.frontend_astro == 'true'//" \
  -e 's/ or \$k == "frontend-astro"//' \
  -e 's/frontend, frontend-astro, live/frontend, live/' \
  .github/workflows/ci.yml
sed -i.bak '/^  # The same proofs for the static frontend /,$d' .github/workflows/reusable-live.yml
sed -i.bak \
  -e '/# The static frontend (frontend\.kind astro/,/suites: \[live, e2e, csp, shutdown, rolling\]/d' \
  -e 's/\${{ matrix\.frontend || .nextjs. }}/nextjs/' \
  -e 's/\${{ matrix\.frontend == .astro. .*}}/frontend-nextjs/' \
  .github/workflows/reusable-kind.yml
sed -i.bak '/# The static site holds its own copy/,/directory: frontend-astro$/d' .github/workflows/reusable-frontend.yml
sed -i.bak '/^  - id: frontend-astro$/,/^  - id: waf$/{/^  - id: waf$/!d;}' .github/container-images.yml
sed -i.bak 's/,frontend-astro,/,/' .github/workflows/deploy.yml .github/workflows/preview.yml
sed -i.bak \
  -e '/# The name has an underscore where the image id/,/# The build workflow renames/d' \
  -e '/- name: frontend_astro$/,/match: frontend-astro$/d' \
  infra/security/config.yaml
sed -i.bak '/^golang[[:space:]]/d' infra/security/local/unsigned-base-images.tsv
sed -i.bak 's#/frontend-astro, ##' .github/dependabot.yml
sed -i.bak '/- id: prettier-astro$/,/- id: shellcheck$/{/- id: shellcheck$/!d;}' .pre-commit-config.yaml
sed -i.bak '/^  "frontend-astro\/lighthouse|/d;/^  "live\/live-astro|/d' scripts/ci-replay.sh
sed -i.bak -e '/^frontends:/s/, frontend-astro//' -e '/^dockerfiles:/s/, Dockerfile\.frontend-astro//' -e '/^  - .*frontend: astro/d' project.yaml
rm project.yaml.bak
sed -i.bak '/^frontend_astro:$/,/^    - /d' .github/changes.yml
sed -i.bak -e '/^ci-live-astro:/,/live-suite\.sh astro$/d' -e '/@echo "  ci-live-astro /d' -e 's/ ci-live-astro//' Makefile
rm Makefile.bak
find .github infra scripts .pre-commit-config.yaml* -name '*.bak' -type f -delete
git add -u
```

The chart keeps `frontend.kind: astro` and `images.frontend-astro`: they render nothing until you set that kind, and
the deploy then stops because the release has no such image.

## Removing Next.js

Removing Next.js is not supported yet, because the chart's default, the API snapshot and the CI legs use it: set
`frontend.kind: astro` and leave the folder.
